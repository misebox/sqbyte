import { createEffect, createMemo, createSignal, For, Match, onCleanup, onSettled, Show, Switch } from "solid-js";
import { api, type Erd } from "./api";
import { Alert, Button, IconButton, Spinner } from "./components/ui";
import { centerOn, entityAt, fitView, prepareDiagram, relatedTo, zoomAt, type Diagram, type Size, type Viewport } from "./diagram";
import { saveBlob } from "./download";
import { FitIcon, MinusIcon, PlusIcon } from "./icons";
import { Minimap } from "./Minimap";
import { drawErd, loadRusterd, type Detail } from "./rusterd";

const details: { value: Detail; label: string }[] = [
  { value: "tables", label: "Tables" },
  { value: "pk", label: "Primary keys" },
  { value: "pk_fk", label: "Keys" },
  { value: "all", label: "All columns" },
];
const PNG_SCALE = 2;
// Browsers refuse larger canvases.
const MAX_CANVAS_SIZE = 16384;
/** From this many tables on, a minimap shows which part of the diagram is on screen. */
const MINIMAP_MIN_ENTITIES = 30;
/** Each press of + or - scales by this. */
const ZOOM_STEP = 1.25;
/** How far an arrow key moves the diagram, in screen pixels. */
const PAN_STEP = 80;
/** A press that moves less than this, in pixels, before it is released is a click rather than a drag. */
const DRAG_THRESHOLD = 4;
const ANIMATION_MS = 180;
/** Diagram units between grid dots; the step is multiplied by 4 while the dots would be closer than MIN_GRID_PX. */
const GRID_STEP = 24;
const MIN_GRID_PX = 10;
/** Moving to a table zooms in to at least this scale, so that its columns can be read. */
const READABLE_SCALE = 1;

// The diagram brings its own <style>; a shadow root keeps it away from the page. These rules come first but
// win on specificity, so the diagram takes the page's colours and font instead of rusterd's.
const SHADOW_STYLE = `
:host { display: block; }
svg { display: block; width: 100%; height: 100%; }
svg .entity-bg { fill: var(--surface); }
svg .entity-header { fill: var(--header); }
svg .entity-border { stroke: var(--rule-strong); stroke-width: 1; }
svg .entity-separator { stroke: var(--rule); }
svg .entity-name, svg .column-text, svg .edge-label, svg .cardinality { fill: var(--ink); font-family: ui-monospace, monospace; }
svg .edge, svg .edge-symbol { stroke: var(--quiet); stroke-width: 1.25; }
svg .edge-symbol-zero { stroke: var(--quiet); fill: var(--ground); }
svg .edge-label-bg, svg .cardinality-bg { fill: var(--surface); }
.entity, .relation { transition: opacity 160ms ease-out; }
svg.has-selection .entity:not(.is-related), svg.has-selection .relation:not(.is-related) { opacity: 0.22; }
svg .entity.is-selected .entity-border { stroke: var(--key); stroke-width: 2.5; }
svg .relation.is-related .edge, svg .relation.is-related .edge-symbol { stroke: var(--key); stroke-width: 2.25; }
svg .relation.is-related .edge-symbol-zero { stroke: var(--key); }
@media (prefers-reduced-motion: reduce) { .entity, .relation { transition: none; } }
`;

type State = { status: "loading" } | { status: "ready"; erd: Erd } | { status: "failed"; message: string };
type Drawing = { svg: string; diagram: Diagram } | { error: string };

