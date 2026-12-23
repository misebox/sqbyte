import { createSignal, For, Match, onSettled, Show, Switch } from "solid-js";
import type { JSX } from "@solidjs/web";
import { api, type DatabaseInfo, type Structure, type View } from "./api";
import { Alert, Badge, Button, Spinner, Tab, TabList, TabPanel, Tabs } from "./components/ui";
import { ErView } from "./ErView";
import { changeCount, emptyPending, type Pending } from "./pending";
import { SqlEditor } from "./SqlEditor";
import { StructureView } from "./StructureView";
import { TableView } from "./TableView";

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

const defaultView: View = { filter: "", sort: "", descending: false };

function prefersDark(): boolean {
  return window.matchMedia("(prefers-color-scheme: dark)").matches;
}

export function App() {
  const [info, setInfo] = createSignal<Load<DatabaseInfo>>({ status: "loading" });
  const [selection, setSelection] = createSignal<Selection>({ kind: "sql" });
  const [tab, setTab] = createSignal("rows");
  const [structure, setStructure] = createSignal<Load<Structure>>({ status: "loading" });
  const [isDark, setIsDark] = createSignal(prefersDark());
  const [hasOpenedEr, setHasOpenedEr] = createSignal(false);
  const [schemaRevision, setSchemaRevision] = createSignal(0);
  const [sql, setSql] = createSignal("");
  // Kept per table, so that switching tables loses neither the filter nor unsaved edits.
  const [views, setViews] = createSignal<ReadonlyMap<string, View>>(new Map());
  const [pendings, setPendings] = createSignal<ReadonlyMap<string, Pending>>(new Map());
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

  async function openTable(name: string, view?: View) {
    if (view) setViews((known) => new Map(known).set(name, view));
    setTab("rows");
    if (selectedTable() === name) return;
    const current = ++openCount;
    setSelection({ kind: "table", name });
    setStructure({ status: "loading" });
    const [columns] = await Promise.allSettled([api.structure(name)]);
    if (current !== openCount) return;
    setStructure(settle(columns));
  }

  function copySql(text: string) {
    setSql(text);
    setSelection({ kind: "sql" });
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
                  <Show when={changeCount(pendings().get(table.name) ?? emptyPending) > 0}>
                    <span class="side-item__unsaved" title="Unsaved changes">
                      ●
                    </span>
                  </Show>
                </button>
              )}
            </For>
          )}
        </LoadView>
      </nav>
      <main class="app__main">
        <div class="app__panel" hidden={selection().kind !== "sql"}>
          <SqlEditor sql={sql()} onSqlChange={setSql} readOnly={isReadOnly()} onWrite={handleWrite} />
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
                <LoadView load={structure()}>
                  {(value) => (
                    <TableView
                      table={name}
                      structure={value}
                      view={views().get(name) ?? defaultView}
                      onViewChange={(view) => setViews((known) => new Map(known).set(name, view))}
                      pending={pendings().get(name) ?? emptyPending}
                      onPendingChange={(pending) => setPendings((known) => new Map(known).set(name, pending))}
                      serverReadOnly={isReadOnly()}
                      revision={schemaRevision()}
                      onCopySql={copySql}
                      onOpenTable={(table, view) => void openTable(table, view)}
                    />
                  )}
                </LoadView>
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
