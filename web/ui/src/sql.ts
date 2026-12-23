/** A small SQLite tokenizer for highlighting, completion and finding the statement under the cursor. */

export type TokenKind =
  | "space"
  | "comment"
  | "string"
  | "blob"
  | "number"
  | "quoted"
  | "parameter"
  | "keyword"
  | "identifier"
  | "semicolon"
  | "operator";

export interface Token {
  kind: TokenKind;
  start: number;
  end: number;
}

export const KEYWORDS = new Set(
  (
    "ABORT ACTION ADD AFTER ALL ALTER ALWAYS ANALYZE AND AS ASC ATTACH AUTOINCREMENT BEFORE BEGIN BETWEEN BY CASCADE CASE CAST " +
    "CHECK COLLATE COLUMN COMMIT CONFLICT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP DATABASE " +
    "DEFAULT DEFERRABLE DEFERRED DELETE DESC DETACH DISTINCT DO DROP EACH ELSE END ESCAPE EXCEPT EXCLUDE EXCLUSIVE EXISTS EXPLAIN " +
    "FAIL FILTER FIRST FOLLOWING FOR FOREIGN FROM FULL GENERATED GLOB GROUP GROUPS HAVING IF IGNORE IMMEDIATE IN INDEX INDEXED " +
    "INITIALLY INNER INSERT INSTEAD INTERSECT INTO IS ISNULL JOIN KEY LAST LEFT LIKE LIMIT MATCH MATERIALIZED NATURAL NO NOT " +
    "NOTHING NOTNULL NULL NULLS OF OFFSET ON OR ORDER OTHERS OUTER OVER PARTITION PLAN PRAGMA PRECEDING PRIMARY QUERY RAISE RANGE " +
    "RECURSIVE REFERENCES REGEXP REINDEX RELEASE RENAME REPLACE RESTRICT RETURNING RIGHT ROLLBACK ROW ROWS SAVEPOINT SELECT SET " +
    "STORED STRICT TABLE TEMP TEMPORARY THEN TIES TO TRANSACTION TRIGGER UNBOUNDED UNION UNIQUE UPDATE USING VACUUM VALUES VIEW " +
    "VIRTUAL WHEN WHERE WINDOW WITH WITHOUT"
  ).split(" "),
);

const IDENTIFIER_START = /[A-Za-z_\u0080-\uffff]/;
const IDENTIFIER_PART = /[A-Za-z0-9_$\u0080-\uffff]/;
const DIGIT = /[0-9]/;

function scanUntil(sql: string, from: number, closing: string): number {
  const end = sql.indexOf(closing, from);
  return end < 0 ? sql.length : end + closing.length;
}

/** A quoted string or identifier, where a doubled quote stands for itself. */
function scanQuoted(sql: string, from: number, quote: string): number {
  let i = from + 1;
  while (i < sql.length) {
    if (sql[i] === quote) {
      if (sql[i + 1] !== quote) return i + 1;
      i += 2;
    } else i++;
  }
  return sql.length;
}

function scanNumber(sql: string, from: number): number {
  let i = from;
  if (sql[i] === "0" && (sql[i + 1] === "x" || sql[i + 1] === "X")) {
    i += 2;
    while (i < sql.length && /[0-9a-fA-F_]/.test(sql.charAt(i))) i++;
    return i;
  }
  while (i < sql.length && /[0-9_]/.test(sql.charAt(i))) i++;
  if (sql[i] === ".") {
    i++;
    while (i < sql.length && /[0-9_]/.test(sql.charAt(i))) i++;
  }
  if ((sql[i] === "e" || sql[i] === "E") && /[0-9+-]/.test(sql.charAt(i + 1))) {
    i += 2;
    while (i < sql.length && DIGIT.test(sql.charAt(i))) i++;
  }
  return i;
}

function scanWord(sql: string, from: number): number {
  let i = from + 1;
  while (i < sql.length && IDENTIFIER_PART.test(sql.charAt(i))) i++;
  return i;
}

