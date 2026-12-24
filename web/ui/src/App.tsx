import { createMemo, createSignal, Match, onCleanup, onSettled, Show, Switch } from "solid-js";
import type { JSX } from "@solidjs/web";
import { api, type DatabaseInfo, type ExportFormat, type Structure, type View } from "./api";
import { CommandPalette, type Command } from "./CommandPalette";
import {
  Alert,
  Badge,
  Button,
  IconButton,
  Kbd,
  Menu,
  MenuItem,
  MenuSeparator,
  Spinner,
  Tab,
  TabList,
  TabPanel,
  Tabs,
} from "./components/ui";
import { fileNameOf, safeFileName, saveBlob } from "./download";
import { ErView, type ErCommands } from "./ErView";
import { MoreIcon, SidebarIcon } from "./icons";
import { ImportDialog } from "./ImportDialog";
import { changeCount, emptyPending, type Pending } from "./pending";
import { SideMenu, type SideSection } from "./SideMenu";
import { SqlEditor, type SqlEditorCommands } from "./SqlEditor";
import { StructureView } from "./StructureView";
import { TableView, type TableCommands } from "./TableView";

type Load<T> = { status: "loading" } | { status: "ready"; value: T } | { status: "failed"; message: string };
type Screen = "data" | "sql" | "diagram";

const MOD = navigator.platform.startsWith("Mac") ? "⌘" : "Ctrl";
/** How long to wait before asking again when /api/changes fails, for example while the server restarts. */
const RETRY_MS = 3000;
const MIN_SIDE_WIDTH = 160;
const MAX_SIDE_WIDTH = 480;
const DEFAULT_SIDE_WIDTH = 232;
/** How far an arrow key on the divider moves it, in pixels. */
const SIDE_WIDTH_STEP = 16;
/** Narrower windows start with the side menu closed, to leave room for the table. */
const SIDE_OPEN_QUERY = "(min-width: 720px)";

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

/** Whether a typed character belongs to the focused element rather than to a page shortcut. */
function takesTyping(target: EventTarget | null): boolean {
  if (!(target instanceof HTMLElement)) return false;
  return (
    target instanceof HTMLInputElement ||
    target instanceof HTMLTextAreaElement ||
    target instanceof HTMLSelectElement ||
    target.isContentEditable ||
    target.closest("[data-takes-typing]") !== null
  );
}

/** Keys typed in a dialog or a menu belong to it, not to the page behind. */
function isInOverlay(target: EventTarget | null): boolean {
  return target instanceof Element && target.closest('[role="dialog"], [role="menu"]') !== null;
}

function countLabel(count: number, noun: string): string {
  return `${count} ${noun}${count === 1 ? "" : "s"}`;
}

