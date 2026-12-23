import { createEffect, createMemo, createSignal, For, onSettled } from "solid-js";
import { range, type GridProps } from "./grid";

const ROW_HEIGHT = 28;
const HEADER_HEIGHT = 30;
const NUMBER_WIDTH = 88;
const COLUMN_WIDTH = 180;
// Browsers cap the height of an element; past this the scroll position maps to a row by ratio.
const MAX_SCROLL_HEIGHT = 1_000_000;
const OVERSCAN_ROWS = 5;
const SETTLE_MS = 100;

export interface BlockGridProps extends GridProps {
  isLoaded: (index: number) => boolean;
  /** Called with the rows in view once scrolling has stopped for SETTLE_MS, never while the scrollbar is dragged. */
  onSettle: (first: number, end: number) => void;
  /** Changes when the rows in view must be requested again. */
  source: unknown;
}

/** Draws only the rows and columns in view. */
export function BlockGrid(props: BlockGridProps) {
  let scroller: HTMLDivElement | undefined;
  const [scrollTop, setScrollTop] = createSignal(0);
  const [scrollLeft, setScrollLeft] = createSignal(0);
  const [viewport, setViewport] = createSignal({ width: 0, height: 0 });
  let isDragging = false;
  let settleTimer: ReturnType<typeof setTimeout> | undefined;

  const contentHeight = () => props.rowCount * ROW_HEIGHT;
  const scrollHeight = () => Math.min(contentHeight(), MAX_SCROLL_HEIGHT);
  const bodyHeight = () => Math.max(0, viewport().height - HEADER_HEIGHT);
  const isScaled = () => contentHeight() > MAX_SCROLL_HEIGHT;
  const maxScroll = () => scrollHeight() + HEADER_HEIGHT - viewport().height;
  const maxTopRow = () => Math.max(0, props.rowCount - Math.floor(bodyHeight() / ROW_HEIGHT));
  /** The row at the top edge of the body, with a fraction when not scaled. */
  const topRow = createMemo(() => {
    if (!isScaled()) return scrollTop() / ROW_HEIGHT;
    return maxScroll() > 0 ? Math.round((scrollTop() / maxScroll()) * maxTopRow()) : 0;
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
    return range(first, Math.min(props.columnCount, first + count));
  });

  function scheduleLoad() {
    clearTimeout(settleTimer);
    settleTimer = setTimeout(() => {
      if (isDragging) return;
      const { first, end } = visibleRows();
      props.onSettle(first, end);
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

  /** Scrolls so that the cell is in view. */
  function reveal(index: number, column: number) {
    if (!scroller) return;
    const visibleCount = Math.max(1, Math.floor(bodyHeight() / ROW_HEIGHT));
    const top = Math.ceil(topRow());
    if (index < top || index >= top + visibleCount) {
      const target = index < top ? index : index - visibleCount + 1;
      scroller.scrollTop = isScaled() ? (target / Math.max(1, maxTopRow())) * maxScroll() : target * ROW_HEIGHT;
    }
    const left = column * COLUMN_WIDTH;
    const width = viewport().width - NUMBER_WIDTH;
    if (left < scroller.scrollLeft) scroller.scrollLeft = left;
    else if (left + COLUMN_WIDTH > scroller.scrollLeft + width) scroller.scrollLeft = left + COLUMN_WIDTH - width;
  }

  createEffect(
    () => props.source,
    () => scheduleLoad(),
  );
  createEffect(
    () => props.active,
    (active) => {
      if (active) reveal(active.index, active.column);
    },
  );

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
    };
  });

  const rowY = (index: number) => HEADER_HEIGHT + (index - topRow()) * ROW_HEIGHT;
  const columnX = (index: number) => NUMBER_WIDTH + index * COLUMN_WIDTH - scrollLeft();

  return (
    <div class="block-grid__scroller" ref={scroller} onScroll={handleScroll} onPointerDown={handlePointerDown}>
      <div
        class="block-grid__extent"
        style={{
          height: `${scrollHeight() + HEADER_HEIGHT}px`,
          width: `${NUMBER_WIDTH + props.columnCount * COLUMN_WIDTH}px`,
        }}
      >
        <div class="block-grid__view" style={{ width: `${viewport().width}px`, height: `${viewport().height}px` }}>
          <For each={drawnRows()} keyed={false}>
            {(index) => (
              <div
                class={["block-grid__row", props.rowClass(index()), { "block-grid__row--loading": !props.isLoaded(index()) }]}
                style={{ transform: `translateY(${rowY(index())}px)` }}
              >
                <For each={drawnColumns()} keyed={false}>
                  {(column) => (
                    <div
                      class={["block-grid__cell", props.cellClass(index(), column())]}
                      style={{ transform: `translateX(${columnX(column())}px)` }}
                      onClick={() => props.onCellClick({ index: index(), column: column() })}
                      onDblClick={() => props.onCellDoubleClick({ index: index(), column: column() })}
                    >
                      {props.isLoaded(index()) ? props.cell(index(), column()) : null}
                    </div>
                  )}
                </For>
                <div
                  class="block-grid__cell block-grid__number"
                  onClick={(event) => props.onRowNumberClick(index(), event)}
                >
                  {props.rowLabel(index())}
                </div>
              </div>
            )}
          </For>
          <div class="block-grid__row block-grid__header">
            <For each={drawnColumns()} keyed={false}>
              {(column) => (
                <div
                  class="block-grid__cell block-grid__heading"
                  style={{ transform: `translateX(${columnX(column())}px)` }}
                  onClick={() => props.onHeaderClick(column())}
                >
                  {props.header(column())}
                </div>
              )}
            </For>
            <div class="block-grid__cell block-grid__number">#</div>
          </div>
        </div>
      </div>
    </div>
  );
}
