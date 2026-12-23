import { createMemo, createSignal, For, Match, onCleanup, onSettled, Show, Switch } from "solid-js";
import type { JSX } from "@solidjs/web";
import { api, type DatabaseInfo, type ExportFormat, type Structure, type View } from "./api";
import { CommandPalette, type Command } from "./CommandPalette";
import { Alert, Badge, Button, Kbd, Spinner, Tab, TabList, TabPanel, Tabs } from "./components/ui";
import { fileNameOf, safeFileName, saveBlob } from "./download";
import { ErView } from "./ErView";
import { ImportDialog } from "./ImportDialog";
import { changeCount, emptyPending, type Pending } from "./pending";
import { SqlEditor, type SqlEditorCommands } from "./SqlEditor";
import { StructureView } from "./StructureView";
import { TableView, type TableCommands } from "./TableView";

type Load<T> = { status: "loading" } | { status: "ready"; value: T } | { status: "failed"; message: string };
type Selection = { kind: "sql" } | { kind: "er" } | { kind: "table"; name: string };

const MOD = navigator.platform.startsWith("Mac") ? "⌘" : "Ctrl";
/** How long to wait before asking again when /api/changes fails, for example while the server restarts. */
const RETRY_MS = 3000;

function settle<T>(result: PromiseSettledResult<T>): Load<T> {
  if (result.status === "fulfilled") return { status: "ready", value: result.value };
  return { status: "failed", message: messageOf(result.reason) };
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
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

/** notice is shown once when the app opens, or not at all when empty. onSignOut is given when the server asks for a password. */
export function App(props: { notice: string; onSignOut: (() => void) | undefined }) {
  const [openNotice, setOpenNotice] = createSignal(props.notice);
  const [info, setInfo] = createSignal<Load<DatabaseInfo>>({ status: "loading" });
  const [selection, setSelection] = createSignal<Selection>({ kind: "sql" });
  const [tab, setTab] = createSignal("rows");
  const [structure, setStructure] = createSignal<Load<Structure>>({ status: "loading" });
  const [isDark, setIsDark] = createSignal(prefersDark());
  const [hasOpenedEr, setHasOpenedEr] = createSignal(false);
  const [schemaRevision, setSchemaRevision] = createSignal(0);
  const [externalRevision, setExternalRevision] = createSignal(0);
  const [sql, setSql] = createSignal("");
  // Kept per table, so that switching tables loses neither the filter nor unsaved edits.
  const [views, setViews] = createSignal<ReadonlyMap<string, View>>(new Map());
  const [pendings, setPendings] = createSignal<ReadonlyMap<string, Pending>>(new Map());
  /** Tables with unsaved edits that another program may have changed since. */
  const [staleTables, setStaleTables] = createSignal<ReadonlySet<string>>(new Set());
  const [isPaletteOpen, setIsPaletteOpen] = createSignal(false);
  const [importTable, setImportTable] = createSignal<{ table: string | undefined }>();
  const [notice, setNotice] = createSignal("");
  const [sqlCommands, setSqlCommands] = createSignal<SqlEditorCommands>();
  const [tableCommands, setTableCommands] = createSignal<TableCommands>();
  const watcher = new AbortController();
  let isWatching = false;
  let openCount = 0;
  onCleanup(() => watcher.abort());

  async function loadInfo() {
    const [result] = await Promise.allSettled([api.info()]);
    setInfo(settle(result));
    if (result.status === "fulfilled" && !isWatching) {
      isWatching = true;
      void watchChanges(result.value.version);
    }
  }

  /**
   * Asks the server, one request at a time, to answer when the database changes. A request waits up to
   * about 20 seconds. EventSource cannot send the token header, so this uses fetch, which can.
   */
  async function watchChanges(start: number) {
    let version = start;
    while (!watcher.signal.aborted) {
      try {
        const next = (await api.changes(version, watcher.signal)).version;
        if (next === version) continue;
        version = next;
        void handleExternalChange();
      } catch {
        if (watcher.signal.aborted) return;
        await new Promise((resolve) => setTimeout(resolve, RETRY_MS));
      }
    }
  }

  async function handleExternalChange() {
    const before = readyInfo()?.tables;
    setStaleTables((known) => {
      const next = new Set(known);
      for (const [name, pending] of pendings()) if (changeCount(pending) > 0) next.add(name);
      return next;
    });
    setExternalRevision((revision) => revision + 1);
    await loadInfo();
    // The structure is read again only when the open table's columns changed, since that redraws the table
    const name = selectedTable();
    if (name === undefined) return;
    const summary = (tables: DatabaseInfo["tables"] | undefined) => JSON.stringify(tables?.find((table) => table.name === name));
    if (summary(before) !== summary(readyInfo()?.tables)) void loadStructure(name);
  }

  function clearStale(name: string) {
    setStaleTables((known) => {
      const next = new Set(known);
      next.delete(name);
      return next;
    });
  }

  function openEr() {
    setHasOpenedEr(true);
    setSelection({ kind: "er" });
  }

  function openSql() {
    setSelection({ kind: "sql" });
    queueMicrotask(() => sqlCommands()?.focus());
  }

  function handleWrite() {
    setSchemaRevision((revision) => revision + 1);
    void loadInfo();
  }

  async function loadStructure(name: string) {
    const current = ++openCount;
    const [columns] = await Promise.allSettled([api.structure(name)]);
    if (current !== openCount) return;
    setStructure(settle(columns));
  }

  async function openTable(name: string, view?: View) {
    if (view) setViews((known) => new Map(known).set(name, view));
    setTab("rows");
    if (selectedTable() === name) return;
    setSelection({ kind: "table", name });
    setStructure({ status: "loading" });
    await loadStructure(name);
  }

  function copySql(text: string) {
    setSql(text);
    openSql();
  }

  function applyTheme(dark: boolean) {
    setIsDark(dark);
    document.documentElement.setAttribute("data-theme", dark ? "dark" : "light");
  }

  async function saveFrom(read: () => Promise<Blob>, fileName: string) {
    setNotice("");
    try {
      saveBlob(await read(), fileName);
    } catch (error) {
      setNotice(`Download failed: ${messageOf(error)}`);
    }
  }

  function exportTable(table: string, format: ExportFormat) {
    void saveFrom(() => api.exportTable(table, format), fileNameOf(table, format));
  }

  function downloadDatabase() {
    void saveFrom(api.download, safeFileName(readyInfo()?.file ?? "database.db"));
  }

  function openImport() {
    setImportTable({ table: selectedTable() });
  }

  function handleKeyDown(event: KeyboardEvent) {
    if (!(event.metaKey || event.ctrlKey) || event.key.toLowerCase() !== "k") return;
    event.preventDefault();
    setIsPaletteOpen((open) => !open);
  }

  onSettled(() => {
    applyTheme(prefersDark());
    void loadInfo();
    window.addEventListener("keydown", handleKeyDown, true);
  });
  onCleanup(() => window.removeEventListener("keydown", handleKeyDown, true));

  const selectedTable = () => {
    const current = selection();
    return current.kind === "table" ? current.name : undefined;
  };
  const readyInfo = () => {
    const current = info();
    return current.status === "ready" ? current.value : undefined;
  };
  const isReadOnly = () => readyInfo()?.readOnly ?? false;

  const commands = createMemo((): Command[] => {
    const list: Command[] = [];
    const editor = (run: (commands: SqlEditorCommands) => void) => () => {
      setSelection({ kind: "sql" });
      const known = sqlCommands();
      if (known) run(known);
    };
    for (const table of readyInfo()?.tables ?? []) {
      list.push({ group: table.type === "view" ? "View" : "Table", label: table.name, run: () => void openTable(table.name) });
    }
    list.push(
      { group: "Go to", label: "SQL editor", run: openSql },
      { group: "Go to", label: "ER diagram", run: openEr },
      { group: "SQL", label: "Run the statement under the cursor", shortcut: `${MOD} Enter`, run: editor((known) => known.run(false)) },
      { group: "SQL", label: "Run all", shortcut: `${MOD} Shift Enter`, run: editor((known) => known.run(true)) },
      { group: "SQL", label: "Explain the statement under the cursor", run: editor((known) => known.explain()) },
      { group: "SQL", label: "History", run: editor((known) => known.showHistory()) },
    );
    const table = selectedTable();
    const pending = table === undefined ? undefined : pendings().get(table);
    const known = tableCommands();
    if (table !== undefined && known && pending && changeCount(pending) > 0) {
      list.push(
        { group: "Edit", label: `Save changes to ${table}`, shortcut: `${MOD} S`, run: known.save },
        { group: "Edit", label: `Discard changes to ${table}`, run: known.discard },
      );
    }
    if (table !== undefined) {
      for (const format of ["csv", "json", "sql"] as const) {
        list.push({ group: "Download", label: `${table} as ${format.toUpperCase()}`, run: () => exportTable(table, format) });
      }
    }
    list.push({ group: "Download", label: "Database file", run: downloadDatabase });
    if (!isReadOnly()) list.push({ group: "Import", label: "CSV or JSON file…", run: openImport });
    list.push({ group: "Theme", label: isDark() ? "Light" : "Dark", run: () => applyTheme(!isDark()) });
    return list;
  });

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
        <Button variant="ghost" size="sm" onClick={() => setIsPaletteOpen(true)} title="Tables, views and actions from the keyboard">
          Commands <Kbd>{MOD}</Kbd> <Kbd>K</Kbd>
        </Button>
        <Show when={!isReadOnly()}>
          <Button variant="ghost" size="sm" onClick={openImport}>
            Import…
          </Button>
        </Show>
        <Button variant="ghost" size="sm" onClick={downloadDatabase} title="A copy of the database file">
          Download DB
        </Button>
        <Button variant="ghost" size="sm" onClick={() => applyTheme(!isDark())}>
          {isDark() ? "Light" : "Dark"}
        </Button>
        <Show when={props.onSignOut}>
          {(signOut) => (
            <Button variant="ghost" size="sm" onClick={() => signOut()()}>
              Sign out
            </Button>
          )}
        </Show>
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
                  title={`${table.columns.length} columns`}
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
        <Show when={openNotice()}>
          <Alert variant="info" class="app__notice" onDismiss={() => setOpenNotice("")}>
            {openNotice()}
          </Alert>
        </Show>
        <Show when={notice()}>
          <Alert variant="danger" class="app__notice" onDismiss={() => setNotice("")}>
            {notice()}
          </Alert>
        </Show>
        <div class="app__panel" hidden={selection().kind !== "sql"}>
          <SqlEditor
            sql={sql()}
            onSqlChange={setSql}
            tables={readyInfo()?.tables ?? []}
            readOnly={isReadOnly()}
            onWrite={handleWrite}
            onCommands={setSqlCommands}
          />
        </div>
        <Show when={hasOpenedEr()}>
          <div class="app__panel" hidden={selection().kind !== "er"}>
            <ErView
              revision={schemaRevision() + externalRevision()}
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
                      externalRevision={externalRevision()}
                      stale={staleTables().has(name)}
                      onStaleClear={() => clearStale(name)}
                      onCopySql={copySql}
                      onOpenTable={(table, view) => void openTable(table, view)}
                      onExport={(format) => exportTable(name, format)}
                      onImport={isReadOnly() || value.type === "view" ? undefined : openImport}
                      onCommands={setTableCommands}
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
      <CommandPalette open={isPaletteOpen()} onClose={() => setIsPaletteOpen(false)} commands={commands()} />
      <Show when={importTable()}>
        {(initial) => (
          <ImportDialog
            open={true}
            onClose={() => setImportTable(undefined)}
            tables={readyInfo()?.tables ?? []}
            initialTable={initial().table}
            onImported={handleWrite}
          />
        )}
      </Show>
    </div>
  );
}
