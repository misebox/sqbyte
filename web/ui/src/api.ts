/** A value as the server encodes it: numbers that JavaScript cannot hold exactly, reals and BLOBs are objects. */
export type Cell = null | number | string | { int: string } | { real: string } | { blob: string; size: number };
export type Row = Cell[];
/** A key from the open response, passed back as is to read a block. */
export type Key = Cell[];

export interface TableSummary {
  name: string;
  type: "table" | "view";
  columns: number;
  withoutRowid: boolean;
}

export interface DatabaseInfo {
  file: string;
  readOnly: boolean;
  tables: TableSummary[];
}

export interface Structure {
  name: string;
  type: "table" | "view";
  sql: string | null;
  columns: { name: string; type: string; notNull: boolean; default: Cell; primaryKey: number; hidden: number }[];
  indexes: { name: string; unique: boolean; origin: string; partial: boolean; columns: (string | null)[] }[];
  foreignKeys: { table: string; onUpdate: string; onDelete: string; from: string[]; to: (string | null)[] }[];
}

export type Opened =
  | { mode: "all"; columns: string[]; rows: Row[]; truncated: boolean }
  | { mode: "blocks"; columns: string[]; rowCount: number; blockSize: number; keys: Key[] };

/** The ER diagram in rusterd's language. Each entity also names a focus that draws it with its neighbours. */
export interface Erd {
  erd: string;
  /** name is the entity's name in erd, table the table's name in the database. */
  entities: { name: string; table: string }[];
}

export interface StatementResult {
  sql: string;
  columns: string[];
  rows: Row[];
  truncated: boolean;
  changes: number | null;
  elapsedMs: number;
}

export interface SqlResponse {
  results: StatementResult[];
  error: { sql: string; message: string } | null;
}

const token = new URLSearchParams(location.search).get("token") ?? "";

async function request<T>(path: string, init: RequestInit = {}): Promise<T> {
  const response = await fetch(path, { ...init, headers: { "x-sqbyte-token": token } });
  const body = await response.json();
  if (!response.ok) throw new Error(typeof body?.error === "string" ? body.error : response.statusText);
  // The server is the only source of these responses and writes them in these shapes.
  return body as T;
}

function tablePath(endpoint: string, table: string, extra: Record<string, string> = {}): string {
  return `/api/${endpoint}?${new URLSearchParams({ table, ...extra })}`;
}

export const api = {
  info: () => request<DatabaseInfo>("/api/tables"),
  erd: () => request<Erd>("/api/erd"),
  structure: (table: string) => request<Structure>(tablePath("structure", table)),
  open: (table: string) => request<Opened>(tablePath("open", table)),
  block: (table: string, key: Key, signal: AbortSignal) =>
    request<{ rows: Row[] }>(tablePath("block", table, { key: JSON.stringify(key) }), { signal }),
  sql: (sql: string) => request<SqlResponse>("/api/sql", { method: "POST", body: sql }),
};
