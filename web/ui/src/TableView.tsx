import { createEffect, createMemo, createSignal, For, Match, onCleanup, onSettled, Show, Switch } from "solid-js";
import {
  api,
  type Cell,
  type ColumnInfo,
  type EditResponse,
  type ExportFormat,
  type Key,
  type Opened,
  type Structure,
  type View,
} from "./api";
import { BlockGrid } from "./BlockGrid";
import { createBlockSource, type BlockSource } from "./blocks";
import { CellValue } from "./CellValue";
import { Alert, Badge, Button, Dialog, DialogBody, DialogFooter, DialogHeader, Spinner } from "./components/ui";
import type { CellPosition, GridProps } from "./grid";
import { Inspector } from "./Inspector";
import {
  addRows,
  changeCount,
  emptyPending,
  rowId,
  setNew,
  setSaved,
  shownCell,
  toEdits,
  toggleDelete,
  type GridRow,
  type Pending,
  type Shown,
} from "./pending";
import { RowsTable } from "./RowsTable";
import { editText, isBlob, parseInput, quoteIdentifier } from "./values";

export interface TableViewProps {
  table: string;
  structure: Structure;
  view: View;
  onViewChange: (view: View) => void;
  pending: Pending;
  onPendingChange: (pending: Pending) => void;
  serverReadOnly: boolean;
  /** Changes when this page may have changed the database. */
  revision: number;
  /** Changes when another program changed the database. */
  externalRevision: number;
  /** Whether another program changed the database after the pending edits began. */
  stale: boolean;
  onStaleClear: () => void;
  onCopySql: (sql: string) => void;
  onOpenTable: (table: string, view: View) => void;
  onExport: (format: ExportFormat) => void;
  /** Offered only when the server can write. */
  onImport: (() => void) | undefined;
  onCommands: (commands: TableCommands | undefined) => void;
}

/** What the command palette can ask the table to do. */
export interface TableCommands {
  save: () => void;
  discard: () => void;
}

type Load =
  | { status: "loading" }
  | { status: "ready"; opened: Opened; source: BlockSource | undefined }
  | { status: "failed"; message: string };
type Editing = CellPosition & { initial: string; placeholder: string; selectAll: boolean };
type EditResult = { kind: "text"; text: string } | { kind: "null" } | { kind: "unchanged" };
type Move = "none" | "down" | "next" | "previous";
type SaveFailure = { index: number | null; sql: string; message: string; total: number };

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

/** The SQL that selects what the grid shows. */
export function selectSql(table: string, view: View): string {
  let sql = `SELECT * FROM ${quoteIdentifier(table)}`;
  if (view.filter.trim() !== "") sql += ` WHERE ${view.filter.trim()}`;
  if (view.sort !== "") sql += ` ORDER BY ${quoteIdentifier(view.sort)}${view.descending ? " DESC" : ""}`;
  return `${sql};`;
}

function savedKey(row: GridRow): Key | undefined {
  return row.kind === "saved" ? row.key : undefined;
}

function editScript(statements: string[]): string {
  return ["BEGIN;", ...statements.map((statement) => `${statement};`), "COMMIT;"].join("\n");
}

