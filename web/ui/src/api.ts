/** A value as the server encodes it: numbers that JavaScript cannot hold exactly, reals and BLOBs are objects. */
export type Cell = null | number | string | { int: string } | { real: string } | { blob: string; size: number };
export type Row = Cell[];
/** Values that identify a row or a position in the sort order, passed back to the server as is. */
export type Key = Cell[];

export interface TableSummary {
  name: string;
  type: "table" | "view";
  withoutRowid: boolean;
  /** Column names. */
  columns: string[];
}

export interface DatabaseInfo {
  file: string;
  readOnly: boolean;
  /** Goes up each time the server notices that another program changed the database. */
  version: number;
  /** Tables and views, without the internal tables. */
  tables: TableSummary[];
  /** table is the indexed table, or the table or view the trigger is on. */
  indexes: { name: string; table: string }[];
  triggers: { name: string; table: string }[];
  /** Internal tables, such as sqlite_schema and sqlite_sequence. */
  system: { name: string; columns: string[] }[];
}

/** A column of an index or of a table constraint. name is null for an expression. */
export interface KeyColumn {
  name: string | null;
  expression: string | null;
  /** Null when a table constraint names none. */
  collation: string | null;
  descending: boolean;
}

export interface IndexDetails {
  name: string;
  table: string;
  unique: boolean;
  /** c: CREATE INDEX, u: UNIQUE constraint, pk: PRIMARY KEY constraint. */
  origin: "c" | "u" | "pk";
  /** The WHERE of a partial index. */
  where: string | null;
  columns: KeyColumn[];
  /** The CREATE statement as stored; null for an index that a constraint created. */
  sql: string | null;
}

export type TriggerTiming = "BEFORE" | "AFTER" | "INSTEAD OF";
export type TriggerEvent = "INSERT" | "UPDATE" | "DELETE";

export interface TriggerDetails {
  name: string;
  table: string;
  onView: boolean;
  timing: TriggerTiming;
  event: TriggerEvent;
  /** The columns of UPDATE OF. */
  columns: string[];
  when: string | null;
  /** The statements between BEGIN and END. */
  body: string;
  sql: string | null;
}

export interface DatabaseProperties {
  /** Null when the file does not exist. */
  fileSize: number | null;
  walSize: number | null;
  pageSize: number;
  pageCount: number;
  freelistCount: number;
  encoding: string;
  journalMode: string;
  autoVacuum: "none" | "full" | "incremental";
  userVersion: number;
  applicationId: number;
  schemaVersion: number;
}

export interface ForeignKey {
  /** The referenced table in foreignKeys, the referencing table in referencedBy. */
  table: string;
  onUpdate: string;
  onDelete: string;
  /** DEFERRABLE INITIALLY DEFERRED. */
  deferred: boolean;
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
  /** 2 is a VIRTUAL generated column, 3 a STORED one. */
  hidden: number;
  /** Null for BINARY. */
  collation: string | null;
  /** The expression of a generated column. */
  generated: string | null;
  unique: boolean;
  /** name is null for an unnamed CHECK. */
  checks: { name: string | null; expression: string }[];
}

/** A constraint of the table that is not written on one column. */
export interface TableConstraint {
  kind: "PRIMARY KEY" | "UNIQUE" | "CHECK";
  name: string | null;
  columns: KeyColumn[];
  expression: string | null;
}

export interface Structure {
  name: string;
  type: "table" | "view";
  /** An internal table, such as sqlite_sequence. */
  internal: boolean;
  withoutRowid: boolean;
  strict: boolean;
  autoincrement: boolean;
  sql: string | null;
  columns: ColumnInfo[];
  constraints: TableConstraint[];
  indexes: IndexDetails[];
  triggers: { name: string; timing: TriggerTiming; event: TriggerEvent; columns: string[] }[];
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
  /** offset is the byte offset in the SQL sent where parsing failed, or null. */
  error: { sql: string; message: string; offset: number | null } | null;
}

export type ExportFormat = "csv" | "json" | "sql";

export interface ImportRequest {
  table: string;
  format: "csv" | "json";
  create: boolean;
  header: boolean;
  /** [source, column] pairs: the source is a field position, or a key of JSON objects. */
  map: [number | string, string][];
}

