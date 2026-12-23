/** A value as the server encodes it: numbers that JavaScript cannot hold exactly, reals and BLOBs are objects. */
export type Cell = null | number | string | { int: string } | { real: string } | { blob: string; size: number };
export type Row = Cell[];
/** Values that identify a row or a position in the sort order, passed back to the server as is. */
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

export interface ForeignKey {
  /** The referenced table in foreignKeys, the referencing table in referencedBy. */
  table: string;
  onUpdate: string;
  onDelete: string;
  /** Columns of the referencing table. */
  from: string[];
  /** Columns of the referenced table. */
  to: (string | null)[];
}

export interface ColumnInfo {
  name: string;
  type: string;
  notNull: boolean;
  default: Cell;
  primaryKey: number;
  /** 2 and 3 are generated columns. */
  hidden: number;
}

export interface Structure {
  name: string;
  type: "table" | "view";
  withoutRowid: boolean;
  sql: string | null;
  columns: ColumnInfo[];
  indexes: { name: string; unique: boolean; origin: string; partial: boolean; columns: (string | null)[] }[];
  foreignKeys: ForeignKey[];
  referencedBy: ForeignKey[];
  /** Why rows cannot be edited, or null. */
  readOnlyReason: string | null;
}

/** How a table is filtered and sorted. */
export interface View {
  filter: string;
  sort: string;
  descending: boolean;
}

export type Opened =
  | {
      mode: "all";
      columns: string[];
      rows: Row[];
      /** The key of each row; null when rows cannot be identified. */
      rowKeys: Key[] | null;
      truncated: boolean;
    }
  | { mode: "blocks"; columns: string[]; rowCount: number; blockSize: number; keys: Key[] };

export interface Block {
  rows: Row[];
  rowKeys: Key[];
}

export type Edit =
  | { op: "update"; key: Key; values: Record<string, Cell> }
  | { op: "insert"; values: Record<string, Cell>; from?: Key }
  | { op: "delete"; key: Key };

export interface EditResponse {
  /** The statements, with values written as literals. */
  statements: string[];
  changes: number | null;
  /** index is null when BEGIN or COMMIT failed. */
  error: { index: number | null; sql: string; message: string } | null;
}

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

async function send(path: string, init: RequestInit): Promise<Response> {
  const response = await fetch(path, { ...init, headers: { "x-sqbyte-token": token } });
  if (response.ok) return response;
  const body = await response.json().catch(() => undefined);
  throw new Error(typeof body?.error === "string" ? body.error : response.statusText);
}

async function request<T>(path: string, init: RequestInit = {}): Promise<T> {
  const response = await send(path, init);
  // The server is the only source of these responses and writes them in these shapes.
  return (await response.json()) as T;
}

function tablePath(endpoint: string, table: string, extra: Record<string, string> = {}): string {
  return `/api/${endpoint}?${new URLSearchParams({ table, ...extra })}`;
}

function viewParameters(view: View): Record<string, string> {
  const parameters: Record<string, string> = {};
  if (view.filter.trim() !== "") parameters.where = view.filter;
  if (view.sort !== "") parameters.sort = view.sort;
  if (view.sort !== "" && view.descending) parameters.desc = "1";
  return parameters;
}

export const api = {
  info: () => request<DatabaseInfo>("/api/tables"),
  erd: () => request<Erd>("/api/erd"),
  structure: (table: string) => request<Structure>(tablePath("structure", table)),
  open: (table: string, view: View) => request<Opened>(tablePath("open", table, viewParameters(view))),
  block: (table: string, key: Key, view: View, signal: AbortSignal) =>
    request<Block>(tablePath("block", table, { key: JSON.stringify(key), ...viewParameters(view) }), { signal }),
  /** The whole BLOB or text of one cell. */
  bytes: async (table: string, key: Key, column: string) => {
    const response = await send(tablePath("bytes", table, { key: JSON.stringify(key), column }), {});
    return new Uint8Array(await response.arrayBuffer());
  },
  edit: (table: string, edits: Edit[], preview: boolean) =>
    request<EditResponse>("/api/edit", { method: "POST", body: JSON.stringify({ table, edits, preview }) }),
  sql: (sql: string) => request<SqlResponse>("/api/sql", { method: "POST", body: sql }),
};
