import type { Cell, Edit, Key, Row } from "./api";

/** A row added in the page and not saved yet. from is the row it copies. */
export interface NewRow {
  id: number;
  from: { key: Key; cells: Row } | undefined;
  values: ReadonlyMap<string, Cell>;
}

/**
 * Changes that are not written yet. Rows are identified by their key as JSON.
 * Every change makes a new object, so a signal holding it notices.
 */
export interface Pending {
  updates: ReadonlyMap<string, { key: Key; values: ReadonlyMap<string, Cell> }>;
  deletes: ReadonlyMap<string, Key>;
  inserts: readonly NewRow[];
}

/** A row as the grid shows it. */
export type GridRow =
  | { kind: "saved"; id: string; key: Key | undefined; cells: Row }
  | { kind: "new"; id: string; row: NewRow };

export const emptyPending: Pending = { updates: new Map(), deletes: new Map(), inserts: [] };

let nextId = 1;

export function rowId(key: Key): string {
  return JSON.stringify(key);
}

export function changeCount(pending: Pending): number {
  let count = pending.deletes.size + pending.inserts.length;
  for (const id of pending.updates.keys()) if (!pending.deletes.has(id)) count++;
  return count;
}

/** Sets a cell of a saved row; a value equal to the saved one drops the change. */
export function setSaved(pending: Pending, key: Key, column: string, value: Cell, saved: Cell): Pending {
  const id = rowId(key);
  const values = new Map(pending.updates.get(id)?.values);
  if (JSON.stringify(value) === JSON.stringify(saved)) values.delete(column);
  else values.set(column, value);
  const updates = new Map(pending.updates);
  if (values.size === 0) updates.delete(id);
  else updates.set(id, { key, values });
  return { ...pending, updates };
}

export function setNew(pending: Pending, id: number, column: string, value: Cell): Pending {
  const inserts = pending.inserts.map((row) =>
    row.id === id ? { ...row, values: new Map(row.values).set(column, value) } : row,
  );
  return { ...pending, inserts };
}

export function addRows(pending: Pending, rows: Omit<NewRow, "id">[]): Pending {
  return { ...pending, inserts: [...pending.inserts, ...rows.map((row) => ({ ...row, id: nextId++ }))] };
}

/** Marks saved rows for deletion and drops new rows; if every saved row is already marked, unmarks them. */
export function toggleDelete(pending: Pending, rows: GridRow[]): Pending {
  const saved = rows.flatMap((row) => (row.kind === "saved" && row.key ? [row.key] : []));
  const newIds = new Set(rows.flatMap((row) => (row.kind === "new" ? [row.row.id] : [])));
  const deletes = new Map(pending.deletes);
  const isRestore = saved.length > 0 && saved.every((key) => deletes.has(rowId(key)));
  for (const key of saved) {
    if (isRestore) deletes.delete(rowId(key));
    else deletes.set(rowId(key), key);
  }
  return { ...pending, deletes, inserts: pending.inserts.filter((row) => !newIds.has(row.id)) };
}

/** The edits to send: deletions first, so that a new row can take a deleted row's key. */
export function toEdits(pending: Pending): Edit[] {
  const edits: Edit[] = [];
  for (const key of pending.deletes.values()) edits.push({ op: "delete", key });
  for (const [id, update] of pending.updates) {
    if (!pending.deletes.has(id)) edits.push({ op: "update", key: update.key, values: Object.fromEntries(update.values) });
  }
  for (const row of pending.inserts) {
    const values = Object.fromEntries(row.values);
    edits.push(row.from ? { op: "insert", values, from: row.from.key } : { op: "insert", values });
  }
  return edits;
}

/** The value a cell shows and where it comes from. */
export type Shown =
  | { source: "saved" | "edited" | "copied"; cell: Cell }
  | { source: "default" };

export function shownCell(pending: Pending, row: GridRow, column: string, index: number): Shown {
  if (row.kind === "saved") {
    const edited = pending.updates.get(row.id)?.values;
    if (edited?.has(column)) return { source: "edited", cell: edited.get(column) ?? null };
    return { source: "saved", cell: row.cells[index] ?? null };
  }
  if (row.row.values.has(column)) return { source: "edited", cell: row.row.values.get(column) ?? null };
  if (row.row.from) return { source: "copied", cell: row.row.from.cells[index] ?? null };
  return { source: "default" };
}
