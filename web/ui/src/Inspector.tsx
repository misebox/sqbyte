import { createEffect, createSignal, For, Show } from "solid-js";
import { api, type Cell, type ColumnInfo, type ForeignKey, type Key, type View } from "./api";
import { CellValue } from "./CellValue";
import { Button } from "./components/ui";
import { base64, equalsCondition, formatBytes, imageType, isBlob, prettyJson } from "./values";

/** Images up to this size are read whole to show them. */
const MAX_IMAGE_SIZE = 16 * 1024 * 1024;

export interface InspectorProps {
  table: string;
  column: ColumnInfo | undefined;
  columnName: string;
  cell: Cell;
  /** The saved row's key; undefined for new rows and rows that cannot be identified. */
  rowKey: Key | undefined;
  /** The value of a column of the row, by name. */
  valueOf: (column: string) => Cell;
  foreignKeys: ForeignKey[];
  referencedBy: ForeignKey[];
  onOpenTable: (table: string, view: View) => void;
}

function storageClass(cell: Cell): string {
  if (cell === null) return "null";
  if (typeof cell === "number") return Number.isInteger(cell) ? "integer" : "real";
  if (typeof cell === "string") return "text";
  if ("int" in cell) return "integer";
  if ("real" in cell) return "real";
  return "blob";
}

function filtered(filter: string): View {
  return { filter, sort: "", descending: false };
}

/** The full value of the active cell, with links along foreign keys. */
export function Inspector(props: InspectorProps) {
  const [image, setImage] = createSignal<{ url: string } | { failure: string }>();
  let imageCount = 0;

  async function loadImage(cell: Cell, key: Key | undefined, column: string) {
    const current = ++imageCount;
    setImage(undefined);
    const type = imageType(cell);
    if (!type || !key || !isBlob(cell) || cell.size > MAX_IMAGE_SIZE) return;
    try {
      const bytes = await api.bytes(props.table, key, column);
      if (current === imageCount) setImage({ url: `data:${type};base64,${base64(bytes)}` });
    } catch (error) {
      if (current === imageCount) setImage({ failure: error instanceof Error ? error.message : String(error) });
    }
  }

  createEffect(
    () => ({ cell: props.cell, key: props.rowKey, column: props.columnName }),
    ({ cell, key, column }) => void loadImage(cell, key, column),
  );

  const imageUrl = () => {
    const current = image();
    return current && "url" in current ? current.url : undefined;
  };
  const imageFailure = () => {
    const current = image();
    return current && "failure" in current ? current.failure : undefined;
  };

  const outgoing = () =>
    props.foreignKeys.flatMap((key) => {
      const to = key.to.filter((name) => name !== null);
      if (!key.from.includes(props.columnName) || to.length !== key.from.length) return [];
      const condition = equalsCondition(to, key.from.map(props.valueOf));
      return condition ? [{ key, condition }] : [];
    });
  const incoming = () =>
    props.rowKey === undefined
      ? []
      : props.referencedBy.flatMap((key) => {
          const to = key.to.filter((name) => name !== null);
          if (to.length !== key.from.length) return [];
          const condition = equalsCondition(key.from, to.map(props.valueOf));
          return condition ? [{ key, condition }] : [];
        });

  return (
    <aside class="inspector" aria-label="Cell">
      <header class="inspector__header">
        <strong>{props.columnName}</strong>
        <span class="muted">
          {props.column?.type || "no type"} · {storageClass(props.cell)}
        </span>
      </header>
      <Show
        when={prettyJson(props.cell)}
        fallback={
          <Show
            when={typeof props.cell === "string" && props.cell}
            fallback={
              <div class="inspector__value">
                <CellValue cell={props.cell} />
              </div>
            }
          >
            {(text) => <pre class="inspector__text">{text()}</pre>}
          </Show>
        }
      >
        {(json) => (
          <>
            <span class="muted">JSON</span>
            <pre class="inspector__text">{json()}</pre>
          </>
        )}
      </Show>
      <Show when={isBlob(props.cell) && props.cell}>
        {(blob) => (
          <p class="muted">
            {formatBytes(blob().size)}. BLOBs cannot be edited here.
          </p>
        )}
      </Show>
      <Show when={imageUrl()}>{(url) => <img class="inspector__image" src={url()} alt={`${props.columnName} image`} />}</Show>
      <Show when={imageFailure()}>{(message) => <p class="muted">{message()}</p>}</Show>
      <For each={outgoing()}>
        {(link) => (
          <Button size="sm" variant="ghost" onClick={() => props.onOpenTable(link.key.table, filtered(link.condition))}>
            Open the row in {link.key.table}
          </Button>
        )}
      </For>
      <Show when={incoming().length > 0}>
        <section class="inspector__section">
          <span class="muted">Rows that reference this row</span>
          <For each={incoming()}>
            {(link) => (
              <Button size="sm" variant="ghost" onClick={() => props.onOpenTable(link.key.table, filtered(link.condition))}>
                {link.key.table} ({link.key.from.join(", ")})
              </Button>
            )}
          </For>
        </section>
      </Show>
    </aside>
  );
}
