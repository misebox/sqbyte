import { createSignal, For, Show } from "solid-js";
import { api, type SqlResponse, type StatementResult } from "./api";
import { Alert, Button, Kbd } from "./components/ui";
import { ResultTable } from "./ResultTable";

const isMac = navigator.platform.startsWith("Mac");

function summary(result: StatementResult): string {
  const parts = [];
  if (result.columns.length > 0) parts.push(`${result.rows.length}${result.truncated ? "+" : ""} rows`);
  if (result.changes !== null) parts.push(`${result.changes} rows changed`);
  parts.push(`${result.elapsedMs.toFixed(1)} ms`);
  return parts.join(" · ");
}

export interface SqlEditorProps {
  sql: string;
  onSqlChange: (sql: string) => void;
  readOnly: boolean;
  /** Called after statements that may have changed the database ran. */
  onWrite: () => void;
}

export function SqlEditor(props: SqlEditorProps) {
  const sql = () => props.sql;
  const [isRunning, setIsRunning] = createSignal(false);
  const [response, setResponse] = createSignal<SqlResponse>();
  const [failure, setFailure] = createSignal("");

  async function run() {
    if (isRunning() || sql().trim() === "") return;
    setIsRunning(true);
    setFailure("");
    try {
      const result = await api.sql(sql());
      setResponse(result);
      if (result.results.some((statement) => statement.changes !== null)) props.onWrite();
    } catch (error) {
      setResponse(undefined);
      setFailure(error instanceof Error ? error.message : String(error));
    } finally {
      setIsRunning(false);
    }
  }

  function handleKeyDown(event: KeyboardEvent) {
    if (event.key !== "Enter" || !(event.metaKey || event.ctrlKey)) return;
    event.preventDefault();
    void run();
  }

  return (
    <div class="sql-editor">
      <textarea
        class="sql-editor__input"
        value={props.sql}
        onInput={(event) => props.onSqlChange(event.currentTarget.value)}
        onKeyDown={handleKeyDown}
        placeholder="SELECT * FROM ..."
        spellcheck={false}
        aria-label="SQL"
      />
      <div class="sql-editor__actions">
        <Button variant="primary" onClick={() => void run()} loading={isRunning()}>
          Run
        </Button>
        <span class="muted">
          <Kbd>{isMac ? "⌘" : "Ctrl"}</Kbd> + <Kbd>Enter</Kbd>
        </span>
        <Show when={props.readOnly}>
          <span class="muted">Read-only: statements that write are refused.</span>
        </Show>
      </div>
      <Show when={failure()}>
        <Alert variant="danger">{failure()}</Alert>
      </Show>
      <Show when={response()}>
        {(known) => (
          <div class="sql-editor__results">
            <For each={known().results}>
              {(result) => (
                <section class="statement-result">
                  <header class="statement-result__header">
                    <code class="statement-result__sql">{result.sql}</code>
                    <span class="muted">{summary(result)}</span>
                  </header>
                  <Show when={result.truncated}>
                    <p class="muted">Only the first {result.rows.length} rows are shown.</p>
                  </Show>
                  <Show when={result.columns.length > 0}>
                    <ResultTable columns={result.columns} rows={result.rows} />
                  </Show>
                </section>
              )}
            </For>
            <Show when={known().error}>
              {(error) => (
                <Alert variant="danger">
                  <code class="statement-result__sql">{error().sql}</code>
                  <div>{error().message}</div>
                </Alert>
              )}
            </Show>
          </div>
        )}
      </Show>
    </div>
  );
}
