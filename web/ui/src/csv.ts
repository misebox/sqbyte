/**
 * Reads up to limit records of RFC 4180 CSV, the way the server reads a file it imports:
 * CRLF or LF ends a record, a leading BOM is skipped, and blank lines are skipped.
 */
export function parseCsv(text: string, limit: number): string[][] {
  const records: string[][] = [];
  let i = text.startsWith("\ufeff") ? 1 : 0;
  while (i < text.length && records.length < limit) {
    const fields: string[] = [];
    for (;;) {
      let value = "";
      if (text[i] === '"') {
        i++;
        while (i < text.length) {
          if (text[i] !== '"') value += text[i++];
          else if (text[i + 1] === '"') {
            value += '"';
            i += 2;
          } else {
            i++;
            break;
          }
        }
      }
      let end = i;
      while (end < text.length && text[end] !== "," && text[end] !== "\r" && text[end] !== "\n") end++;
      value += text.slice(i, end);
      i = end;
      fields.push(value);
      const separator = text[i++];
      if (separator === ",") continue;
      if (separator === "\r" && text[i] === "\n") i++;
      break;
    }
    if (fields.length !== 1 || fields[0] !== "") records.push(fields);
  }
  return records;
}