export function tokenize(sql: string): Token[] {
  const tokens: Token[] = [];
  let i = 0;
  while (i < sql.length) {
    const c = sql.charAt(i);
    const next = sql.charAt(i + 1);
    let kind: TokenKind;
    let end: number;
    if (/\s/.test(c)) {
      kind = "space";
      end = i + 1;
      while (end < sql.length && /\s/.test(sql.charAt(end))) end++;
    } else if (c === "-" && next === "-") {
      kind = "comment";
      end = scanUntil(sql, i, "\n");
    } else if (c === "/" && next === "*") {
      kind = "comment";
      end = scanUntil(sql, i + 2, "*/");
    } else if (c === "'") {
      kind = "string";
      end = scanQuoted(sql, i, "'");
    } else if ((c === "x" || c === "X") && next === "'") {
      kind = "blob";
      end = scanQuoted(sql, i + 1, "'");
    } else if (c === '"' || c === "`") {
      kind = "quoted";
      end = scanQuoted(sql, i, c);
    } else if (c === "[") {
      kind = "quoted";
      end = scanUntil(sql, i, "]");
    } else if (DIGIT.test(c) || (c === "." && DIGIT.test(next))) {
      kind = "number";
      end = scanNumber(sql, i);
    } else if (c === "?" || ((c === ":" || c === "@" || c === "$") && IDENTIFIER_START.test(next))) {
      kind = "parameter";
      end = c === "?" ? i + 1 : scanWord(sql, i + 1);
      while (c === "?" && end < sql.length && DIGIT.test(sql.charAt(end))) end++;
    } else if (IDENTIFIER_START.test(c)) {
      end = scanWord(sql, i);
      kind = KEYWORDS.has(sql.slice(i, end).toUpperCase()) ? "keyword" : "identifier";
    } else {
      kind = c === ";" ? "semicolon" : "operator";
      end = i + 1;
    }
    tokens.push({ kind, start: i, end });
    i = end;
  }
  return tokens;
}

export interface Range {
  start: number;
  end: number;
}

function word(sql: string, token: Token | undefined): string {
  return token ? sql.slice(token.start, token.end).toUpperCase() : "";
}

/**
 * The statements in sql, each from its first token to its semicolon (or the end).
 * A CREATE TRIGGER body holds semicolons; such a statement ends at a semicolon after END.
 */
export function statementRanges(sql: string, tokens: Token[] = tokenize(sql)): Range[] {
  const ranges: Range[] = [];
  let start = -1;
  let words: string[] = [];
  let previous = "";
  for (const token of tokens) {
    if (token.kind === "space" || token.kind === "comment") continue;
    if (start < 0) {
      start = token.start;
      words = [];
    }
    if (token.kind === "semicolon") {
      const isTrigger = words[0] === "CREATE" && words.slice(1, 4).includes("TRIGGER");
      if (!isTrigger || previous === "END") {
        ranges.push({ start, end: token.end });
        start = -1;
      }
    } else if (words.length < 4) {
      words.push(word(sql, token));
    }
    previous = word(sql, token);
  }
  if (start >= 0) ranges.push({ start, end: sql.length });
  return ranges;
}

/** The statement the cursor is in, or the one just before it when the cursor follows a semicolon. */
export function statementAt(sql: string, cursor: number): Range | undefined {
  const ranges = statementRanges(sql);
  return ranges.find((range) => cursor >= range.start && cursor <= range.end) ?? ranges.filter((range) => range.end <= cursor).pop() ?? ranges[0];
}

/** Converts a byte offset in the UTF-8 of text to an index in the string. */
export function indexOfByte(text: string, byteOffset: number): number {
  const bytes = new TextEncoder().encode(text);
  return new TextDecoder().decode(bytes.slice(0, byteOffset)).length;
}

export function lineAndColumn(text: string, index: number): { line: number; column: number } {
  const before = text.slice(0, index);
  const lineStart = before.lastIndexOf("\n") + 1;
  return { line: before.split("\n").length, column: index - lineStart + 1 };
}

const PLAIN_NAME = /^[A-Za-z_][A-Za-z0-9_]*$/;

/** A name as SQL: quoted when it is not a plain word or is a keyword. */
export function sqlName(name: string): string {
  return PLAIN_NAME.test(name) && !KEYWORDS.has(name.toUpperCase()) ? name : `"${name.replaceAll('"', '""')}"`;
}

function unquote(text: string): string {
  const first = text.charAt(0);
  if (first === "[") return text.slice(1, -1);
  if (first === '"' || first === "`") return text.slice(1, -1).replaceAll(first + first, first);
  return text;
}

export interface Suggestion {
  label: string;
  /** What replaces the word before the cursor. */
  insert: string;
  kind: "keyword" | "table" | "column";
  detail: string;
}

export interface Completion {
  /** The start of the word the suggestions replace. */
  from: number;
  suggestions: Suggestion[];
}

