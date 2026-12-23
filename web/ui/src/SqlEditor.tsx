import { createMemo, createSignal, For, onSettled, Show } from "solid-js";
import { api, type ExportFormat, type SqlResponse, type StatementResult } from "./api";
import { CodeInput } from "./CodeInput";
import { Alert, Button, Dialog, DialogBody, DialogHeader, Kbd } from "./components/ui";
import { fileNameOf, saveBlob } from "./download";
import { addToHistory, loadHistory } from "./history";
import { isPlan, PlanTree } from "./PlanTree";
import { ResultTable } from "./ResultTable";
import { indexOfByte, lineAndColumn, statementAt } from "./sql";

const isMac = navigator.platform.startsWith("Mac");
const MOD = isMac ? "⌘" : "Ctrl";
const MAX_TABS = 20;
const EXPLAIN = "EXPLAIN QUERY PLAN ";

/** One run: the SQL sent and what came back. base is where the SQL sent starts in the editor's text. */
interface ResultTab {
  id: number;
  sql: string;
  base: number;
  /** For EXPLAIN QUERY PLAN, the length of the prefix the editor added. */
  prefix: number;
  state: { status: "running" } | { status: "done"; response: SqlResponse } | { status: "failed"; message: string };
}

function summary(result: StatementResult): string {
  const parts = [];
  if (result.columns.length > 0) parts.push(`${result.rows.length}${result.truncated ? "+" : ""} rows`);
  if (result.changes !== null) parts.push(`${result.changes} rows changed`);
  parts.push(`${result.elapsedMs.toFixed(1)} ms`);
  return parts.join(" · ");
}

