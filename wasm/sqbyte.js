const encoder = new TextEncoder();
const decoder = new TextDecoder();

const ROW = 1;
const TYPE = { null: 0, integer: 1, real: 2, text: 3, blob: 4 };

/** WASM のメモリを読み書きする */
class Memory {
  constructor(exports) {
    this.exports = exports;
    this.outputs = this.allocate(8);
  }

  allocate(length) {
    const pointer = this.exports.sqbyte_alloc(length);
    if (pointer === 0) throw new Error("out of memory");
    return pointer;
  }

  view() {
    return new DataView(this.exports.memory.buffer);
  }

  /** index 番目の出力用の領域に書かれた値 */
  output(index) {
    return this.view().getUint32(this.outputs + index * 4, true);
  }

  copy(pointer, length) {
    return new Uint8Array(this.exports.memory.buffer, pointer, length).slice();
  }

  text(pointer, length) {
    return decoder.decode(new Uint8Array(this.exports.memory.buffer, pointer, length));
  }

  terminatedText(pointer) {
    const bytes = new Uint8Array(this.exports.memory.buffer);
    return this.text(pointer, bytes.indexOf(0, pointer) - pointer);
  }

  /** bytes を終端の 0 とともに置き、action の間だけ使えるようにする */
  withBytes(bytes, action) {
    const pointer = this.allocate(bytes.length + 1);
    try {
      const target = new Uint8Array(this.exports.memory.buffer, pointer, bytes.length + 1);
      target.set(bytes);
      target[bytes.length] = 0;
      return action(pointer);
    } finally {
      this.exports.sqbyte_free(pointer, bytes.length + 1);
    }
  }
}

export class SqbyteError extends Error {
  constructor(message, code) {
    super(message);
    this.name = "SqbyteError";
    this.code = code;
  }
}

/**
 * @param {BufferSource | WebAssembly.Module} source sqbyte.wasm の内容
 * @returns {Promise<{ open(bytes?: Uint8Array): Database }>}
 */
export async function load(source) {
  const module = source instanceof WebAssembly.Module ? source : await WebAssembly.compile(source);
  const instance = await WebAssembly.instantiate(module, { env: { sqbyte_now_ms: () => Date.now() } });
  const memory = new Memory(instance.exports);
  return { open: (bytes) => new Database(memory, bytes) };
}

export class Database {
  /** bytes を渡すと、その DB ファイルの内容で始める */
  constructor(memory, bytes) {
    this.memory = memory;
    this.api = memory.exports;
    const code = memory.withBytes(new Uint8Array(0), (path) => this.api.sqbyte_open(path, memory.outputs));
    if (code < 0) throw new SqbyteError("unable to open database", code);
    this.handle = memory.output(0);
    if (bytes === undefined) return;
    try {
      memory.withBytes(bytes, (pointer) => this.check(this.api.sqbyte_deserialize(this.handle, pointer, bytes.length)));
    } catch (error) {
      this.close();
      throw error;
    }
  }

  check(code) {
    if (code < 0) throw new SqbyteError(this.memory.terminatedText(this.api.sqbyte_error(this.handle)), code);
    return code;
  }

  /** 全ての文を実行し、結果の行は捨てる */
  exec(sql) {
    this.memory.withBytes(encoder.encode(sql), (pointer) => this.check(this.api.sqbyte_exec(this.handle, pointer)));
  }

  /**
   * 最初の 1 文を実行し、行を列名をキーとするオブジェクトの配列で返す。
   * parameters は、番号順の配列か、`:name` などをキーとするオブジェクト
   */
  query(sql, parameters = []) {
    const { api, memory } = this;
    const statement = memory.withBytes(encoder.encode(sql), (pointer) => {
      this.check(api.sqbyte_prepare(this.handle, pointer, memory.outputs, 0));
      return memory.output(0);
    });
    try {
      this.bindAll(statement, parameters);
      const names = Array.from({ length: api.sqbyte_column_count(statement) }, (_, i) => {
        const pointer = api.sqbyte_column_name(statement, i, memory.outputs);
        return memory.text(pointer, memory.output(0));
      });
      const rows = [];
      while (this.check(api.sqbyte_step(statement)) === ROW) {
        rows.push(Object.fromEntries(names.map((name, i) => [name, this.column(statement, i)])));
      }
      return rows;
    } finally {
      api.sqbyte_finalize(statement);
    }
  }

  bindAll(statement, parameters) {
    if (Array.isArray(parameters)) {
      parameters.forEach((value, i) => this.bind(statement, i + 1, value));
      return;
    }
    for (const [name, value] of Object.entries(parameters)) {
      const index = this.memory.withBytes(encoder.encode(name), (pointer) => this.api.sqbyte_parameter_index(statement, pointer));
      if (index === 0) throw new SqbyteError(`unknown parameter: ${name}`, -1);
      this.bind(statement, index, value);
    }
  }

  bind(statement, index, value) {
    const { api, memory } = this;
    const bindBytes = (bytes, bindFunction) => memory.withBytes(bytes, (pointer) => bindFunction(statement, index, pointer, bytes.length));
    const bindValue = () => {
      if (value === null || value === undefined) return api.sqbyte_bind_null(statement, index);
      if (typeof value === "boolean") return api.sqbyte_bind_int(statement, index, BigInt(value));
      if (typeof value === "bigint" || Number.isSafeInteger(value)) return api.sqbyte_bind_int(statement, index, BigInt(value));
      if (typeof value === "number") return api.sqbyte_bind_real(statement, index, value);
      if (typeof value === "string") return bindBytes(encoder.encode(value), api.sqbyte_bind_text);
      if (value instanceof Uint8Array) return bindBytes(value, api.sqbyte_bind_blob);
      throw new TypeError(`cannot bind a value of type ${typeof value}`);
    };
    this.check(bindValue());
  }

  /** 安全に表せない整数は BigInt で返す */
  column(statement, index) {
    const { api, memory } = this;
    switch (api.sqbyte_column_type(statement, index)) {
      case TYPE.integer: {
        const integer = api.sqbyte_column_int(statement, index);
        const number = Number(integer);
        return Number.isSafeInteger(number) ? number : integer;
      }
      case TYPE.real:
        return api.sqbyte_column_real(statement, index);
      case TYPE.text: {
        const pointer = api.sqbyte_column_bytes(statement, index, memory.outputs);
        return memory.text(pointer, memory.output(0));
      }
      case TYPE.blob: {
        const pointer = api.sqbyte_column_bytes(statement, index, memory.outputs);
        return memory.copy(pointer, memory.output(0));
      }
      default:
        return null;
    }
  }

  /** DB ファイルと同じ形式のバイト列 */
  serialize() {
    const { api, memory } = this;
    const pointer = api.sqbyte_serialize(this.handle, memory.outputs);
    if (pointer === 0) throw new SqbyteError(memory.terminatedText(api.sqbyte_error(this.handle)), -1);
    const length = memory.output(0);
    const bytes = memory.copy(pointer, length);
    api.sqbyte_free(pointer, length);
    return bytes;
  }

  close() {
    this.api.sqbyte_close(this.handle);
    this.handle = 0;
  }
}
