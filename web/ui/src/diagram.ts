export interface Box {
  x: number;
  y: number;
  width: number;
  height: number;
}

export interface Entity extends Box {
  /** The entity's name in the ERD source. */
  name: string;
}

export interface Relation {
  from: string | undefined;
  to: string | undefined;
}

export interface Diagram {
  svg: SVGSVGElement;
  width: number;
  height: number;
  entities: Entity[];
  relations: Relation[];
}

/** Diagram coordinates at the canvas's top-left corner, and screen pixels per diagram unit. */
export interface Viewport {
  x: number;
  y: number;
  scale: number;
}

export interface Size {
  width: number;
  height: number;
}

export const MIN_SCALE = 0.1;
export const MAX_SCALE = 4;
/** Room left around the diagram when it is fitted, in screen pixels. */
const FIT_MARGIN = 24;
/** Lines end on a box's border; the margin absorbs rounding in the drawn coordinates. */
const BORDER_TOLERANCE = 1.5;

const SVG_NS = "http://www.w3.org/2000/svg";

function numberAttribute(element: Element, name: string): number {
  return Number(element.getAttribute(name) ?? "0");
}

function contains(box: Box, x: number, y: number, tolerance = 0): boolean {
  return x >= box.x - tolerance && x <= box.x + box.width + tolerance && y >= box.y - tolerance && y <= box.y + box.height + tolerance;
}

/** The point an element is drawn from, used to find the box it belongs to. */
function anchorOf(element: Element): [number, number] {
  switch (element.tagName) {
    case "line":
      return [numberAttribute(element, "x1"), numberAttribute(element, "y1")];
    case "circle":
      return [numberAttribute(element, "cx"), numberAttribute(element, "cy")];
    default:
      return [numberAttribute(element, "x"), numberAttribute(element, "y")];
  }
}

function endsOf(path: Element): [[number, number], [number, number]] | undefined {
  const numbers = (path.getAttribute("d") ?? "").match(/-?\d+(\.\d+)?/g)?.map(Number) ?? [];
  if (numbers.length < 4) return undefined;
  const at = (index: number) => numbers[index] ?? 0;
  return [
    [at(0), at(1)],
    [at(numbers.length - 2), at(numbers.length - 1)],
  ];
}

export function entityAt(entities: Entity[], x: number, y: number): Entity | undefined {
  return entities.find((entity) => contains(entity, x, y));
}

/**
 * Parses rusterd's SVG and groups its flat shapes. rusterd draws every shape at the top level, with no group
 * or name per table, so each table is found from its .entity-bg box, and each shape goes to the box it is
 * drawn in. Lines are told apart by the boxes their two ends touch; the symbols after a line belong to it.
 */
export function prepareDiagram(markup: string): Diagram {
  const parsed = new DOMParser().parseFromString(markup, "image/svg+xml").documentElement;
  const svg = document.importNode(parsed, true);
  if (!(svg instanceof SVGSVGElement)) throw new Error("rusterd did not return an SVG");
  const [, , width = 0, height = 0] = (svg.getAttribute("viewBox") ?? "").split(/\s+/).map(Number);
  // Its size is set by the canvas, not by the fixed width and height rusterd writes.
  svg.removeAttribute("width");
  svg.removeAttribute("height");
  svg.querySelector("rect.canvas")?.remove();

  const shapes = Array.from(svg.children).filter((element) => element.tagName !== "style");
  const entities: (Entity & { group: SVGGElement })[] = [];
  for (const box of shapes.filter((element) => element.matches("rect.entity-bg"))) {
    const group = document.createElementNS(SVG_NS, "g");
    group.setAttribute("class", "entity");
    const [x, y] = anchorOf(box);
    entities.push({ name: "", x, y, width: numberAttribute(box, "width"), height: numberAttribute(box, "height"), group });
  }

  type Ends = { from: Entity | undefined; to: Entity | undefined; group: SVGGElement };
  const ends: Ends[] = [];
  let current: SVGGElement | undefined;
  for (const shape of shapes) {
    const isEntityShape = Array.from(shape.classList).some((name) => name.startsWith("entity-") || name === "column-text");
    if (isEntityShape) {
      const [x, y] = anchorOf(shape);
      const owner = entities.find((entity) => contains(entity, x, y));
      if (owner === undefined) continue;
      owner.group.append(shape);
      if (shape.classList.contains("entity-name")) owner.name = shape.textContent ?? "";
      continue;
    }
    if (shape.classList.contains("edge")) {
      current = document.createElementNS(SVG_NS, "g");
      current.setAttribute("class", "relation");
      const points = endsOf(shape);
      ends.push({
        from: points && entities.find((entity) => contains(entity, ...points[0], BORDER_TOLERANCE)),
        to: points && entities.find((entity) => contains(entity, ...points[1], BORDER_TOLERANCE)),
        group: current,
      });
    }
    current?.append(shape);
  }
  // Lines come before the boxes, so the names are read only once every shape is placed.
  const relations: Relation[] = ends.map(({ from, to, group }) => {
    if (from !== undefined) group.setAttribute("data-from", from.name);
    if (to !== undefined) group.setAttribute("data-to", to.name);
    return { from: from?.name, to: to?.name };
  });
  for (const entity of entities) entity.group.setAttribute("data-entity", entity.name);
  svg.append(...ends.map((end) => end.group), ...entities.map((entity) => entity.group));

  return {
    svg,
    width,
    height,
    entities: entities.map(({ group: _, ...entity }) => entity),
    relations,
  };
}

/** The entity and every entity a line joins it to. */
export function relatedTo(diagram: Diagram, name: string): Set<string> {
  const related = new Set([name]);
  for (const relation of diagram.relations) {
    if (relation.from === name && relation.to !== undefined) related.add(relation.to);
    if (relation.to === name && relation.from !== undefined) related.add(relation.from);
  }
  return related;
}

export function clampScale(scale: number): number {
  return Math.min(MAX_SCALE, Math.max(MIN_SCALE, scale));
}

/** Scales by factor while the diagram point under (px, py) on the canvas stays put. */
export function zoomAt(view: Viewport, factor: number, px: number, py: number): Viewport {
  const scale = clampScale(view.scale * factor);
  return { x: view.x + px / view.scale - px / scale, y: view.y + py / view.scale - py / scale, scale };
}

/** Puts the diagram point (x, y) at the centre of the canvas. */
export function centerOn(x: number, y: number, scale: number, size: Size): Viewport {
  return { x: x - size.width / 2 / scale, y: y - size.height / 2 / scale, scale };
}

/** The whole diagram, centred; never larger than 100%. */
export function fitView(diagram: Size, size: Size): Viewport {
  const scale = clampScale(
    Math.min(1, (size.width - FIT_MARGIN * 2) / diagram.width, (size.height - FIT_MARGIN * 2) / diagram.height),
  );
  return centerOn(diagram.width / 2, diagram.height / 2, scale, size);
}
