import { For } from "solid-js";
import type { Box, Entity } from "./diagram";

/** The longer side of the minimap, in pixels. */
const MINIMAP_SIZE = 180;

export interface MinimapProps {
  width: number;
  height: number;
  entities: Entity[];
  selected: string | undefined;
  /** The part of the diagram the canvas shows, in diagram coordinates. */
  visible: Box;
  /** Asks to put the diagram point (x, y) at the centre of the canvas. */
  onMove: (x: number, y: number) => void;
}

/** The whole diagram in small, with a frame around the part on screen. Pressing or dragging moves the frame. */
export function Minimap(props: MinimapProps) {
  const ratio = () => MINIMAP_SIZE / Math.max(props.width, props.height);

  function moveTo(event: PointerEvent, element: SVGSVGElement) {
    const rect = element.getBoundingClientRect();
    props.onMove((event.clientX - rect.left) / ratio(), (event.clientY - rect.top) / ratio());
  }

  return (
    <svg
      class="minimap"
      width={props.width * ratio()}
      height={props.height * ratio()}
      viewBox={`0 0 ${props.width} ${props.height}`}
      aria-hidden="true"
      onPointerDown={(event) => {
        event.currentTarget.setPointerCapture(event.pointerId);
        moveTo(event, event.currentTarget);
      }}
      onPointerMove={(event) => {
        if (event.currentTarget.hasPointerCapture(event.pointerId)) moveTo(event, event.currentTarget);
      }}
    >
      <For each={props.entities}>
        {(entity) => (
          <rect
            class={["minimap__entity", { "minimap__entity--selected": entity.name === props.selected }]}
            x={entity.x}
            y={entity.y}
            width={entity.width}
            height={entity.height}
          />
        )}
      </For>
      <rect
        class="minimap__frame"
        x={props.visible.x}
        y={props.visible.y}
        width={props.visible.width}
        height={props.visible.height}
        vector-effect="non-scaling-stroke"
      />
    </svg>
  );
}
