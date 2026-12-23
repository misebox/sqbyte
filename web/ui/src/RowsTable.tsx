import { createEffect, For } from "solid-js";
import { range, type GridProps } from "./grid";

/** Every row of a table in the DOM, scrolled by the browser. Used below the cell limit the server applies. */
export function RowsTable(props: GridProps) {
  let scroller: HTMLDivElement | undefined;
  const columns = () => range(0, props.columnCount);

  createEffect(
    () => props.active,
    (active) => {
      if (!active || !scroller) return;
      const row = scroller.querySelector("tbody")?.children[active.index];
      row?.children[active.column + 1]?.scrollIntoView({ block: "nearest", inline: "nearest" });
    },
  );

  return (
    <div class="result-scroll" ref={scroller}>
      <table class="result result--rows">
        <thead>
          <tr>
            <th class="row-number">#</th>
            <For each={columns()}>
              {(column) => (
                <th class="result__heading" onClick={() => props.onHeaderClick(column)}>
                  {props.header(column)}
                </th>
              )}
            </For>
          </tr>
        </thead>
        <tbody>
          <For each={range(0, props.rowCount)}>
            {(index) => (
              <tr class={props.rowClass(index)}>
                <td class="row-number" onClick={(event) => props.onRowNumberClick(index, event)}>
                  {props.rowLabel(index)}
                </td>
                <For each={columns()}>
                  {(column) => (
                    <td
                      class={props.cellClass(index, column)}
                      onClick={() => props.onCellClick({ index, column })}
                      onDblClick={() => props.onCellDoubleClick({ index, column })}
                    >
                      {props.cell(index, column)}
                    </td>
                  )}
                </For>
              </tr>
            )}
          </For>
        </tbody>
      </table>
    </div>
  );
}
