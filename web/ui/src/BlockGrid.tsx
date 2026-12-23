import { createMemo, createSignal, For, onSettled, Show } from "solid-js";
import { api, type Key, type Row } from "./api";
import { CellValue } from "./CellValue";

const ROW_HEIGHT = 28;
const HEADER_HEIGHT = 30;
const NUMBER_WIDTH = 88;
const COLUMN_WIDTH = 180;
// Browsers cap the height of an element; past this the scroll position maps to a row by ratio.
const MAX_SCROLL_HEIGHT = 1_000_000;
const OVERSCAN_ROWS = 5;
const SETTLE_MS = 100;
const MAX_CACHED_BLOCKS = 50;

export interface BlockGridProps {
  table: string;
  columns: string[];
  rowCount: number;
  blockSize: number;
  /** The first key of each block of blockSize rows. */
  keys: Key[];
}

function range(start: number, end: number): number[] {
  return Array.from({ length: Math.max(0, end - start) }, (_, i) => start + i);
}

/**
 * Draws only the rows and columns in view. Blocks of rows are requested once
 * scrolling has stopped for SETTLE_MS, never while the scrollbar is dragged,
 * and are kept in a least-recently-used cache.
 */
export function BlockGrid(props: BlockGridProps) {
  let scroller: HTMLDivElement | undefined;
  const [scrollTop, setScrollTop] = createSignal(0);
  const [scrollLeft, setScrollLeft] = createSignal(0);
  const [viewport, setViewport] = createSignal({ width: 0, height: 0 });
  const [loadedCount, setLoadedCount] = createSignal(0);
  const [failure, setFailure] = createSignal("");
  // Map order is the order of last use: the first entry is evicted first.
  const cache = new Map<number, Row[]>();
  const inflight = new Map<number, AbortController>();
  let isDragging = false;
  let settleTimer: ReturnType<typeof setTimeout> | undefined;

  const contentHeight = () => props.rowCount * ROW_HEIGHT;
  const scrollHeight = () => Math.min(contentHeight(), MAX_SCROLL_HEIGHT);
  const bodyHeight = () => Math.max(0, viewport().height - HEADER_HEIGHT);
  const isScaled = () => contentHeight() > MAX_SCROLL_HEIGHT;
  /** The row at the top edge of the body, with a fraction when not scaled. */
  const topRow = createMemo(() => {
    if (!isScaled()) return scrollTop() / ROW_HEIGHT;
    const maxScroll = scrollHeight() + HEADER_HEIGHT - viewport().height;
    const maxTopRow = Math.max(0, props.rowCount - Math.floor(bodyHeight() / ROW_HEIGHT));
    return maxScroll > 0 ? Math.round((scrollTop() / maxScroll) * maxTopRow) : 0;
  });
  const visibleRows = createMemo(() => {
    const first = Math.floor(topRow());
    return { first, end: Math.min(props.rowCount, first + Math.ceil(bodyHeight() / ROW_HEIGHT) + 1) };
  });
  const drawnRows = createMemo(() => {
    const { first, end } = visibleRows();
    return range(Math.max(0, first - OVERSCAN_ROWS), Math.min(props.rowCount, end + OVERSCAN_ROWS));
  });
  const drawnColumns = createMemo(() => {
    const first = Math.floor(Math.max(0, scrollLeft() - NUMBER_WIDTH) / COLUMN_WIDTH);
    const count = Math.ceil(viewport().width / COLUMN_WIDTH) + 1;
    return range(first, Math.min(props.columns.length, first + count));
  });

  function rowAt(index: number): Row | undefined {
    loadedCount();
    return cache.get(Math.floor(index / props.blockSize))?.[index % props.blockSize];
  }

  function remember(block: number, rows: Row[]) {
    cache.delete(block);
    cache.set(block, rows);
    for (const oldest of cache.keys()) {
      if (cache.size <= MAX_CACHED_BLOCKS) break;
      cache.delete(oldest);
    }
  }

  async function fetchBlock(block: number) {
    const key = props.keys[block];
    if (!key) return;
    const controller = new AbortController();
    inflight.set(block, controller);
    try {
      const { rows } = await api.block(props.table, key, controller.signal);
      remember(block, rows);
      setLoadedCount((count) => count + 1);
    } catch (error) {
      if (!controller.signal.aborted) setFailure(error instanceof Error ? error.message : String(error));
    } finally {
      if (inflight.get(block) === controller) inflight.delete(block);
    }
  }

  /** Requests the blocks in view, then one block on each side; cancels requests for blocks no longer near. */
  function loadVisible() {
    const { first, end } = visibleRows();
    if (end <= first) return;
    const firstBlock = Math.floor(first / props.blockSize);
    const lastBlock = Math.floor((end - 1) / props.blockSize);
    const wanted = [...range(firstBlock, lastBlock + 1), firstBlock - 1, lastBlock + 1].filter(
      (block) => block >= 0 && block < props.keys.length,
    );
    for (const [block, controller] of inflight) {
      if (wanted.includes(block)) continue;
      controller.abort();
      inflight.delete(block);
    }
    for (const block of wanted) {
      const rows = cache.get(block);
      if (rows) remember(block, rows);
      else if (!inflight.has(block)) void fetchBlock(block);
    }
  }

  function scheduleLoad() {
    clearTimeout(settleTimer);
    settleTimer = setTimeout(() => {
      if (!isDragging) loadVisible();
    }, SETTLE_MS);
  }

  function handleScroll() {
    if (!scroller) return;
    setScrollTop(scroller.scrollTop);
    setScrollLeft(scroller.scrollLeft);
    scheduleLoad();
  }

  // The content covers the whole scroller, so a press on the scroller itself is on its scrollbar.
  function handlePointerDown(event: PointerEvent) {
    if (event.target === scroller) isDragging = true;
  }

  function handlePointerUp() {
    if (!isDragging) return;
    isDragging = false;
    scheduleLoad();
  }

  onSettled(() => {
    if (!scroller) return;
    const observer = new ResizeObserver(([entry]) => {
      if (!entry) return;
      setViewport({ width: entry.contentRect.width, height: entry.contentRect.height });
      scheduleLoad();
    });
    observer.observe(scroller);
    window.addEventListener("pointerup", handlePointerUp);
    return () => {
      observer.disconnect();
      window.removeEventListener("pointerup", handlePointerUp);
      clearTimeout(settleTimer);
      for (const controller of inflight.values()) controller.abort();
    };
  });

  const rowY = (index: number) => HEADER_HEIGHT + (index - topRow()) * ROW_HEIGHT;
  const columnX = (index: number) => NUMBER_WIDTH + index * COLUMN_WIDTH - scrollLeft();

  return (
    <div class="block-grid">
      <Show when={failure()}>
        <p class="block-grid__failure">{failure()}</p>
      </Show>
      <div class="block-grid__scroller" ref={scroller} onScroll={handleScroll} onPointerDown={handlePointerDown}>
        <div
          class="block-grid__extent"
          style={{
            height: `${scrollHeight() + HEADER_HEIGHT}px`,
            width: `${NUMBER_WIDTH + props.columns.length * COLUMN_WIDTH}px`,
          }}
        >
          <div class="block-grid__view" style={{ width: `${viewport().width}px`, height: `${viewport().height}px` }}>
            <For each={drawnRows()} keyed={false}>
              {(index) => (
                <div
                  class={["block-grid__row", { "block-grid__row--loading": !rowAt(index()) }]}
                  style={{ transform: `translateY(${rowY(index())}px)` }}
                >
                  <For each={drawnColumns()} keyed={false}>
                    {(column) => (
                      <div class="block-grid__cell" style={{ transform: `translateX(${columnX(column())}px)` }}>
                        <Show when={rowAt(index())}>{(row) => <CellValue cell={row()[column()] ?? null} />}</Show>
                      </div>
                    )}
                  </For>
                  <div class="block-grid__cell block-grid__number">{index() + 1}</div>
                </div>
              )}
            </For>
            <div class="block-grid__row block-grid__header">
              <For each={drawnColumns()} keyed={false}>
                {(column) => (
                  <div class="block-grid__cell" style={{ transform: `translateX(${columnX(column())}px)` }}>
                    {props.columns[column()]}
                  </div>
                )}
              </For>
              <div class="block-grid__cell block-grid__number">#</div>
            </div>
          </div>
        </div>
      </div>
    </div>
  );
}
