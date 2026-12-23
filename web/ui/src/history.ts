/** SQL that ran in the editor, newest first, kept in the browser's localStorage. */
export interface HistoryEntry {
  sql: string;
  /** When it last ran, in milliseconds since 1970. */
  ranAt: number;
  failed: boolean;
}

const STORAGE_KEY = "sqbyte-web.history";
const MAX_ENTRIES = 200;

function isEntry(value: unknown): value is HistoryEntry {
  if (typeof value !== "object" || value === null) return false;
  const entry = value as Record<string, unknown>;
  return typeof entry.sql === "string" && typeof entry.ranAt === "number" && typeof entry.failed === "boolean";
}

export function loadHistory(): HistoryEntry[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(STORAGE_KEY) ?? "[]");
    return Array.isArray(parsed) ? parsed.filter(isEntry) : [];
  } catch {
    return [];
  }
}

/** Puts sql first; an earlier run of the same SQL moves up instead of being repeated. */
export function addToHistory(entries: HistoryEntry[], sql: string, failed: boolean): HistoryEntry[] {
  const next = [{ sql, ranAt: Date.now(), failed }, ...entries.filter((entry) => entry.sql !== sql)].slice(0, MAX_ENTRIES);
  try {
    localStorage.setItem(STORAGE_KEY, JSON.stringify(next));
  } catch {
    // Storage can be full or turned off; the history then lasts until the page closes.
  }
  return next;
}
