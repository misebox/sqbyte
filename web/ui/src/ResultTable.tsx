import { For } from "solid-js";
import type { Row } from "./api";
import { CellValue } from "./CellValue";

/** Every row in the DOM, scrolled by the browser. Used below the cell limit the server applies. */
export function ResultTable(props: { columns: string[]; rows: Row[] }) {
  return (
    <div class="result-scroll">
      <table class="result">
        <thead>
          <tr>
            <th class="row-number">#</th>
            <For each={props.columns} keyed={false}>
              {(column) => <th>{column()}</th>}
            </For>
          </tr>
        </thead>
        <tbody>
          <For each={props.rows}>
            {(row, index) => (
              <tr>
                <td class="row-number">{index() + 1}</td>
                <For each={row} keyed={false}>
                  {(cell) => (
                    <td>
                      <CellValue cell={cell()} />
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
