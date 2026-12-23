import { For } from "solid-js";
import type { Row, StatementResult } from "./api";

interface PlanNode {
  id: number;
  detail: string;
  children: PlanNode[];
}

/** Whether a result has the columns of EXPLAIN QUERY PLAN: id, parent, notused, detail. */
export function isPlan(result: StatementResult): boolean {
  return result.columns.join(",") === "id,parent,notused,detail";
}

/** The rows of EXPLAIN QUERY PLAN as a tree: each row names its parent's id, 0 for the top. */
function toTree(rows: Row[]): PlanNode[] {
  const nodes = new Map<number, PlanNode>();
  const roots: PlanNode[] = [];
  for (const [id, parent, , detail] of rows) {
    const node: PlanNode = { id: Number(id), detail: String(detail ?? ""), children: [] };
    nodes.set(node.id, node);
    const parentNode = nodes.get(Number(parent));
    if (parentNode) parentNode.children.push(node);
    else roots.push(node);
  }
  return roots;
}

function PlanList(props: { nodes: PlanNode[] }) {
  return (
    <ul class="plan-tree">
      <For each={props.nodes}>
        {(node) => (
          <li>
            <span class="plan-tree__detail">{node.detail}</span>
            {node.children.length > 0 && <PlanList nodes={node.children} />}
          </li>
        )}
      </For>
    </ul>
  );
}

export function PlanTree(props: { result: StatementResult }) {
  return (
    <div class="plan">
      <div class="muted">QUERY PLAN</div>
      <PlanList nodes={toTree(props.result.rows)} />
    </div>
  );
}
