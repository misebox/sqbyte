import type { Cell } from "./api";

const MIN_INT = -(2n ** 63n);
const MAX_INT = 2n ** 63n - 1n;
const INTEGER = /^[+-]?\d+$/;
const HEX = /^([+-]?)0x([0-9a-f]{1,16})$/i;
const REAL = /^[+-]?(\d+\.?\d*|\.\d+)(e[+-]?\d+)?$/i;

function toCell(value: bigint): Cell {
  return Number.isSafeInteger(Number(value)) ? Number(value) : { int: value.toString() };
}

/** SQLite's rules for the affinity of a declared type. Only TEXT changes how input is read. */
export function isTextAffinity(declaredType: string): boolean {
  const type = declaredType.toUpperCase();
  return !type.includes("INT") && (type.includes("CHAR") || type.includes("CLOB") || type.includes("TEXT"));
}

/**
 * Reads what was typed into a cell the way the SQLite CLI reads a literal:
 * text that looks like an integer or a real is a number, anything else is text.
 * In a column with TEXT affinity everything is text, so "007" stays "007".
 * The column's affinity then converts the value as it would convert the literal.
 */
export function parseInput(text: string, declaredType: string): Cell {
  if (isTextAffinity(declaredType)) return text;
  if (INTEGER.test(text)) {
    const value = BigInt(text);
    return value < MIN_INT || value > MAX_INT ? { real: text } : toCell(value);
  }
  // A hexadecimal literal is a 64-bit two's complement integer
  const hex = HEX.exec(text);
  if (hex) {
    const value = BigInt.asIntN(64, BigInt(`0x${hex[2]}`));
    return toCell(hex[1] === "-" ? BigInt.asIntN(64, -value) : value);
  }
  if (REAL.test(text)) return { real: text };
  return text;
}

/** The text an editor starts with. */
export function editText(cell: Cell): string {
  if (cell === null) return "";
  if (typeof cell === "number" || typeof cell === "string") return String(cell);
  if ("int" in cell) return cell.int;
  if ("real" in cell) return cell.real;
  return "";
}

export function isBlob(cell: Cell): cell is { blob: string; size: number } {
  return typeof cell === "object" && cell !== null && "blob" in cell;
}

export function sameCell(a: Cell, b: Cell): boolean {
  return JSON.stringify(a) === JSON.stringify(b);
}

export function quoteIdentifier(name: string): string {
  return `"${name.replaceAll('"', '""')}"`;
}

/** The value as an SQL literal; undefined for NULL and for BLOBs the server sent only in part. */
export function literal(cell: Cell): string | undefined {
  if (cell === null) return undefined;
  if (typeof cell === "number") return String(cell);
  if (typeof cell === "string") return `'${cell.replaceAll("'", "''")}'`;
  if ("int" in cell) return cell.int;
  if ("real" in cell) return /^-?Inf$/.test(cell.real) ? cell.real.replace("Inf", "1e999") : cell.real;
  return cell.blob.length / 2 === cell.size ? `X'${cell.blob}'` : undefined;
}

/** A WHERE condition that matches rows whose columns equal the values, or undefined if a value cannot be matched. */
export function equalsCondition(columns: string[], values: Cell[]): string | undefined {
  const parts = [];
  for (const [i, column] of columns.entries()) {
    const value = literal(values[i] ?? null);
    if (value === undefined) return undefined;
    parts.push(`${quoteIdentifier(column)} = ${value}`);
  }
  return parts.join(" AND ");
}

const IMAGE_TYPES: [string, RegExp][] = [
  ["image/png", /^89504e470d0a1a0a/],
  ["image/jpeg", /^ffd8ff/],
  ["image/gif", /^474946383[79]61/],
  ["image/webp", /^52494646.{8}57454250/],
];

/** The image type that the BLOB's first bytes announce. */
export function imageType(cell: Cell): string | undefined {
  if (!isBlob(cell)) return undefined;
  return IMAGE_TYPES.find(([, magic]) => magic.test(cell.blob))?.[0];
}

/** Text that holds a JSON object or array, pretty-printed. */
export function prettyJson(cell: Cell): string | undefined {
  if (typeof cell !== "string" || !/^\s*[[{]/.test(cell)) return undefined;
  try {
    return JSON.stringify(JSON.parse(cell), null, 2);
  } catch {
    return undefined;
  }
}

export function formatBytes(size: number): string {
  if (size < 1024) return `${size} B`;
  if (size < 1024 * 1024) return `${(size / 1024).toFixed(1)} KB`;
  return `${(size / 1024 / 1024).toFixed(1)} MB`;
}

export function base64(bytes: Uint8Array): string {
  let text = "";
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) text += String.fromCharCode(...bytes.subarray(i, i + chunk));
  return btoa(text);
}
