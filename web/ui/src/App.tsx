import { createSignal, For, Match, onSettled, Show, Switch } from "solid-js";
import type { JSX } from "@solidjs/web";
import { api, type DatabaseInfo, type Opened, type Structure } from "./api";
import { BlockGrid } from "./BlockGrid";
import { Alert, Badge, Button, Spinner, Tab, TabList, TabPanel, Tabs } from "./components/ui";
import { ErView } from "./ErView";
import { ResultTable } from "./ResultTable";
import { SqlEditor } from "./SqlEditor";
import { StructureView } from "./StructureView";

type Load<T> = { status: "loading" } | { status: "ready"; value: T } | { status: "failed"; message: string };
type Selection = { kind: "sql" } | { kind: "er" } | { kind: "table"; name: string };

function settle<T>(result: PromiseSettledResult<T>): Load<T> {
  if (result.status === "fulfilled") return { status: "ready", value: result.value };
  return { status: "failed", message: result.reason instanceof Error ? result.reason.message : String(result.reason) };
}

function LoadView<T>(props: { load: Load<T>; children: (value: T) => JSX.Element }) {
  return (
    <Switch>
      <Match when={props.load.status === "loading"}>
        <div class="centered">
          <Spinner />
        </div>
      </Match>
      <Match when={props.load.status === "failed" && props.load}>
        {(failed) => <Alert variant="danger">{failed().message}</Alert>}
      </Match>
      <Match when={props.load.status === "ready" && props.load} keyed>
        {(ready) => props.children(ready.value)}
      </Match>
    </Switch>
  );
}

function RowsView(props: { table: string; opened: Opened }) {
  return (
    <Switch>
      <Match when={props.opened.mode === "all" && props.opened}>
        {(all) => (
          <>
            <Show when={all().truncated}>
              <p class="muted">Only the first {all().rows.length} rows are shown.</p>
            </Show>
            <ResultTable columns={all().columns} rows={all().rows} />
          </>
        )}
      </Match>
      <Match when={props.opened.mode === "blocks" && props.opened}>
        {(blocks) => (
          <BlockGrid
            table={props.table}
            columns={blocks().columns}
            rowCount={blocks().rowCount}
            blockSize={blocks().blockSize}
            keys={blocks().keys}
          />
        )}
      </Match>
    </Switch>
  );
}

function prefersDark(): boolean {
  return window.matchMedia("(prefers-color-scheme: dark)").matches;
}

export function App() {
  const [info, setInfo] = createSignal<Load<DatabaseInfo>>({ status: "loading" });
  const [selection, setSelection] = createSignal<Selection>({ kind: "sql" });
  const [tab, setTab] = createSignal("rows");
  const [opened, setOpened] = createSignal<Load<Opened>>({ status: "loading" });
  const [structure, setStructure] = createSignal<Load<Structure>>({ status: "loading" });
  const [isDark, setIsDark] = createSignal(prefersDark());
  const [hasOpenedEr, setHasOpenedEr] = createSignal(false);
  const [schemaRevision, setSchemaRevision] = createSignal(0);
  let openCount = 0;

  async function loadInfo() {
    const [result] = await Promise.allSettled([api.info()]);
    setInfo(settle(result));
  }

  function openEr() {
    setHasOpenedEr(true);
    setSelection({ kind: "er" });
  }

  function handleWrite() {
    setSchemaRevision((revision) => revision + 1);
    void loadInfo();
  }

  async function openTable(name: string) {
    const current = ++openCount;
    setSelection({ kind: "table", name });
    setOpened({ status: "loading" });
    setStructure({ status: "loading" });
    const [rows, columns] = await Promise.allSettled([api.open(name), api.structure(name)]);
    if (current !== openCount) return;
    setOpened(settle(rows));
    setStructure(settle(columns));
  }

  function applyTheme(dark: boolean) {
    setIsDark(dark);
    document.documentElement.setAttribute("data-theme", dark ? "dark" : "light");
  }

  onSettled(() => {
    applyTheme(prefersDark());
    void loadInfo();
  });

  const selectedTable = () => {
    const current = selection();
    return current.kind === "table" ? current.name : undefined;
  };
  const readyInfo = () => {
    const current = info();
    return current.status === "ready" ? current.value : undefined;
  };
  const isReadOnly = () => readyInfo()?.readOnly ?? false;

  return (
    <div class="app">
      <header class="app__bar">
        <strong>sqbyte-web</strong>
        <Show when={readyInfo()}>
          {(ready) => (
            <>
              <span class="app__file">{ready().file}</span>
              <Show when={ready().readOnly}>
                <Badge variant="warning">read-only</Badge>
              </Show>
            </>
          )}
        </Show>
        <span class="app__spacer" />
        <Button variant="ghost" size="sm" onClick={() => applyTheme(!isDark())}>
          {isDark() ? "Light" : "Dark"}
        </Button>
      </header>
      <nav class="app__side" aria-label="Tables">
        <button
          type="button"
          class={["side-item", { "side-item--active": selection().kind === "sql" }]}
          onClick={() => setSelection({ kind: "sql" })}
        >
          SQL
        </button>
        <button type="button" class={["side-item", { "side-item--active": selection().kind === "er" }]} onClick={openEr}>
          ER diagram
        </button>
        <LoadView load={info()}>
          {(value) => (
            <For each={value.tables} fallback={<p class="muted side-note">No tables</p>}>
              {(table) => (
                <button
                  type="button"
                  class={["side-item", { "side-item--active": selectedTable() === table.name }]}
                  onClick={() => void openTable(table.name)}
                  title={`${table.columns} columns`}
                >
                  <span class="side-item__name">{table.name}</span>
                  <Show when={table.type === "view"}>
                    <span class="side-item__kind">view</span>
                  </Show>
                </button>
              )}
            </For>
          )}
        </LoadView>
      </nav>
      <main class="app__main">
        <div class="app__panel" hidden={selection().kind !== "sql"}>
          <SqlEditor readOnly={isReadOnly()} onWrite={handleWrite} />
        </div>
        <Show when={hasOpenedEr()}>
          <div class="app__panel" hidden={selection().kind !== "er"}>
            <ErView
              revision={schemaRevision()}
              isDark={isDark()}
              fileName={readyInfo()?.file ?? ""}
              onOpenTable={(name) => void openTable(name)}
            />
          </div>
        </Show>
        <Show when={selectedTable()} keyed>
          {(name) => (
            <Tabs value={tab()} onChange={setTab} class="app__panel">
              <TabList>
                <Tab value="rows">Rows</Tab>
                <Tab value="structure">Structure</Tab>
              </TabList>
              <TabPanel value="rows" class="app__tab-panel">
                <LoadView load={opened()}>{(value) => <RowsView table={name} opened={value} />}</LoadView>
              </TabPanel>
              <TabPanel value="structure" class="app__tab-panel">
                <LoadView load={structure()}>{(value) => <StructureView structure={value} />}</LoadView>
              </TabPanel>
            </Tabs>
          )}
        </Show>
      </main>
    </div>
  );
}
