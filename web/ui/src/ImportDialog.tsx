import { createMemo, createSignal, For, Show } from "solid-js";
import { api, type TableSummary } from "./api";
import { Alert, Button, Dialog, DialogBody, DialogFooter, DialogHeader, Select, SelectInput } from "./components/ui";
import { parseCsv } from "./csv";

const PREVIEW_ROWS = 20;
/** The part of a CSV file read for the preview. */
const PREVIEW_BYTES = 256 * 1024;
const NEW_TABLE = "\u0000new";

type Format = "csv" | "json";

/** A field of the file: its position (CSV, arrays) or key (objects), and what the preview calls it. */
interface Source {
  key: number | string;
  label: string;
}

interface Preview {
  sources: Source[];
  rows: string[][];
}

function shown(value: unknown): string {
  if (value === null || value === undefined) return "";
  return typeof value === "string" ? value : JSON.stringify(value);
}

async function readPreview(file: File, format: Format, header: boolean): Promise<Preview> {
  if (format === "csv") {
    const records = parseCsv(await file.slice(0, PREVIEW_BYTES).text(), PREVIEW_ROWS + 1);
    const width = Math.max(0, ...records.map((record) => record.length));
    const names = header ? (records[0] ?? []) : [];
    const sources = Array.from({ length: width }, (_, i) => ({ key: i, label: names[i] || `column${i + 1}` }));
    return { sources, rows: records.slice(header ? 1 : 0, (header ? 1 : 0) + PREVIEW_ROWS) };
  }
  const parsed: unknown = JSON.parse(await file.text());
  if (!Array.isArray(parsed)) throw new Error("The JSON must be an array of objects or of arrays.");
  const items: unknown[] = parsed;
  if (items.every((item) => Array.isArray(item))) {
    const width = Math.max(0, ...items.map((item) => (Array.isArray(item) ? item.length : 0)));
    const sources = Array.from({ length: width }, (_, i) => ({ key: i, label: `column${i + 1}` }));
    return { sources, rows: items.slice(0, PREVIEW_ROWS).map((item) => (Array.isArray(item) ? item.map(shown) : [])) };
  }
  const keys: string[] = [];
  for (const item of items.slice(0, 1000)) {
    if (typeof item !== "object" || item === null || Array.isArray(item)) throw new Error("Every item of the JSON array must be an object.");
    for (const key of Object.keys(item)) if (!keys.includes(key)) keys.push(key);
  }
  const rows = items.slice(0, PREVIEW_ROWS).map((item) => keys.map((key) => shown((item as Record<string, unknown>)[key])));
  return { sources: keys.map((key) => ({ key, label: key })), rows };
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

export interface ImportDialogProps {
  open: boolean;
  onClose: () => void;
  tables: TableSummary[];
  /** The table the dialog starts with, if any. */
  initialTable: string | undefined;
  onImported: (table: string) => void;
}

/** Reads a CSV or JSON file, shows its first rows and which column each field goes to, then imports it in one transaction. */
export function ImportDialog(props: ImportDialogProps) {
  const [file, setFile] = createSignal<File>();
  const [format, setFormat] = createSignal<Format>("csv");
  const [header, setHeader] = createSignal(true);
  const [preview, setPreview] = createSignal<Preview>();
  const [previewFailure, setPreviewFailure] = createSignal("");
  const [target, setTarget] = createSignal(props.initialTable ?? NEW_TABLE);
  const [newName, setNewName] = createSignal("");
  // The column each source goes to, by source position; "" skips the source
  const [mapping, setMapping] = createSignal<string[]>([]);
  const [isImporting, setIsImporting] = createSignal(false);
  const [failure, setFailure] = createSignal("");
  const [done, setDone] = createSignal("");
  let readCount = 0;

  const tables = () => props.tables.filter((table) => table.type === "table");
  const targetColumns = () => tables().find((table) => table.name === target())?.columns ?? [];
  const isNew = () => target() === NEW_TABLE;

  function defaultMapping(sources: Source[]): string[] {
    if (isNew()) return sources.map((source) => source.label);
    const columns = targetColumns();
    return sources.map((source, i) => {
      const byName = columns.find((column) => column.toLowerCase() === source.label.toLowerCase());
      if (byName) return byName;
      return format() === "csv" && !header() ? (columns[i] ?? "") : "";
    });
  }

  async function refresh() {
    const current = ++readCount;
    const known = file();
    setPreviewFailure("");
    setDone("");
    if (!known) return setPreview(undefined);
    try {
      const next = await readPreview(known, format(), header());
      if (current !== readCount) return;
      setPreview(next);
      setMapping(defaultMapping(next.sources));
    } catch (error) {
      if (current !== readCount) return;
      setPreview(undefined);
      setPreviewFailure(messageOf(error));
    }
  }

  function chooseFile(chosen: File | undefined) {
    setFile(chosen);
    if (!chosen) return;
    setFormat(/\.json$/i.test(chosen.name) ? "json" : "csv");
    if (isNew()) setNewName(chosen.name.replace(/\.[^.]*$/, ""));
    void refresh();
  }

  function chooseTarget(value: string) {
    setTarget(value);
    const known = preview();
    if (known) setMapping(defaultMapping(known.sources));
  }

  const pairs = createMemo(() =>
    (preview()?.sources ?? []).flatMap((source, i): [number | string, string][] => {
      const column = (mapping()[i] ?? "").trim();
      return column === "" ? [] : [[source.key, column]];
    }),
  );
  const tableName = () => (isNew() ? newName().trim() : target());
  const problem = () => {
    if (!file()) return "Choose a file.";
    if (!preview()) return previewFailure() || "Reading the file…";
    if (tableName() === "") return "Name the new table.";
    if (pairs().length === 0) return "Choose at least one column.";
    const columns = pairs().map(([, column]) => column.toLowerCase());
    if (new Set(columns).size !== columns.length) return "Two fields go to the same column.";
    return "";
  };

  async function runImport() {
    const known = file();
    if (!known || problem() !== "") return;
    setIsImporting(true);
    setFailure("");
    try {
      const table = tableName();
      const result = await api.import({ table, format: format(), create: isNew(), header: format() === "csv" && header(), map: pairs() }, known);
      setDone(`Imported ${result.inserted} rows into ${table}.`);
      props.onImported(table);
      if (isNew()) setTarget(table);
    } catch (error) {
      setFailure(`Nothing was imported. ${messageOf(error)}`);
    } finally {
      setIsImporting(false);
    }
  }

  return (
    <Dialog open={props.open} onClose={props.onClose} size="lg">
      <DialogHeader>Import CSV or JSON</DialogHeader>
      <DialogBody>
        <div class="import__options">
          <input type="file" accept=".csv,.json,text/csv,application/json" onChange={(event) => chooseFile(event.currentTarget.files?.[0])} aria-label="File" />
          <SelectInput<Format>
            value={format()}
            onChange={(value) => {
              setFormat(value);
              void refresh();
            }}
            options={[
              { value: "csv", label: "CSV" },
              { value: "json", label: "JSON" },
            ]}
            aria-label="Format"
          />
          <Show when={format() === "csv"}>
            <label class="import__check">
              <input
                type="checkbox"
                checked={header()}
                onChange={(event) => {
                  setHeader(event.currentTarget.checked);
                  void refresh();
                }}
              />
              First row has the column names
            </label>
          </Show>
        </div>
        <div class="import__options">
          <Select
            label="Into"
            value={target()}
            onChange={chooseTarget}
            options={[{ value: NEW_TABLE, label: "A new table" }, ...tables().map((table) => ({ value: table.name, label: table.name }))]}
          />
          <Show when={isNew()}>
            <label class="import__name">
              <span>Table name</span>
              <input class="text-input" value={newName()} onInput={(event) => setNewName(event.currentTarget.value)} spellcheck={false} />
            </label>
          </Show>
        </div>
        <Show when={previewFailure()}>
          <Alert variant="danger">{previewFailure()}</Alert>
        </Show>
        <Show when={preview()}>
          {(known) => (
            <div class="result-scroll import__preview">
              <table class="result">
                <thead>
                  <tr>
                    <th class="row-number">field</th>
                    <For each={known().sources}>{(source) => <th>{source.label}</th>}</For>
                  </tr>
                  <tr>
                    <th class="row-number">column</th>
                    <For each={known().sources}>
                      {(_, i) => (
                        <th>
                          <Show
                            when={isNew()}
                            fallback={
                              <SelectInput
                                size="sm"
                                value={mapping()[i()] ?? ""}
                                onChange={(value) => setMapping((columns) => columns.map((column, j) => (j === i() ? value : column)))}
                                options={[{ value: "", label: "(skip)" }, ...targetColumns().map((column) => ({ value: column, label: column }))]}
                                aria-label={`Column for field ${i() + 1}`}
                              />
                            }
                          >
                            <input
                              class="text-input import__column"
                              value={mapping()[i()] ?? ""}
                              onInput={(event) => {
                                const value = event.currentTarget.value;
                                setMapping((columns) => columns.map((column, j) => (j === i() ? value : column)));
                              }}
                              placeholder="(skip)"
                              spellcheck={false}
                              aria-label={`Column for field ${i() + 1}`}
                            />
                          </Show>
                        </th>
                      )}
                    </For>
                  </tr>
                </thead>
                <tbody>
                  <For each={known().rows}>
                    {(row, index) => (
                      <tr>
                        <td class="row-number">{index() + 1}</td>
                        <For each={known().sources}>{(_, i) => <td class="cell">{row[i()] ?? ""}</td>}</For>
                      </tr>
                    )}
                  </For>
                </tbody>
              </table>
            </div>
          )}
        </Show>
        <p class="muted">
          {format() === "csv"
            ? "CSV values are stored as text; the column's type converts them, as SQLite's .import does."
            : "JSON numbers stay numbers, true and false become 1 and 0, and objects and arrays are stored as JSON text."}{" "}
          All rows are inserted in one transaction: if one fails, none is kept.
        </p>
        <Show when={failure()}>
          <Alert variant="danger">{failure()}</Alert>
        </Show>
        <Show when={done()}>
          <Alert variant="success">{done()}</Alert>
        </Show>
      </DialogBody>
      <DialogFooter>
        <span class="muted">{problem()}</span>
        <Button variant="ghost" onClick={props.onClose}>
          Close
        </Button>
        <Button variant="primary" loading={isImporting()} disabled={problem() !== ""} onClick={() => void runImport()}>
          Import
        </Button>
      </DialogFooter>
    </Dialog>
  );
}
