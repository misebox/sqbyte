import { createEffect, createMemo, createSignal, For, Match, Show, Switch } from "solid-js";
import { api, type Erd } from "./api";
import { Alert, Button, Spinner } from "./components/ui";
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
// The diagram brings its own <style>; a shadow root keeps it away from the page.
const SHADOW_STYLE =
  ":host { display: block; } svg { display: block; } .entity-bg, .entity-header, .entity-name, .column-text { cursor: pointer; }";

type State = { status: "loading" } | { status: "ready"; erd: Erd } | { status: "failed"; message: string };

/** rusterd follows the system's colour scheme; follow the page's instead. */
function themed(svg: string, isDark: boolean): string {
  return svg.replace("@media (prefers-color-scheme: dark)", isDark ? "@media all" : "@media not all");
}

function messageOf(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function download(blob: Blob, fileName: string) {
  const url = URL.createObjectURL(blob);
  const link = document.createElement("a");
  link.href = url;
  link.download = fileName;
  link.click();
  setTimeout(() => URL.revokeObjectURL(url));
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

/** The entity whose box holds the point. Each box is an .entity-bg rect followed by its .entity-name text. */
function entityAt(svg: SVGSVGElement, clientX: number, clientY: number): string | undefined {
  const matrix = svg.getScreenCTM();
  if (matrix === null) return undefined;
  const point = new DOMPoint(clientX, clientY).matrixTransform(matrix.inverse());
  for (const box of svg.querySelectorAll<SVGRectElement>("rect.entity-bg")) {
    const x = box.x.baseVal.value;
    const y = box.y.baseVal.value;
    if (point.x < x || point.x > x + box.width.baseVal.value || point.y < y || point.y > y + box.height.baseVal.value) continue;
    let next = box.nextElementSibling;
    while (next !== null && !next.classList.contains("entity-name")) next = next.nextElementSibling;
    return next?.textContent ?? undefined;
  }
  return undefined;
}

export interface ErViewProps {
  /** Changes when the schema may have changed. */
  revision: number;
  isDark: boolean;
  fileName: string;
  onOpenTable: (table: string) => void;
}

export function ErView(props: ErViewProps) {
  const [state, setState] = createSignal<State>({ status: "loading" });
  const [detail, setDetail] = createSignal<Detail>("all");
  const [focus, setFocus] = createSignal("");
  const [saveFailure, setSaveFailure] = createSignal("");
  let shadow: ShadowRoot | undefined;
  let loadCount = 0;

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
  /** The chosen focus, unless the schema no longer has it. */
  const activeFocus = () => {
    const name = focus();
    return erd()?.entities.some((entity) => entity.name === name) ? name : "";
  };
  const drawn = createMemo(() => {
    const known = erd();
    if (known === undefined || known.entities.length === 0) return undefined;
    return drawErd(known.erd, { detail: detail(), focus: activeFocus() || null });
  });
  const svg = () => {
    const current = drawn();
    return current !== undefined && "svg" in current ? themed(current.svg, props.isDark) : undefined;
  };
  const drawFailure = () => {
    const current = drawn();
    return current !== undefined && "error" in current ? current.error : undefined;
  };
  const baseName = () => (props.fileName.split(/[\\/]/).pop() ?? "").replace(/\.[^.]*$/, "") || "schema";

  createEffect(svg, (markup) => {
    if (shadow !== undefined) shadow.innerHTML = `<style>${SHADOW_STYLE}</style>${markup ?? ""}`;
  });

  function attach(host: HTMLDivElement) {
    shadow = host.attachShadow({ mode: "open" });
    shadow.addEventListener("click", (event) => {
      const element = shadow?.querySelector("svg") ?? null;
      if (!(event instanceof MouseEvent) || element === null) return;
      const name = entityAt(element, event.clientX, event.clientY);
      const table = erd()?.entities.find((entity) => entity.name === name)?.table;
      if (table !== undefined) props.onOpenTable(table);
    });
  }

  function saveSvg() {
    const markup = svg();
    if (markup !== undefined) download(new Blob([markup], { type: "image/svg+xml" }), `${baseName()}-er.svg`);
  }

  async function savePng() {
    const markup = svg();
    if (markup === undefined) return;
    setSaveFailure("");
    try {
      download(await toPng(markup), `${baseName()}-er.png`);
    } catch (error) {
      setSaveFailure(messageOf(error));
    }
  }

  return (
    <div class="er">
      <div class="er__bar">
        <div class="er__details" role="group" aria-label="Columns to draw">
          <For each={details}>
            {(item) => (
              <Button size="sm" variant={detail() === item.value ? "primary" : "ghost"} onClick={() => setDetail(item.value)}>
                {item.label}
              </Button>
            )}
          </For>
        </div>
        <label class="er__focus">
          Focus
          <select class="er__select" onChange={(event) => setFocus(event.currentTarget.value)}>
            <option value="" selected={activeFocus() === ""}>
              All tables
            </option>
            <For each={erd()?.entities ?? []}>
              {(entity) => (
                <option value={entity.name} selected={activeFocus() === entity.name}>
                  {entity.table}
                </option>
              )}
            </For>
          </select>
        </label>
        <span class="app__spacer" />
        <Button size="sm" variant="ghost" disabled={svg() === undefined} onClick={saveSvg}>
          Save SVG
        </Button>
        <Button size="sm" variant="ghost" disabled={svg() === undefined} onClick={() => void savePng()}>
          Save PNG
        </Button>
      </div>
      <Switch>
        <Match when={state().status === "loading"}>
          <div class="centered">
            <Spinner />
          </div>
        </Match>
        <Match when={loadFailure()}>{(message) => <Alert variant="danger">{message()}</Alert>}</Match>
        <Match when={erd()?.entities.length === 0}>
          <p class="muted">No tables</p>
        </Match>
        <Match when={drawFailure()}>{(message) => <Alert variant="danger">{message()}</Alert>}</Match>
      </Switch>
      <Show when={saveFailure()}>
        <Alert variant="danger">{saveFailure()}</Alert>
      </Show>
      <Show when={svg() !== undefined}>
        <p class="muted er__hint">Click a table to open it.</p>
      </Show>
      <div class="er__canvas" ref={attach} />
    </div>
  );
}