/** notice is shown once when the app opens, or not at all when empty. onSignOut is given when the server asks for a password. */
export function App(props: { notice: string; onSignOut: (() => void) | undefined }) {
  const [openNotice, setOpenNotice] = createSignal(props.notice);
  const [info, setInfo] = createSignal<Load<DatabaseInfo>>({ status: "loading" });
  const [screen, setScreen] = createSignal<Screen>("sql");
  const [selectedTable, setSelectedTable] = createSignal<string>();
  const [tab, setTab] = createSignal("rows");
  const [structure, setStructure] = createSignal<Load<Structure>>({ status: "loading" });
  const [isDark, setIsDark] = createSignal(prefersDark());
  const [hasOpenedEr, setHasOpenedEr] = createSignal(false);
  const [erCommands, setErCommands] = createSignal<ErCommands>();
  const [diagramSelection, setDiagramSelection] = createSignal<string>();
  const [isSideOpen, setIsSideOpen] = createSignal(window.matchMedia(SIDE_OPEN_QUERY).matches);
  const [sideWidth, setSideWidth] = createSignal(DEFAULT_SIDE_WIDTH);
  const [isMenuOpen, setIsMenuOpen] = createSignal(false);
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
  let sideFilter: HTMLInputElement | undefined;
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

  function showScreen(next: Screen) {
    if (next === "diagram") setHasOpenedEr(true);
    setScreen(next);
  }

  function openSql() {
    showScreen("sql");
    queueMicrotask(() => sqlCommands()?.focus());
  }

  function chooseScreen(value: string) {
    if (value === "sql") openSql();
    else if (value === "data" || value === "diagram") showScreen(value);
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
    showScreen("data");
    if (selectedTable() === name) return;
    setSelectedTable(name);
    setStructure({ status: "loading" });
    await loadStructure(name);
  }

  /** On the diagram, a name in the side menu moves to that table; elsewhere it opens the table. */
  function pickFromSide(name: string) {
    if (screen() === "diagram") erCommands()?.goTo(name);
    else void openTable(name);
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

  function focusSideFilter() {
    setIsSideOpen(true);
    queueMicrotask(() => sideFilter?.focus());
  }

  function handleKeyDown(event: KeyboardEvent) {
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "k") {
      event.preventDefault();
      setIsPaletteOpen((open) => !open);
      return;
    }
    if (takesTyping(event.target) || isInOverlay(event.target)) return;
    if (event.key === "/" && !event.metaKey && !event.ctrlKey && !event.altKey) {
      event.preventDefault();
      focusSideFilter();
    } else if (screen() === "diagram") {
      erCommands()?.handleKey(event);
    }
  }

  function resizeSide(event: PointerEvent) {
    if (event.button !== 0) return;
    const handle = event.currentTarget;
    if (!(handle instanceof HTMLElement)) return;
    handle.setPointerCapture(event.pointerId);
    const startX = event.clientX;
    const startWidth = sideWidth();
    const move = (moved: PointerEvent) => setSideWidth(clampSideWidth(startWidth + moved.clientX - startX));
    const stop = () => {
      handle.removeEventListener("pointermove", move);
      handle.removeEventListener("pointerup", stop);
      handle.removeEventListener("pointercancel", stop);
    };
    handle.addEventListener("pointermove", move);
    handle.addEventListener("pointerup", stop);
    handle.addEventListener("pointercancel", stop);
  }

  function clampSideWidth(width: number): number {
    return Math.min(MAX_SIDE_WIDTH, Math.max(MIN_SIDE_WIDTH, width));
  }

  function handleDividerKey(event: KeyboardEvent) {
    const by = event.key === "ArrowLeft" ? -SIDE_WIDTH_STEP : event.key === "ArrowRight" ? SIDE_WIDTH_STEP : 0;
    if (by === 0) return;
    event.preventDefault();
    setSideWidth((width) => clampSideWidth(width + by));
  }

  onSettled(() => {
    applyTheme(prefersDark());
    void loadInfo();
    window.addEventListener("keydown", handleKeyDown, true);
  });
  onCleanup(() => window.removeEventListener("keydown", handleKeyDown, true));

  const readyInfo = () => {
    const current = info();
    return current.status === "ready" ? current.value : undefined;
  };
  const isReadOnly = () => readyInfo()?.readOnly ?? false;
  const hasUnsaved = (name: string) => changeCount(pendings().get(name) ?? emptyPending) > 0;

  const sections = createMemo((): SideSection[] => {
    const tables = readyInfo()?.tables ?? [];
    const section = (id: string, label: string, type: "table" | "view") => ({
      id,
      label,
      items: tables
        .filter((table) => table.type === type)
        .map((table) => ({ name: table.name, detail: countLabel(table.columns.length, "column"), unsaved: hasUnsaved(table.name) })),
    });
    return [section("tables", "Tables", "table"), section("views", "Views", "view")];
  });

  const commands = createMemo((): Command[] => {
    const list: Command[] = [];
    const editor = (run: (commands: SqlEditorCommands) => void) => () => {
      showScreen("sql");
      const known = sqlCommands();
      if (known) run(known);
    };
    for (const table of readyInfo()?.tables ?? []) {
      list.push({ group: table.type === "view" ? "View" : "Table", label: table.name, run: () => void openTable(table.name) });
    }
    list.push(
      { group: "Go to", label: "Data", run: () => showScreen("data") },
      { group: "Go to", label: "SQL editor", run: openSql },
      { group: "Go to", label: "ER diagram", run: () => showScreen("diagram") },
      { group: "Go to", label: "Filter the list of tables", shortcut: "/", run: focusSideFilter },
      { group: "SQL", label: "Run the statement under the cursor", shortcut: `${MOD} Enter`, run: editor((known) => known.run(false)) },
      { group: "SQL", label: "Run all", shortcut: `${MOD} Shift Enter`, run: editor((known) => known.run(true)) },
      { group: "SQL", label: "Explain the statement under the cursor", run: editor((known) => known.explain()) },
      { group: "SQL", label: "History", run: editor((known) => known.showHistory()) },
    );
    const table = selectedTable();
    const known = tableCommands();
    if (table !== undefined && known && hasUnsaved(table)) {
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

  /** Runs a menu item after the menu closes, so that a dialog it opens takes the focus. */
  const fromMenu = (run: () => void) => () => {
    setIsMenuOpen(false);
    queueMicrotask(run);
  };

  return (
    <div class={["app", { "app--side-closed": !isSideOpen() }]} style={{ "--side-width": `${sideWidth()}px` }}>
      <header class="app__bar">
        <IconButton
          size="sm"
          variant="ghost"
          icon={<SidebarIcon />}
          aria-label={isSideOpen() ? "Hide the list of tables" : "Show the list of tables"}
          aria-expanded={isSideOpen() ? "true" : "false"}
          aria-controls="side-menu"
          onClick={() => setIsSideOpen((open) => !open)}
        />
        <Show when={readyInfo()}>
          {(ready) => (
            <span class="app__file" title={ready().file}>
              {ready().file}
            </span>
          )}
        </Show>
        <Show when={isReadOnly()}>
          <Badge variant="warning">read-only</Badge>
        </Show>
        <Tabs value={screen()} onChange={chooseScreen} class="app__screens">
          <TabList aria-label="Screen">
            <Tab value="data">Data</Tab>
            <Tab value="sql">SQL</Tab>
            <Tab value="diagram">Diagram</Tab>
          </TabList>
        </Tabs>
        <span class="app__spacer" />
        <Button variant="ghost" size="sm" onClick={() => setIsPaletteOpen(true)} aria-label="Commands" title="Tables, views and actions from the keyboard">
          <Kbd>{MOD}</Kbd>
          <Kbd>K</Kbd>
        </Button>
        <Menu
          open={isMenuOpen()}
          onOpenChange={setIsMenuOpen}
          placement="bottom-end"
          trigger={<MoreIcon />}
          triggerLabel="More actions"
          triggerVariant="ghost"
          triggerSize="sm"
        >
          <Show when={!isReadOnly()}>
            <MenuItem onSelect={fromMenu(openImport)}>Import CSV or JSON…</MenuItem>
          </Show>
          <MenuItem onSelect={fromMenu(downloadDatabase)}>Download the database file</MenuItem>
          <MenuItem onSelect={fromMenu(() => applyTheme(!isDark()))}>{isDark() ? "Light theme" : "Dark theme"}</MenuItem>
          <Show when={props.onSignOut}>
            {(signOut) => (
              <>
                <MenuSeparator />
                <MenuItem onSelect={fromMenu(() => signOut()())}>Sign out</MenuItem>
              </>
            )}
          </Show>
        </Menu>
      </header>
      <nav class="app__side" id="side-menu" aria-label="Database contents" hidden={!isSideOpen()}>
        <LoadView load={info()}>
          {() => (
            <SideMenu
              sections={sections()}
              current={screen() === "diagram" ? diagramSelection() : selectedTable()}
              onPick={pickFromSide}
              onFilterRef={(input) => (sideFilter = input)}
            />
          )}
        </LoadView>
      </nav>
      <Show when={isSideOpen()}>
        <div
          class="app__divider"
          role="separator"
          aria-orientation="vertical"
          aria-label="Width of the list of tables"
          aria-valuenow={sideWidth()}
          aria-valuemin={MIN_SIDE_WIDTH}
          aria-valuemax={MAX_SIDE_WIDTH}
          tabindex="0"
          onPointerDown={resizeSide}
          onKeyDown={handleDividerKey}
        />
      </Show>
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
        <div class="app__panel" hidden={screen() !== "sql"}>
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
          <div class="app__panel" hidden={screen() !== "diagram"}>
            <ErView
              revision={schemaRevision() + externalRevision()}
              isDark={isDark()}
              fileName={readyInfo()?.file ?? ""}
              selected={diagramSelection()}
              onSelect={setDiagramSelection}
              onOpenTable={(name) => void openTable(name)}
              onCommands={setErCommands}
            />
          </div>
        </Show>
        <div class="app__panel" hidden={screen() !== "data"}>
          <Show
            when={selectedTable()}
            keyed
            fallback={
              <div class="app__empty">
                <p>Pick a table or a view in the list to see its rows.</p>
                <p class="muted">
                  Press <Kbd>/</Kbd> to filter the list by name.
                </p>
              </div>
            }
          >
            {(name) => (
              <Tabs value={tab()} onChange={setTab} class="app__panel">
                <div class="app__table-head">
                  <h2 class="app__table-name">{name}</h2>
                  <TabList>
                    <Tab value="rows">Rows</Tab>
                    <Tab value="structure">Structure</Tab>
                  </TabList>
                </div>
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
        </div>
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