function CellEditor(props: {
  initial: string;
  placeholder: string;
  selectAll: boolean;
  onDone: (result: EditResult, move: Move) => void;
}) {
  const [touched, setTouched] = createSignal(props.initial !== "" && !props.selectAll);
  let isDone = false;

  function finish(input: HTMLInputElement, result: EditResult | undefined, move: Move) {
    if (isDone) return;
    isDone = true;
    props.onDone(result ?? (touched() ? { kind: "text", text: input.value } : { kind: "unchanged" }), move);
  }

  function handleKeyDown(event: KeyboardEvent & { currentTarget: HTMLInputElement }) {
    event.stopPropagation();
    if (event.key === "Enter") finish(event.currentTarget, undefined, "down");
    else if (event.key === "Escape") finish(event.currentTarget, { kind: "unchanged" }, "none");
    else if (event.key === "Tab") finish(event.currentTarget, undefined, event.shiftKey ? "previous" : "next");
    else return;
    event.preventDefault();
  }

  return (
    <div class="cell-editor">
      <input
        class="cell-editor__input"
        ref={(input) => {
          // value is set once here: bound as a prop, it is set again whenever the placeholder changes, which drops what was typed
          input.value = props.initial;
          queueMicrotask(() => {
            input.focus();
            if (props.selectAll) input.select();
            else input.setSelectionRange(input.value.length, input.value.length);
          });
        }}
        placeholder={touched() ? "empty string" : props.placeholder}
        spellcheck={false}
        onInput={() => setTouched(true)}
        onKeyDown={handleKeyDown}
        onBlur={(event) => finish(event.currentTarget, undefined, "none")}
        aria-label="Cell value"
      />
      <button
        type="button"
        class="cell-editor__null"
        title="Set NULL"
        onMouseDown={(event) => event.preventDefault()}
        onClick={(event) => {
          const input = event.currentTarget.previousElementSibling;
          if (input instanceof HTMLInputElement) finish(input, { kind: "null" }, "none");
        }}
      >
        NULL
      </button>
    </div>
  );
}