const MAX_SUGGESTIONS = 50;

/**
 * Suggestions for the word before the cursor. After "name." they are the columns of that table or alias;
 * otherwise keywords, tables, and the columns of the tables the statement mentions (all columns when it mentions none).
 */
export function complete(sql: string, cursor: number, tables: { name: string; columns: string[] }[], force: boolean): Completion | undefined {
  let from = cursor;
  while (from > 0 && IDENTIFIER_PART.test(sql.charAt(from - 1))) from--;
  const prefix = sql.slice(from, cursor).toLowerCase();
  if (prefix === "" && !force && sql.charAt(from - 1) !== ".") return undefined;
  if (/^[0-9]/.test(prefix)) return undefined;

  const range = statementAt(sql, cursor) ?? { start: 0, end: sql.length };
  const tokens = tokenize(sql.slice(range.start, range.end)).filter((token) => token.kind !== "space" && token.kind !== "comment");
  const statement = sql.slice(range.start, range.end);
  const text = (token: Token | undefined) => (token ? unquote(statement.slice(token.start, token.end)) : "");
  const byName = new Map(tables.map((table) => [table.name.toLowerCase(), table]));

  // Tables the statement names, with their aliases: FROM t [AS] a, JOIN t [AS] a, UPDATE t, INTO t
  const aliases = new Map<string, { name: string; columns: string[] }>();
  tokens.forEach((token, i) => {
    if (!["FROM", "JOIN", "UPDATE", "INTO", ","].includes(word(statement, token))) return;
    const table = byName.get(text(tokens[i + 1]).toLowerCase());
    if (!table) return;
    aliases.set(table.name.toLowerCase(), table);
    let alias = tokens[i + 2];
    if (word(statement, alias) === "AS") alias = tokens[i + 3];
    if (alias && (alias.kind === "identifier" || alias.kind === "quoted")) aliases.set(text(alias).toLowerCase(), table);
  });

  const suggestions: Suggestion[] = [];
  const add = (suggestion: Suggestion) => {
    if (suggestion.label.toLowerCase().startsWith(prefix) && suggestion.label.toLowerCase() !== prefix) suggestions.push(suggestion);
  };
  const dot = from > 0 && sql.charAt(from - 1) === ".";
  if (dot) {
    const qualifierEnd = from - 1;
    let qualifierStart = qualifierEnd;
    if (sql.charAt(qualifierEnd - 1) === '"') {
      qualifierStart = sql.lastIndexOf('"', qualifierEnd - 2);
    } else {
      while (qualifierStart > 0 && IDENTIFIER_PART.test(sql.charAt(qualifierStart - 1))) qualifierStart--;
    }
    const qualifier = unquote(sql.slice(qualifierStart, qualifierEnd)).toLowerCase();
    const table = aliases.get(qualifier) ?? byName.get(qualifier);
    for (const column of table?.columns ?? []) add({ label: column, insert: sqlName(column), kind: "column", detail: table?.name ?? "" });
  } else {
    const mentioned = aliases.size > 0 ? [...new Set(aliases.values())] : tables;
    for (const table of mentioned) {
      for (const column of table.columns) add({ label: column, insert: sqlName(column), kind: "column", detail: table.name });
    }
    for (const table of tables) add({ label: table.name, insert: sqlName(table.name), kind: "table", detail: "table" });
    if (prefix !== "") for (const keyword of KEYWORDS) add({ label: keyword, insert: keyword, kind: "keyword", detail: "" });
  }
  // A statement starts with a keyword, and a table name follows FROM and its like; elsewhere columns come first
  const before = tokens.filter((token) => token.end + range.start <= from);
  const previous = word(statement, before[before.length - 1]);
  const order: Suggestion["kind"][] =
    before.length === 0 ? ["keyword", "table", "column"] : ["FROM", "JOIN", "INTO", "UPDATE", "TABLE"].includes(previous) ? ["table", "column", "keyword"] : ["column", "table", "keyword"];
  suggestions.sort((a, b) => order.indexOf(a.kind) - order.indexOf(b.kind));
  const seen = new Set<string>();
  const unique = suggestions.filter((suggestion) => {
    const key = `${suggestion.kind}:${suggestion.label}`;
    if (seen.has(key)) return false;
    seen.add(key);
    return true;
  });
  return unique.length === 0 ? undefined : { from, suggestions: unique.slice(0, MAX_SUGGESTIONS) };
}