// The token comes only in the page's URL. Every request sends it in a header, never in a URL,
// so it does not end up in logs or in the Referer of a download. With --host the URL has no token:
// the page signs in with a password, and the header carries the CSRF token of the session instead.
const urlToken = new URLSearchParams(location.search).get("token");
let headerToken = urlToken ?? "";

/** True when sqbyte-web was started with --host and asks for a password. */
export const usesPassword = urlToken === null;

let onSignedOut = () => {};

/** Calls handler when the server answers that the session has ended. */
export function handleSignedOut(handler: () => void) {
  onSignedOut = handler;
}

async function errorOf(response: Response): Promise<string> {
  const body = await response.json().catch(() => undefined);
  return typeof body?.error === "string" ? body.error : response.statusText;
}

async function takeCsrf(response: Response) {
  const body = await response.json();
  if (typeof body?.csrf !== "string") throw new Error("The server sent no CSRF token.");
  headerToken = body.csrf;
}

export const session = {
  /** Takes over the session of the cookie, if it is still alive. */
  resume: async (): Promise<boolean> => {
    const response = await fetch("/api/session");
    if (response.status === 401) return false;
    if (!response.ok) throw new Error(await errorOf(response));
    await takeCsrf(response);
    return true;
  },
  signIn: async (password: string) => {
    const response = await fetch("/api/login", { method: "POST", body: password });
    if (response.status === 401) throw new Error("Wrong password.");
    if (response.status === 429) {
      throw new Error(`Too many failed attempts. Try again in ${response.headers.get("retry-after") ?? "a few"} seconds.`);
    }
    if (!response.ok) throw new Error(await errorOf(response));
    await takeCsrf(response);
  },
  signOut: async () => {
    await send("/api/logout", { method: "POST" });
    headerToken = "";
  },
};

/** The file given to sqbyte-web does not exist yet. */
export class MissingDatabase extends Error {
  /** The absolute path of the file. */
  readonly path: string;
  /** Why the file cannot be created there, or null. */
  readonly problem: string | null;

  constructor(path: string, problem: string | null) {
    super("no database yet");
    this.path = path;
    this.problem = problem;
  }
}

async function send(path: string, init: RequestInit): Promise<Response> {
  const response = await fetch(path, { ...init, headers: { "x-sqbyte-token": headerToken } });
  if (response.ok) return response;
  if (response.status === 401 && usesPassword) onSignedOut();
  const body = await response.json().catch(() => undefined);
  const missing = body?.missing;
  if (typeof missing?.path === "string") throw new MissingDatabase(missing.path, typeof missing.problem === "string" ? missing.problem : null);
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
  /** Creates the missing file and opens it. "existed" means another program created it first, so it was opened as is. */
  create: () => request<{ opened: "created" | "existed" }>("/api/create", { method: "POST" }),
  erd: () => request<Erd>("/api/erd"),
  structure: (table: string) => request<Structure>(tablePath("structure", table)),
  index: (name: string) => request<IndexDetails>(`/api/index?${new URLSearchParams({ name })}`),
  trigger: (name: string) => request<TriggerDetails>(`/api/trigger?${new URLSearchParams({ name })}`),
  database: () => request<DatabaseProperties>("/api/database"),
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
  /** Waits until the database changes or about 20 seconds pass, and gives the version then. */
  changes: (since: number, signal: AbortSignal) =>
    request<{ version: number }>(`/api/changes?${new URLSearchParams({ since: String(since) })}`, { signal }),
  exportTable: async (table: string, format: ExportFormat) =>
    (await send(`/api/export?${new URLSearchParams({ format, table })}`, {})).blob(),
  /** Runs one statement that only reads, and gives its rows. */
  exportQuery: async (sql: string, format: ExportFormat) =>
    (await send(`/api/export?${new URLSearchParams({ format })}`, { method: "POST", body: sql })).blob(),
  /** A copy of the database file, read in one read transaction. */
  download: async () => (await send("/api/download", {})).blob(),
  import: (options: ImportRequest, file: Blob) => {
    const parameters = new URLSearchParams({ table: options.table, format: options.format, map: JSON.stringify(options.map) });
    if (options.create) parameters.set("create", "1");
    if (options.header) parameters.set("header", "1");
    return request<{ inserted: number }>(`/api/import?${parameters}`, { method: "POST", body: file });
  },
};