/** The rows of one table, with filter, sort, editing that is saved in one transaction, and the SQL behind each. */
export function TableView(props: TableViewProps) {
  const [load, setLoad] = createSignal<Load>({ status: "loading" });
  const [isLoading, setIsLoading] = createSignal(false);
  const [filterDraft, setFilterDraft] = createSignal(props.view.filter);
  const [active, setActive] = createSignal<CellPosition>();
  const [selected, setSelected] = createSignal<ReadonlyMap<string, GridRow>>(new Map());
  const [editing, setEditing] = createSignal<Editing>();
  const [isSaving, setIsSaving] = createSignal(false);
  const [saveFailure, setSaveFailure] = createSignal<SaveFailure>();
  const [preview, setPreview] = createSignal<string[]>();
  const [previewFailure, setPreviewFailure] = createSignal("");
  let grid: HTMLDivElement | undefined;
  let blocks: BlockSource | undefined;
  let loadCount = 0;
  onCleanup(() => blocks?.dispose());

  async function reload() {
    const current = ++loadCount;
    const view = props.view;
    setIsLoading(true);
    try {
      const opened = await api.open(props.table, view);
      if (current !== loadCount) return;
      blocks?.dispose();
      blocks = opened.mode === "blocks" ? createBlockSource(props.table, view, opened.keys, opened.blockSize) : undefined;
      setLoad({ status: "ready", opened, source: blocks });
    } catch (error) {
      if (current === loadCount) setLoad({ status: "failed", message: messageOf(error) });
    } finally {
      if (current === loadCount) setIsLoading(false);
    }
  }

  let loadedView = "";
  createEffect(
    () => JSON.stringify([props.revision, props.view]),
    () => {
      const view = JSON.stringify(props.view);
      if (view !== loadedView) {
        // Positions refer to the old order
        setActive(undefined);
        setSelected(new Map());
        setFilterDraft(props.view.filter);
        loadedView = view;
      }
      void reload();
    },
  );

  // Another program changed the database: read the rows again, unless that would happen under unsaved edits.
  // Then the page says so (props.stale) and the user reloads when ready; the edits are kept either way.
  let seenExternal = props.externalRevision;
  createEffect(
    () => props.externalRevision,
    (revision) => {
      if (revision === seenExternal) return;
      seenExternal = revision;
      if (changeCount(props.pending) === 0) void reload();
    },
  );

  function reloadRows() {
    props.onStaleClear();
    void reload();
  }

  onSettled(() => {
    props.onCommands({ save: () => void save(), discard });
  });
  onCleanup(() => props.onCommands(undefined));

  const ready = () => {
    const current = load();
    return current.status === "ready" ? current : undefined;
  };
  const opened = () => ready()?.opened;
  const loadFailure = () => {
    const current = load();
    return current.status === "failed" ? current.message : undefined;
  };
  const isTruncated = () => {
    const known = opened();
    return known?.mode === "all" && known.truncated;
  };
  const columns = () => opened()?.columns ?? [];
  const columnInfos = createMemo(() => columns().map((name) => props.structure.columns.find((column) => column.name === name)));
  const keyColumnCount = () => props.structure.columns.filter((column) => column.primaryKey > 0).length;
  const isRowidAlias = (info: ColumnInfo) =>
    !props.structure.withoutRowid && info.primaryKey === 1 && keyColumnCount() === 1 && info.type.toUpperCase() === "INTEGER";

  const source = () => ready()?.source;

  const savedRows = createMemo((): GridRow[] => {
    const known = opened();
    if (known?.mode !== "all") return [];
    return known.rows.map((cells, i) => {
      const key = known.rowKeys?.[i];
      return { kind: "saved", id: key ? rowId(key) : `#${i}`, key, cells };
    });
  });
  const savedCount = () => {
    const known = opened();
    if (!known) return 0;
    return known.mode === "all" ? known.rows.length : known.rowCount;
  };
  const rowCount = () => savedCount() + props.pending.inserts.length;

  function rowAt(index: number): GridRow | undefined {
    const saved = savedCount();
    if (index >= saved) {
      const row = props.pending.inserts[index - saved];
      return row ? { kind: "new", id: `new${row.id}`, row } : undefined;
    }
    const blocks = source();
    if (!blocks) return savedRows()[index];
    const row = blocks.rowAt(index);
    return row ? { kind: "saved", id: rowId(row.key), key: row.key, cells: row.cells } : undefined;
  }

  const readOnlyReason = () => {
    if (props.serverReadOnly) return "The server is read-only.";
    if (props.structure.readOnlyReason) return props.structure.readOnlyReason;
    const known = opened();
    if (known?.mode === "all" && known.rowKeys === null) return "Rows cannot be identified.";
    return undefined;
  };
  const canEdit = () => readOnlyReason() === undefined;
  const isDeleted = (row: GridRow) => row.kind === "saved" && props.pending.deletes.has(row.id);

  function shown(row: GridRow, column: number): Shown {
    const name = columns()[column] ?? "";
    const info = columnInfos()[column];
    if (row.kind === "new" && !row.row.values.has(name) && info && (info.hidden !== 0 || isRowidAlias(info))) {
      return { source: "default" };
    }
    return shownCell(props.pending, row, name, column);
  }

  function shownValue(row: GridRow, column: number): Cell {
    const value = shown(row, column);
    return value.source === "default" ? null : value.cell;
  }

  function isEditable(position: CellPosition): boolean {
    const row = rowAt(position.index);
    const info = columnInfos()[position.column];
    if (!canEdit() || !row || !info || info.hidden !== 0 || isDeleted(row)) return false;
    return !isBlob(shownValue(row, position.column));
  }

  function startEditing(position: CellPosition, typed?: string) {
    const row = rowAt(position.index);
    if (!row || !isEditable(position)) return;
    const value = shown(row, position.column);
    setActive(position);
    if (typed !== undefined) {
      setEditing({ ...position, initial: typed, placeholder: "", selectAll: false });
      return;
    }
    const placeholder = value.source === "default" ? "default" : value.cell === null ? "NULL" : "";
    setEditing({ ...position, initial: value.source === "default" ? "" : editText(value.cell), placeholder, selectAll: true });
  }

  function setCell(position: CellPosition, value: Cell) {
    const row = rowAt(position.index);
    const name = columns()[position.column];
    if (!row || name === undefined) return;
    if (row.kind === "saved" && row.key) {
      props.onPendingChange(setSaved(props.pending, row.key, name, value, row.cells[position.column] ?? null));
    } else if (row.kind === "new") {
      props.onPendingChange(setNew(props.pending, row.row.id, name, value));
    }
  }

  function step(position: CellPosition, direction: 1 | -1): CellPosition | undefined {
    const width = columns().length;
    let flat = position.index * width + position.column;
    for (let tries = 0; tries < width * 2; tries++) {
      flat += direction;
      if (flat < 0 || flat >= rowCount() * width) return undefined;
      const next = { index: Math.floor(flat / width), column: flat % width };
      if (isEditable(next)) return next;
    }
    return undefined;
  }

  function finishEditing(result: EditResult, move: Move) {
    const position = editing();
    if (!position) return;
    setEditing(undefined);
    const info = columnInfos()[position.column];
    if (result.kind === "null") setCell(position, null);
    else if (result.kind === "text") setCell(position, parseInput(result.text, info?.type ?? ""));
    if (move === "down" && position.index + 1 < rowCount()) setActive({ index: position.index + 1, column: position.column });
    const next = move === "next" ? step(position, 1) : move === "previous" ? step(position, -1) : undefined;
    if (next) startEditing(next);
    else grid?.focus({ preventScroll: true });
  }

  function moveActive(rows: number, columnsBy: number) {
    const current = active();
    if (!current) return setActive({ index: 0, column: 0 });
    setActive({
      index: Math.min(Math.max(0, current.index + rows), Math.max(0, rowCount() - 1)),
      column: Math.min(Math.max(0, current.column + columnsBy), Math.max(0, columns().length - 1)),
    });
  }

  function handleKeyDown(event: KeyboardEvent) {
    if ((event.metaKey || event.ctrlKey) && event.key === "s") {
      event.preventDefault();
      void save();
      return;
    }
    if (editing()) return;
    const current = active();
    const moves: Record<string, [number, number]> = {
      ArrowUp: [-1, 0],
      ArrowDown: [1, 0],
      ArrowLeft: [0, -1],
      ArrowRight: [0, 1],
      PageUp: [-20, 0],
      PageDown: [20, 0],
    };
    const by = moves[event.key];
    if (by) moveActive(by[0], by[1]);
    else if (event.key === "Tab") moveActive(0, event.shiftKey ? -1 : 1);
    else if (current && (event.key === "Enter" || event.key === "F2")) startEditing(current);
    else if (current && event.key.length === 1 && !event.metaKey && !event.ctrlKey && !event.altKey) startEditing(current, event.key);
    else return;
    event.preventDefault();
  }

  function handleRowNumberClick(index: number, event: MouseEvent) {
    const row = rowAt(index);
    if (!row) return;
    const next = new Map(event.metaKey || event.ctrlKey ? selected() : []);
    if (next.has(row.id) && (event.metaKey || event.ctrlKey)) next.delete(row.id);
    else next.set(row.id, row);
    setSelected(next);
    setActive({ index, column: active()?.column ?? 0 });
  }

  /** Rows the row actions apply to: the selected rows, or the row of the active cell. */
  function targetRows(): GridRow[] {
    if (selected().size > 0) return [...selected().values()];
    const current = active();
    const row = current ? rowAt(current.index) : undefined;
    return row ? [row] : [];
  }

  function firstEditableColumn(): number {
    return Math.max(0, columnInfos().findIndex((info) => info !== undefined && info.hidden === 0 && !isRowidAlias(info)));
  }

  function addRow() {
    props.onPendingChange(addRows(props.pending, [{ from: undefined, values: new Map() }]));
    setSelected(new Map());
    setActive({ index: rowCount(), column: firstEditableColumn() });
  }

  function duplicateRows() {
    const rows = targetRows().filter((row) => !isDeleted(row));
    if (rows.length === 0) return;
    const firstNew = rowCount();
    props.onPendingChange(
      addRows(
        props.pending,
        rows.map((row) =>
          row.kind === "saved" && row.key
            ? { from: { key: row.key, cells: row.cells }, values: new Map() }
            : row.kind === "new"
              ? { from: row.row.from, values: new Map(row.row.values) }
              : { from: undefined, values: new Map() },
        ),
      ),
    );
    setSelected(new Map());
    setActive({ index: firstNew, column: firstEditableColumn() });
  }

  function deleteRows() {
    const rows = targetRows();
    if (rows.length === 0) return;
    props.onPendingChange(toggleDelete(props.pending, rows));
    setSelected(new Map());
  }

  function setNull() {
    const current = active();
    if (current && isEditable(current)) setCell(current, null);
  }

  function discard() {
    const wasStale = props.stale;
    props.onPendingChange(emptyPending);
    setSaveFailure(undefined);
    if (wasStale) reloadRows();
  }

  /** Whether a saved change can move rows: it adds or removes rows, or changes a key or the sort column. */
  function movesRows(pending: Pending): boolean {
    if (pending.deletes.size > 0 || pending.inserts.length > 0 || props.view.filter.trim() !== "") return true;
    const moving = new Set(props.structure.columns.filter((column) => column.primaryKey > 0).map((column) => column.name));
    if (props.view.sort !== "") moving.add(props.view.sort);
    return [...pending.updates.values()].some((update) => [...update.values.keys()].some((name) => moving.has(name)));
  }

  async function save() {
    const pending = props.pending;
    const edits = toEdits(pending);
    if (edits.length === 0 || isSaving() || !canEdit()) return;
    setIsSaving(true);
    setSaveFailure(undefined);
    try {
      const result: EditResponse = await api.edit(props.table, edits, false);
      if (result.error) {
        setSaveFailure({ ...result.error, total: result.statements.length });
        return;
      }
      setPreview(undefined);
      props.onPendingChange(emptyPending);
      const blocks = source();
      if (props.stale) {
        props.onStaleClear();
        void reload();
      } else if (blocks && !movesRows(pending)) blocks.clear();
      else void reload();
    } catch (error) {
      setSaveFailure({ index: null, sql: "", message: messageOf(error), total: edits.length });
    } finally {
      setIsSaving(false);
    }
  }

  async function review() {
    setPreviewFailure("");
    try {
      setPreview((await api.edit(props.table, toEdits(props.pending), true)).statements);
    } catch (error) {
      setPreviewFailure(messageOf(error));
    }
  }

  function applyFilter(event: SubmitEvent) {
    event.preventDefault();
    props.onViewChange({ ...props.view, filter: filterDraft().trim() });
  }

  function sortBy(column: number) {
    const name = columns()[column];
    if (name === undefined) return;
    const view = props.view;
    if (view.sort !== name) props.onViewChange({ ...view, sort: name, descending: false });
    else if (!view.descending) props.onViewChange({ ...view, descending: true });
    else props.onViewChange({ ...view, sort: "", descending: false });
  }

  /**
   * One cell. Its memos compare what the cell shows, so a change elsewhere in the
   * pending edits does not redraw it.
   */
  function GridCell(cellProps: { index: number; column: number }) {
    const editor = createMemo(() => {
      const current = editing();
      return current && current.index === cellProps.index && current.column === cellProps.column ? current : undefined;
    });
    const value = createMemo(
      () => {
        const row = rowAt(cellProps.index);
        return row ? shown(row, cellProps.column) : undefined;
      },
      { equals: (a, b) => a?.source === b?.source && (a?.source === "default" || (b?.source !== "default" && a?.cell === b?.cell)) },
    );
    return (
      <Show
        when={editor()}
        fallback={
          <Show when={value()} keyed>
            {(current) => {
              if (current.source === "default") {
                return <span class="cell cell--default">{columnInfos()[cellProps.column]?.hidden ? "generated" : "default"}</span>;
              }
              return (
                <span class={current.source === "edited" ? "cell-edited" : undefined}>
                  <CellValue cell={current.cell} />
                </span>
              );
            }}
          </Show>
        }
      >
        {(current) => (
          <CellEditor
            initial={current().initial}
            placeholder={current().placeholder}
            selectAll={current().selectAll}
            onDone={finishEditing}
          />
        )}
      </Show>
    );
  }

  /** The parts of the grid props that never change, so the grids keep their cells. */
  const gridHandlers: Omit<GridProps, "columnCount" | "rowCount" | "active"> = {
    rowLabel: (index) => (index < savedCount() ? String(index + 1) : "new"),
    header: (column) => {
      const name = columns()[column] ?? "";
      const mark = props.view.sort === name ? (props.view.descending ? " ↓" : " ↑") : "";
      return `${name}${mark}`;
    },
    cell: (index, column) => <GridCell index={index} column={column} />,
    cellClass: (index, column) => {
      const current = active();
      return current?.index === index && current.column === column ? "grid-cell grid-cell--active" : "grid-cell";
    },
    rowClass: (index) => {
      const row = rowAt(index);
      if (!row) return "";
      if (row.kind === "new") return "grid-row--new";
      if (isDeleted(row)) return "grid-row--deleted";
      return selected().has(row.id) ? "grid-row--selected" : "";
    },
    onCellClick: (position) => {
      if (!editing()) setActive(position);
    },
    onCellDoubleClick: (position) => startEditing(position),
    onRowNumberClick: handleRowNumberClick,
    onHeaderClick: sortBy,
  };

  const activeRow = () => {
    const current = active();
    return current ? rowAt(current.index) : undefined;
  };
  const changes = () => changeCount(props.pending);

  return (
    <div class="table-view">
      <form class="table-view__bar" onSubmit={applyFilter}>
        <span class="table-view__where">WHERE</span>
        <input
          class="table-view__filter"
          value={filterDraft()}
          onInput={(event) => setFilterDraft(event.currentTarget.value)}
          placeholder="an SQL expression, e.g. price > 100 AND name LIKE 'a%'"
          spellcheck={false}
          aria-label="Filter"
        />
        <Button type="submit" size="sm">
          Filter
        </Button>
        <Show when={props.view.filter !== ""}>
          <Button size="sm" variant="ghost" onClick={() => props.onViewChange({ ...props.view, filter: "" })}>
            Clear
          </Button>
        </Show>
        <Show when={isLoading()}>
          <Spinner size="sm" />
        </Show>
        <span class="app__spacer" />
        <span class="muted">Download</span>
        <For each={["csv", "json", "sql"] as const}>
          {(format) => (
            <Button size="sm" variant="ghost" onClick={() => props.onExport(format)} title={`Download every row of ${props.table} as ${format.toUpperCase()}`}>
              {format.toUpperCase()}
            </Button>
          )}
        </For>
        <Show when={props.onImport !== undefined}>
          <Button size="sm" variant="ghost" onClick={() => props.onImport?.()}>
            Import…
          </Button>
        </Show>
      </form>
      <Show when={props.stale}>
        <Alert variant="warning">
          <div class="table-view__stale">
            <span>
              Another program changed the database after these edits began. The rows shown may be out of date, and Save may
              overwrite its changes. The edits are kept when the rows are read again.
            </span>
            <Button size="sm" onClick={reloadRows}>
              Reload rows
            </Button>
          </div>
        </Alert>
      </Show>
      <div class="table-view__sql">
        <code>{selectSql(props.table, props.view)}</code>
        <Button size="sm" variant="ghost" onClick={() => props.onCopySql(selectSql(props.table, props.view))}>
          Copy to SQL editor
        </Button>
      </div>
      <Show
        when={canEdit()}
        fallback={<p class="muted table-view__note">Read-only: {readOnlyReason()}</p>}
      >
        <div class="table-view__bar">
          <Button size="sm" variant="ghost" onClick={addRow}>
            Add row
          </Button>
          <Button size="sm" variant="ghost" onClick={duplicateRows} disabled={!activeRow() && selected().size === 0}>
            Duplicate
          </Button>
          <Button size="sm" variant="ghost" onClick={deleteRows} disabled={!activeRow() && selected().size === 0}>
            Delete
          </Button>
          <Button size="sm" variant="ghost" onClick={setNull} disabled={!active() || !isEditable(active() ?? { index: -1, column: -1 })}>
            Set NULL
          </Button>
          <span class="muted table-view__hint">Double-click or Enter edits, Tab moves on, Esc cancels.</span>
          <span class="app__spacer" />
          <Show when={changes() > 0}>
            <Badge variant="warning">{changes()} unsaved</Badge>
            <Button size="sm" variant="ghost" onClick={() => void review()}>
              Review SQL
            </Button>
            <Button size="sm" variant="ghost" onClick={discard}>
              Discard
            </Button>
            <Button size="sm" variant="primary" loading={isSaving()} onClick={() => void save()}>
              Save
            </Button>
          </Show>
        </div>
      </Show>
      <Show when={previewFailure()}>
        <Alert variant="danger">{previewFailure()}</Alert>
      </Show>
      <Show when={saveFailure()}>
        {(failure) => (
          <Alert variant="danger">
            <div>
              Nothing was saved.{" "}
              {failure().index === null
                ? failure().sql === ""
                  ? ""
                  : `${failure().sql} failed.`
                : `Statement ${(failure().index ?? 0) + 1} of ${failure().total} failed:`}
            </div>
            <Show when={failure().index !== null}>
              <code class="table-view__failed">{failure().sql}</code>
            </Show>
            <div>{failure().message}</div>
          </Alert>
        )}
      </Show>
      <Switch>
        <Match when={load().status === "loading"}>
          <div class="centered">
            <Spinner />
          </div>
        </Match>
        <Match when={loadFailure()}>{(message) => <Alert variant="danger">{message()}</Alert>}</Match>
        <Match when={opened()}>
          {() => (
            <>
              <Show when={isTruncated()}>
                <p class="muted">Only the first {savedCount()} rows are shown.</p>
              </Show>
              <Show when={source()?.failure()}>
                <p class="block-grid__failure">{source()?.failure()}</p>
              </Show>
              <div class="table-view__body">
                <div class="table-view__grid" ref={grid} tabindex="0" data-takes-typing onKeyDown={handleKeyDown}>
                  <Show
                    when={source()}
                    fallback={
                      <RowsTable {...gridHandlers} columnCount={columns().length} rowCount={rowCount()} active={active()} />
                    }
                  >
                    {(current) => (
                      <BlockGrid
                        {...gridHandlers}
                        columnCount={columns().length}
                        rowCount={rowCount()}
                        active={active()}
                        isLoaded={(index) => rowAt(index) !== undefined}
                        onSettle={(first, end) => current().load(first, Math.min(end, savedCount()))}
                        source={current()}
                      />
                    )}
                  </Show>
                </div>
                <Show when={active() && activeRow()}>
                  {(row) => (
                    <Inspector
                      table={props.table}
                      column={columnInfos()[active()?.column ?? 0]}
                      columnName={columns()[active()?.column ?? 0] ?? ""}
                      cell={shownValue(row(), active()?.column ?? 0)}
                      rowKey={savedKey(row())}
                      valueOf={(name) =>
                        shownValue(row(), columns().findIndex((column) => column.toLowerCase() === name.toLowerCase()))
                      }
                      foreignKeys={props.structure.foreignKeys}
                      referencedBy={props.structure.referencedBy}
                      onOpenTable={props.onOpenTable}
                    />
                  )}
                </Show>
              </div>
            </>
          )}
        </Match>
      </Switch>
      <Dialog open={preview() !== undefined} onClose={() => setPreview(undefined)} size="lg">
        <DialogHeader>SQL that Save runs</DialogHeader>
        <DialogBody>
          <p class="muted">All statements run in one transaction. If one fails, none of them is kept.</p>
          <pre class="sql-text">{editScript(preview() ?? [])}</pre>
        </DialogBody>
        <DialogFooter>
          <Button variant="ghost" onClick={() => props.onCopySql(editScript(preview() ?? []))}>
            Copy to SQL editor
          </Button>
          <Button variant="ghost" onClick={() => setPreview(undefined)}>
            Close
          </Button>
          <Button variant="primary" loading={isSaving()} onClick={() => void save()}>
            Save
          </Button>
        </DialogFooter>
      </Dialog>
    </div>
  );
}
