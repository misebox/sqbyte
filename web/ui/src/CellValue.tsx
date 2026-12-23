import type { Cell } from "./api";
import { formatBytes, imageType } from "./values";

type Kind = "null" | "number" | "text" | "blob";

function describe(cell: Cell): { kind: Kind; text: string } {
  if (cell === null) return { kind: "null", text: "NULL" };
  if (typeof cell === "number") return { kind: "number", text: String(cell) };
  if (typeof cell === "string") return { kind: "text", text: cell };
  if ("int" in cell) return { kind: "number", text: cell.int };
  if ("real" in cell) return { kind: "number", text: cell.real };
  const image = imageType(cell);
  if (image) return { kind: "blob", text: `${image.slice("image/".length).toUpperCase()} image (${formatBytes(cell.size)})` };
  const more = cell.blob.length / 2 < cell.size ? "…" : "";
  return { kind: "blob", text: `x'${cell.blob}${more}' (${formatBytes(cell.size)})` };
}

/** NULL, numbers, text and BLOBs each look different, so NULL and an empty string never look alike. */
export function CellValue(props: { cell: Cell }) {
  const described = () => describe(props.cell);
  return (
    <span class={`cell cell--${described().kind}`} title={described().text}>
      {described().text}
    </span>
  );
}
