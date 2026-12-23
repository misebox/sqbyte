import type { JSX } from "@solidjs/web";

export interface CellPosition {
  index: number;
  column: number;
}

/** What both grids, all rows and rows in view only, take from the table view. */
export interface GridProps {
  columnCount: number;
  /** Saved rows followed by new rows. */
  rowCount: number;
  rowLabel: (index: number) => string;
  header: (column: number) => JSX.Element;
  cell: (index: number, column: number) => JSX.Element;
  cellClass: (index: number, column: number) => string;
  rowClass: (index: number) => string;
  active: CellPosition | undefined;
  onCellClick: (position: CellPosition) => void;
  onCellDoubleClick: (position: CellPosition) => void;
  onRowNumberClick: (index: number, event: MouseEvent) => void;
  onHeaderClick: (column: number) => void;
}

export function range(start: number, end: number): number[] {
  return Array.from({ length: Math.max(0, end - start) }, (_, i) => start + i);
}