/** rusterd follows the system's colour scheme; follow the page's instead. Used for the saved files. */
function themed(svg: string, isDark: boolean): string {
  return svg.replace("@media (prefers-color-scheme: dark)", isDark ? "@media all" : "@media not all");
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

async function toPng(svg: string): Promise<Blob> {
  const image = new Image();
  image.src = `data:image/svg+xml;charset=utf-8,${encodeURIComponent(svg)}`;
  await image.decode();
  const scale = Math.min(PNG_SCALE, MAX_CANVAS_SIZE / Math.max(image.naturalWidth, image.naturalHeight));
  const canvas = document.createElement("canvas");
  canvas.width = Math.round(image.naturalWidth * scale);
  canvas.height = Math.round(image.naturalHeight * scale);
  const context = canvas.getContext("2d");
  if (context === null) throw new Error("the browser cannot draw the PNG");
  context.drawImage(image, 0, 0, canvas.width, canvas.height);
  return new Promise((resolve, reject) => {
    canvas.toBlob((blob) => (blob === null ? reject(new Error("the browser cannot write the PNG")) : resolve(blob)), "image/png");
  });
}

/** Wheel distances in pixels, whatever unit the device reports. */
function wheelPixels(event: WheelEvent): [number, number] {
  const unit = event.deltaMode === WheelEvent.DOM_DELTA_LINE ? 16 : event.deltaMode === WheelEvent.DOM_DELTA_PAGE ? 400 : 1;
  return [event.deltaX * unit, event.deltaY * unit];
}

export interface ErViewProps {
  /** Changes when the schema may have changed. */
  revision: number;
  isDark: boolean;
  fileName: string;
  /** The selected table. */
  selected: string | undefined;
  onSelect: (table: string | undefined) => void;
  onOpenTable: (table: string) => void;
  onCommands: (commands: ErCommands) => void;
}

export interface ErCommands {
  /** Selects the table and moves it to the centre. */
  goTo: (table: string) => void;
  /** Handles the diagram's keys, given every key typed while the diagram is shown, outside text fields. */
  handleKey: (event: KeyboardEvent) => void;
}

export function ErView(props: ErViewProps) {
  const [state, setState] = createSignal<State>({ status: "loading" });
  const [detail, setDetail] = createSignal<Detail>("all");
  const [isConnectedOnly, setIsConnectedOnly] = createSignal(false);
  const [view, setView] = createSignal<Viewport>({ x: 0, y: 0, scale: 1 });
  const [size, setSize] = createSignal<Size>({ width: 0, height: 0 });
  const [saveFailure, setSaveFailure] = createSignal("");
  const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
  const style = document.createElement("style");
  style.textContent = SHADOW_STYLE;
  let shadow: ShadowRoot | undefined;
  let canvas: HTMLDivElement | undefined;
  let root: HTMLDivElement | undefined;
  let loadCount = 0;
  let animation = 0;
  /** The drawing the view was last fitted or centred for. */
  let placed: Diagram | undefined;
  /** The scale on screen, kept outside the signal so that placing a drawing does not depend on the view it sets. */
  let shownScale = 1;
  let drag: { startX: number; startY: number; view: Viewport; moved: boolean } | undefined;
  const resizeObserver = new ResizeObserver(([entry]) => {
    if (entry !== undefined) setSize({ width: entry.contentRect.width, height: entry.contentRect.height });
  });
  onCleanup(() => {
    resizeObserver.disconnect();
    cancelAnimationFrame(animation);
  });

  async function load() {
    const current = ++loadCount;
    try {
      const [erd] = await Promise.all([api.erd(), loadRusterd()]);
      if (current !== loadCount) return;
      const previous = state();
      // Redraw only when the schema changed
      if (previous.status === "ready" && previous.erd.erd === erd.erd) return;
      setState({ status: "ready", erd });
    } catch (error) {
      if (current === loadCount) setState({ status: "failed", message: messageOf(error) });
    }
  }

  createEffect(
    () => props.revision,
    () => void load(),
  );

  const erd = () => {
    const current = state();
    return current.status === "ready" ? current.erd : undefined;
  };
  const loadFailure = () => {
    const current = state();
    return current.status === "failed" ? current.message : undefined;
  };
  const tableOf = (name: string | undefined) => erd()?.entities.find((entity) => entity.name === name)?.table;
  const entityOf = (table: string | undefined) => erd()?.entities.find((entity) => entity.table === table)?.name;
  /** The selected entity's name in the ERD source, unless the schema no longer has the table. */
  const activeSelection = () => entityOf(props.selected);
  const drawing = createMemo((): Drawing | undefined => {
    const known = erd();
    if (known === undefined || known.entities.length === 0) return undefined;
    const focus = isConnectedOnly() ? (activeSelection() ?? null) : null;
    const drawn = drawErd(known.erd, { detail: detail(), focus });
    if ("error" in drawn) return drawn;
    try {
      return { svg: drawn.svg, diagram: prepareDiagram(drawn.svg) };
    } catch (error) {
      return { error: messageOf(error) };
    }
  });
  const diagram = () => {
    const current = drawing();
    return current !== undefined && "diagram" in current ? current.diagram : undefined;
  };
  const drawFailure = () => {
    const current = drawing();
    return current !== undefined && "error" in current ? current.error : undefined;
  };
  const visible = () => ({ x: view().x, y: view().y, width: size().width / view().scale, height: size().height / view().scale });
  const baseName = () => (props.fileName.split(/[\\/]/).pop() ?? "").replace(/\.[^.]*$/, "") || "schema";

  createEffect(diagram, (drawn) => {
    shadow?.replaceChildren(style, ...(drawn === undefined ? [] : [drawn.svg]));
  });

  // Fits each new drawing, or keeps the selected table at the centre. A drawing that arrives while the
  // canvas has no size, as when the panel is hidden, waits until it has one.
  createEffect(
    () => ({ drawn: diagram(), known: size(), name: activeSelection() }),
    ({ drawn, known, name }) => {
      if (drawn === undefined || drawn === placed || known.width === 0 || known.height === 0) return;
      const scale = placed === undefined ? READABLE_SCALE : shownScale;
      placed = drawn;
      cancelAnimationFrame(animation);
      const entity = drawn.entities.find((candidate) => candidate.name === name);
      if (entity === undefined) setView(fitView(drawn, known));
      else setView(centerOn(entity.x + entity.width / 2, entity.y + entity.height / 2, scale, known));
    },
  );

  createEffect(
    () => ({ drawn: diagram(), current: view(), known: size() }),
    ({ drawn, current, known }) => {
      if (drawn === undefined || known.width === 0 || known.height === 0) return;
      shownScale = current.scale;
      drawn.svg.setAttribute("viewBox", `${current.x} ${current.y} ${known.width / current.scale} ${known.height / current.scale}`);
      let step = GRID_STEP * current.scale;
      while (step < MIN_GRID_PX) step *= 4;
      canvas?.style.setProperty("--grid-step", `${step}px`);
      canvas?.style.setProperty("--grid-x", `${-current.x * current.scale}px`);
      canvas?.style.setProperty("--grid-y", `${-current.y * current.scale}px`);
    },
  );

  createEffect(
    () => ({ drawn: diagram(), name: activeSelection() }),
    ({ drawn, name }) => {
      if (drawn === undefined) return;
      const related = name === undefined ? new Set<string>() : relatedTo(drawn, name);
      drawn.svg.classList.toggle("has-selection", name !== undefined);
      for (const group of drawn.svg.querySelectorAll("g.entity")) {
        const entity = group.getAttribute("data-entity") ?? "";
        group.classList.toggle("is-selected", entity === name);
        group.classList.toggle("is-related", related.has(entity));
      }
      for (const group of drawn.svg.querySelectorAll("g.relation")) {
        const isRelated = name !== undefined && (group.getAttribute("data-from") === name || group.getAttribute("data-to") === name);
        group.classList.toggle("is-related", isRelated);
      }
    },
  );

  onSettled(() => {
    props.onCommands({ goTo, handleKey });
  });

  function select(name: string | undefined) {
    props.onSelect(tableOf(name));
  }

  function goTo(table: string) {
    const name = entityOf(table);
    if (name === undefined) return;
    const wasSelected = props.selected === table;
    props.onSelect(table);
    // Drawing only the connected tables redraws for the new selection, and the redraw centres it
    if (isConnectedOnly() && !wasSelected) return;
    const entity = diagram()?.entities.find((candidate) => candidate.name === name);
    const known = size();
    if (entity === undefined || known.width === 0) return;
    animateTo(centerOn(entity.x + entity.width / 2, entity.y + entity.height / 2, Math.max(view().scale, READABLE_SCALE), known));
  }

  /** Moves smoothly to target: the centre and the scale change together. */
  function animateTo(target: Viewport) {
    cancelAnimationFrame(animation);
    const known = size();
    if (reducedMotion.matches || known.width === 0) {
      setView(target);
      return;
    }
    const centre = (at: Viewport) => [at.x + known.width / 2 / at.scale, at.y + known.height / 2 / at.scale] as const;
    const start = view();
    const [fromX, fromY] = centre(start);
    const [toX, toY] = centre(target);
    const began = performance.now();
    const step = (now: number) => {
      const progress = Math.min(1, (now - began) / ANIMATION_MS);
      const eased = 1 - (1 - progress) ** 3;
      const between = (from: number, to: number) => from + (to - from) * eased;
      setView(centerOn(between(fromX, toX), between(fromY, toY), between(start.scale, target.scale), known));
      if (progress < 1) animation = requestAnimationFrame(step);
    };
    animation = requestAnimationFrame(step);
  }

  function zoomBy(factor: number) {
    animateTo(zoomAt(view(), factor, size().width / 2, size().height / 2));
  }

  function showActualSize() {
    zoomBy(1 / view().scale);
  }

  function fit() {
    const drawn = diagram();
    if (drawn !== undefined) animateTo(fitView(drawn, size()));
  }

  function panBy(dx: number, dy: number) {
    cancelAnimationFrame(animation);
    setView((current) => ({ ...current, x: current.x + dx / current.scale, y: current.y + dy / current.scale }));
  }

  function openSelected() {
    const table = tableOf(activeSelection());
    if (table !== undefined) props.onOpenTable(table);
  }

  function entityUnder(event: MouseEvent) {
    const drawn = diagram();
    if (drawn === undefined || canvas === undefined) return undefined;
    const rect = canvas.getBoundingClientRect();
    const current = view();
    return entityAt(drawn.entities, current.x + (event.clientX - rect.left) / current.scale, current.y + (event.clientY - rect.top) / current.scale);
  }

  function handleWheel(event: WheelEvent) {
    if (canvas === undefined || diagram() === undefined) return;
    event.preventDefault();
    cancelAnimationFrame(animation);
    const [dx, dy] = wheelPixels(event);
    // A pinch on a trackpad arrives as a wheel event with ctrlKey set
    if (event.ctrlKey || event.metaKey) {
      const rect = canvas.getBoundingClientRect();
      const factor = Math.exp(-Math.max(-50, Math.min(50, dy)) * 0.01);
      setView((current) => zoomAt(current, factor, event.clientX - rect.left, event.clientY - rect.top));
      return;
    }
    if (event.shiftKey && dx === 0) panBy(dy, 0);
    else panBy(dx, dy);
  }

  function handlePointerDown(event: PointerEvent) {
    if (event.button !== 0 || canvas === undefined) return;
    cancelAnimationFrame(animation);
    canvas.setPointerCapture(event.pointerId);
    drag = { startX: event.clientX, startY: event.clientY, view: view(), moved: false };
  }

  function handlePointerMove(event: PointerEvent) {
    if (drag === undefined) {
      canvas?.classList.toggle("er__canvas--over-table", entityUnder(event) !== undefined);
      return;
    }
    const dx = event.clientX - drag.startX;
    const dy = event.clientY - drag.startY;
    if (!drag.moved && Math.hypot(dx, dy) < DRAG_THRESHOLD) return;
    drag.moved = true;
    canvas?.classList.add("er__canvas--dragging");
    setView({ x: drag.view.x - dx / drag.view.scale, y: drag.view.y - dy / drag.view.scale, scale: drag.view.scale });
  }

  function handlePointerUp(event: PointerEvent) {
    if (drag === undefined) return;
    const isClick = !drag.moved;
    drag = undefined;
    canvas?.classList.remove("er__canvas--dragging");
    if (isClick) select(entityUnder(event)?.name);
  }

  /** Zoom keys work wherever the focus is while the diagram is shown; the rest only inside the diagram. */
  function handleKey(event: KeyboardEvent) {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    const isOnCanvas = event.target === canvas;
    const isInside = event.target instanceof Node && root?.contains(event.target) === true;
    const pans: Record<string, [number, number]> = {
      ArrowLeft: [-PAN_STEP, 0],
      ArrowRight: [PAN_STEP, 0],
      ArrowUp: [0, -PAN_STEP],
      ArrowDown: [0, PAN_STEP],
    };
    const pan = pans[event.key];
    if (event.key === "+" || event.key === "=") zoomBy(ZOOM_STEP);
    else if (event.key === "-" || event.key === "_") zoomBy(1 / ZOOM_STEP);
    else if (event.key === "0") fit();
    else if (event.key === "1") showActualSize();
    else if (isInside && event.key === "Escape" && activeSelection() !== undefined) select(undefined);
    else if (isOnCanvas && pan !== undefined) panBy(...pan);
    else if (isOnCanvas && event.key === "Enter") openSelected();
    else return;
    event.preventDefault();
  }

  function attach(host: HTMLDivElement) {
    canvas = host;
    shadow = host.attachShadow({ mode: "open" });
    shadow.append(style);
    resizeObserver.observe(host);
    host.addEventListener("wheel", handleWheel, { passive: false });
  }

  function saveSvg() {
    const current = drawing();
    if (current === undefined || !("svg" in current)) return;
    saveBlob(new Blob([themed(current.svg, props.isDark)], { type: "image/svg+xml" }), `${baseName()}-er.svg`);
  }

  async function savePng() {
    const current = drawing();
    if (current === undefined || !("svg" in current)) return;
    setSaveFailure("");
    try {
      saveBlob(await toPng(themed(current.svg, props.isDark)), `${baseName()}-er.png`);
    } catch (error) {
      setSaveFailure(messageOf(error));
    }
  }

  return (
    <div class="er" ref={root}>
      <div class="er__bar">
        <div class="er__details" role="group" aria-label="Columns to draw">
          <For each={details}>
            {(item) => (
              <Button
                size="sm"
                variant={detail() === item.value ? "neutral" : "ghost"}
                aria-pressed={detail() === item.value ? "true" : "false"}
                onClick={() => setDetail(item.value)}
              >
                {item.label}
              </Button>
            )}
          </For>
        </div>
        <Button
          size="sm"
          variant={isConnectedOnly() ? "neutral" : "ghost"}
          aria-pressed={isConnectedOnly() ? "true" : "false"}
          disabled={activeSelection() === undefined}
          title="Draw only the selected table and the tables it is joined to"
          onClick={() => setIsConnectedOnly((on) => !on)}
        >
          Connected only
        </Button>
        <span class="app__spacer" />
        <Show when={tableOf(activeSelection())} fallback={<span class="er__hint">Click a table to select it</span>}>
          {(table) => (
            <span class="er__selection">
              <span class="er__selected-name">{table()}</span>
              <Button size="sm" variant="primary" onClick={openSelected} title="Open the table (Enter, or double-click it)">
                Open
              </Button>
            </span>
          )}
        </Show>
        <Button size="sm" variant="ghost" disabled={diagram() === undefined} onClick={saveSvg}>
          Save SVG
        </Button>
        <Button size="sm" variant="ghost" disabled={diagram() === undefined} onClick={() => void savePng()}>
          Save PNG
        </Button>
      </div>
      <div class="er__stage">
        <div
          class="er__canvas"
          ref={attach}
          tabindex="0"
          role="application"
          aria-label="ER diagram"
          aria-describedby="er-keys"
          onPointerDown={handlePointerDown}
          onPointerMove={handlePointerMove}
          onPointerUp={handlePointerUp}
          onPointerCancel={() => (drag = undefined)}
          onDblClick={(event) => {
            const table = tableOf(entityUnder(event)?.name);
            if (table !== undefined) props.onOpenTable(table);
          }}
        />
        <span id="er-keys" hidden>
          Arrow keys move the diagram. Plus and minus zoom, 0 shows the whole diagram, 1 shows it at 100%. Enter opens the
          selected table, Escape clears the selection.
        </span>
        <Switch>
          <Match when={state().status === "loading"}>
            <div class="er__message">
              <Spinner />
            </div>
          </Match>
          <Match when={loadFailure()}>
            {(message) => (
              <div class="er__message">
                <Alert variant="danger">{message()}</Alert>
              </div>
            )}
          </Match>
          <Match when={erd()?.entities.length === 0}>
            <p class="er__message muted">The database has no tables to draw.</p>
          </Match>
          <Match when={drawFailure()}>
            {(message) => (
              <div class="er__message">
                <Alert variant="danger">{message()}</Alert>
              </div>
            )}
          </Match>
        </Switch>
        <Show when={saveFailure()}>
          <div class="er__save-failure">
            <Alert variant="danger" onDismiss={() => setSaveFailure("")}>
              {saveFailure()}
            </Alert>
          </div>
        </Show>
        <Show when={diagram()}>
          {(drawn) => (
            <div class="er__corner">
              <Show when={drawn().entities.length >= MINIMAP_MIN_ENTITIES}>
                <Minimap
                  width={drawn().width}
                  height={drawn().height}
                  entities={drawn().entities}
                  selected={activeSelection()}
                  visible={visible()}
                  onMove={(x, y) => {
                    cancelAnimationFrame(animation);
                    setView(centerOn(x, y, view().scale, size()));
                  }}
                />
              </Show>
              <div class="er__zoom" role="group" aria-label="Zoom">
                <IconButton size="sm" variant="ghost" icon={<MinusIcon />} aria-label="Zoom out" title="Zoom out (-)" onClick={() => zoomBy(1 / ZOOM_STEP)} />
                <button type="button" class="er__scale" title="Show at 100% (1)" onClick={showActualSize}>
                  {Math.round(view().scale * 100)}%
                </button>
                <IconButton size="sm" variant="ghost" icon={<PlusIcon />} aria-label="Zoom in" title="Zoom in (+)" onClick={() => zoomBy(ZOOM_STEP)} />
                <IconButton
                  size="sm"
                  variant="ghost"
                  icon={<FitIcon />}
                  aria-label="Show the whole diagram"
                  title="Show the whole diagram (0)"
                  onClick={fit}
                />
              </div>
            </div>
          )}
        </Show>
      </div>
    </div>
  );
}