function tabLabel(tab: ResultTab): string {
  const text = tab.sql.slice(tab.prefix).replace(/\s+/g, " ").trim();
  return `${tab.prefix > 0 ? "Plan: " : ""}${text.length > 28 ? `${text.slice(0, 28)}…` : text}`;
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** What the command palette can ask the editor to do. */
export interface SqlEditorCommands {
  run: (all: boolean) => void;
  explain: () => void;
  showHistory: () => void;
  focus: () => void;
}

export interface SqlEditorProps {
  sql: string;
  onSqlChange: (sql: string) => void;
  tables: { name: string; columns: string[] }[];
  readOnly: boolean;
  /** Called after statements that may have changed the database ran. */
  onWrite: () => void;
  onCommands: (commands: SqlEditorCommands) => void;
}

export function SqlEditor(props: SqlEditorProps) {
  const [tabs, setTabs] = createSignal<ResultTab[]>([]);
  const [activeId, setActiveId] = createSignal(0);
  const [errorAt, setErrorAt] = createSignal<number>();
  const [history, setHistory] = createSignal(loadHistory());
  const [isHistoryOpen, setIsHistoryOpen] = createSignal(false);
  const [historyQuery, setHistoryQuery] = createSignal("");
  const [exportFailure, setExportFailure] = createSignal("");
  let textarea: HTMLTextAreaElement | undefined;
  let nextId = 1;

  const activeTab = () => tabs().find((tab) => tab.id === activeId());
  const isRunning = () => tabs().some((tab) => tab.state.status === "running");

  /** The selection, or else the statement under the cursor, or everything. */
  function target(all: boolean): { start: number; end: number } | undefined {
    const text = props.sql;
    if (all || !textarea) return { start: 0, end: text.length };
    if (textarea.selectionStart !== textarea.selectionEnd) return { start: textarea.selectionStart, end: textarea.selectionEnd };
    return statementAt(text, textarea.selectionStart);
  }

  function showError(tab: ResultTab, response: SqlResponse) {
    const offset = response.error?.offset;
    if (offset === null || offset === undefined) return;
    const sent = indexOfByte(tab.sql, offset);
    // An error in the EXPLAIN QUERY PLAN prefix has no place in the editor's text
    if (sent < tab.prefix) return;
    const index = tab.base + sent - tab.prefix;
    // The text may have changed while the statement ran
    if (index > props.sql.length) return;
    setErrorAt(index);
    textarea?.focus();
    textarea?.setSelectionRange(index, index);
  }

  async function execute(sql: string, base: number, prefix: number) {
    if (isRunning() || sql.slice(prefix).trim() === "") return;
    const tab: ResultTab = { id: nextId++, sql, base, prefix, state: { status: "running" } };
    setTabs((known) => [...known, tab].slice(-MAX_TABS));
    setActiveId(tab.id);
    setErrorAt(undefined);
    setExportFailure("");
    let done: ResultTab;
    try {
      const response = await api.sql(sql);
      done = { ...tab, state: { status: "done", response } };
      setHistory((entries) => addToHistory(entries, sql.slice(prefix).trim(), response.error !== null));
      showError(tab, response);
      if (response.results.some((statement) => statement.changes !== null)) props.onWrite();
    } catch (error) {
      done = { ...tab, state: { status: "failed", message: messageOf(error) } };
    }
    setTabs((known) => known.map((other) => (other.id === tab.id ? done : other)));
  }

  function run(all: boolean) {
    const range = target(all);
    if (range) void execute(props.sql.slice(range.start, range.end), range.start, 0);
  }

  function explain() {
    const range = target(false);
    if (!range) return;
    const statement = props.sql.slice(range.start, range.end).replace(/;\s*$/, "");
    void execute(EXPLAIN + statement, range.start, EXPLAIN.length);
  }

  function closeTab(id: number) {
    const known = tabs();
    const index = known.findIndex((tab) => tab.id === id);
    const rest = known.filter((tab) => tab.id !== id);
    setTabs(rest);
    if (activeId() === id) setActiveId(rest[Math.min(index, rest.length - 1)]?.id ?? 0);
  }

  async function exportResult(result: StatementResult, format: ExportFormat) {
    setExportFailure("");
    try {
      saveBlob(await api.exportQuery(result.sql, format), fileNameOf("query", format));
    } catch (error) {
      setExportFailure(messageOf(error));
    }
  }

  const foundHistory = createMemo(() => {
    const query = historyQuery().trim().toLowerCase();
    return query === "" ? history() : history().filter((entry) => entry.sql.toLowerCase().includes(query));
  });

  function useHistory(sql: string) {
    props.onSqlChange(sql);
    setIsHistoryOpen(false);
    queueMicrotask(() => textarea?.focus());
  }

  function showHistory() {
    setHistoryQuery("");
    setIsHistoryOpen(true);
  }

  onSettled(() => {
    props.onCommands({ run, explain, showHistory, focus: () => textarea?.focus() });
  });

  return (
    <div class="sql-editor">
      <CodeInput
        value={props.sql}
        onChange={(sql) => {
          setErrorAt(undefined);
          props.onSqlChange(sql);
        }}
        tables={props.tables}
        errorAt={errorAt()}
        onRun={run}
        textareaRef={(element) => (textarea = element)}
      />
      <div class="sql-editor__actions">
        <Button variant="primary" onClick={() => run(false)} loading={isRunning()} title={`Run the selection or the statement under the cursor (${MOD}+Enter)`}>
          Run
        </Button>
        <Button variant="ghost" onClick={() => run(true)} disabled={isRunning()} title={`Run everything (${MOD}+Shift+Enter)`}>
          Run all
        </Button>
        <Button variant="ghost" onClick={explain} disabled={isRunning()} title="Show the plan of the statement under the cursor">
          Explain
        </Button>
        <Button variant="ghost" onClick={showHistory}>
          History
        </Button>
        <span class="muted sql-editor__keys">
          <Kbd>{MOD}</Kbd> <Kbd>Enter</Kbd> runs the statement under the cursor · <Kbd>Ctrl</Kbd> <Kbd>Space</Kbd> completes
        </span>
        <Show when={props.readOnly}>
          <span class="muted">Read-only: statements that write are refused.</span>
        </Show>
      </div>
      <Show when={tabs().length > 0}>
        <div class="result-tabs" role="tablist" aria-label="Results">
          <For each={tabs()}>
            {(tab) => (
              <div class={["result-tab", { "result-tab--active": tab.id === activeId() }]}>
                <button
                  type="button"
                  role="tab"
                  aria-selected={tab.id === activeId() ? "true" : "false"}
                  class="result-tab__label"
                  title={tab.sql}
                  onClick={() => setActiveId(tab.id)}
                >
                  {tabLabel(tab)}
                </button>
                <button type="button" class="result-tab__close" aria-label="Close result" onClick={() => closeTab(tab.id)}>
                  ×
                </button>
              </div>
            )}
          </For>
        </div>
      </Show>
      <Show when={exportFailure()}>
        <Alert variant="danger">{exportFailure()}</Alert>
      </Show>
      <Show when={activeTab()} keyed>
        {(tab) => (
          <div class="sql-editor__results" role="tabpanel">
            <Show when={tab.state.status === "running"}>
              <p class="muted">Running…</p>
            </Show>
            <Show when={tab.state.status === "failed" && tab.state}>
              {(failed) => <Alert variant="danger">{failed().message}</Alert>}
            </Show>
            <Show when={tab.state.status === "done" && tab.state}>
              {(done) => (
                <>
                  <For each={done().response.results}>
                    {(result) => (
                      <section class="statement-result">
                        <header class="statement-result__header">
                          <code class="statement-result__sql">{result.sql}</code>
                          <span class="muted">{summary(result)}</span>
                          <Show when={result.changes === null && result.columns.length > 0 && !isPlan(result)}>
                            <span class="statement-result__export">
                              <For each={["csv", "json", "sql"] as const}>
                                {(format) => (
                                  <Button size="sm" variant="ghost" onClick={() => void exportResult(result, format)} title={`Download all rows as ${format.toUpperCase()}`}>
                                    {format.toUpperCase()}
                                  </Button>
                                )}
                              </For>
                            </span>
                          </Show>
                        </header>
                        <Show when={result.truncated}>
                          <p class="muted">Only the first {result.rows.length} rows are shown. Downloads have every row.</p>
                        </Show>
                        <Show when={isPlan(result)} fallback={<Show when={result.columns.length > 0}><ResultTable columns={result.columns} rows={result.rows} /></Show>}>
                          <PlanTree result={result} />
                        </Show>
                      </section>
                    )}
                  </For>
                  <Show when={done().response.error}>
                    {(error) => (
                      <Alert variant="danger">
                        <code class="statement-result__sql">{error().sql}</code>
                        <div>
                          {error().message}
                          <Show when={errorAt() !== undefined}>
                            {" "}
                            (line {lineAndColumn(props.sql, errorAt() ?? 0).line}, column {lineAndColumn(props.sql, errorAt() ?? 0).column})
                          </Show>
                        </div>
                      </Alert>
                    )}
                  </Show>
                </>
              )}
            </Show>
          </div>
        )}
      </Show>
      <Dialog open={isHistoryOpen()} onClose={() => setIsHistoryOpen(false)} size="lg">
        <DialogHeader>SQL history</DialogHeader>
        <DialogBody>
          <input
            class="text-input"
            ref={(input) => queueMicrotask(() => input.focus())}
            value={historyQuery()}
            onInput={(event) => setHistoryQuery(event.currentTarget.value)}
            placeholder="Search"
            spellcheck={false}
            aria-label="Search the history"
          />
          <ul class="history-list">
            <For each={foundHistory()} fallback={<li class="muted">No SQL has run yet.</li>}>
              {(entry) => (
                <li>
                  <button type="button" class="history-list__item" onClick={() => useHistory(entry.sql)}>
                    <pre class={["history-list__sql", { "history-list__sql--failed": entry.failed }]}>{entry.sql}</pre>
                    <span class="muted">{new Date(entry.ranAt).toLocaleString()}{entry.failed ? " · failed" : ""}</span>
                  </button>
                </li>
              )}
            </For>
          </ul>
        </DialogBody>
      </Dialog>
    </div>
  );
}
