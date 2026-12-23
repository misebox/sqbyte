import { Show } from "solid-js";
import type { Structure } from "./api";
import { CellValue } from "./CellValue";
import { Badge, Table, type Column } from "./components/ui";

type ColumnInfo = Structure["columns"][number];
type IndexInfo = Structure["indexes"][number];
type ForeignKeyInfo = Structure["foreignKeys"][number];

const yes = (value: unknown) => (value ? "yes" : "");
const join = (names: (string | null)[], nullName: string) => names.map((name) => name ?? nullName).join(", ");
const origins: Record<string, string> = { c: "CREATE INDEX", u: "UNIQUE", pk: "PRIMARY KEY" };

const columnColumns: Column<ColumnInfo>[] = [
  { key: "name", header: "Name", nowrap: true },
  { key: "type", header: "Type", nowrap: true },
  { key: "primaryKey", header: "Primary key", render: (_, column) => (column.primaryKey > 0 ? String(column.primaryKey) : "") },
  { key: "notNull", header: "Not null", render: yes },
  {
    key: "default",
    header: "Default",
    render: (_, column) => (
      <Show when={column.default !== null}>
        <CellValue cell={column.default} />
      </Show>
    ),
  },
  { key: "hidden", header: "Generated", render: yes },
];

const indexColumns: Column<IndexInfo>[] = [
  { key: "name", header: "Name", nowrap: true },
  { key: "columns", header: "Columns", render: (_, index) => join(index.columns, "(expression)") },
  { key: "unique", header: "Unique", render: yes },
  { key: "partial", header: "Partial", render: yes },
  { key: "origin", header: "Origin", render: (_, index) => origins[index.origin] ?? index.origin },
];

const foreignKeyColumns: Column<ForeignKeyInfo>[] = [
  { key: "from", header: "Columns", render: (_, key) => key.from.join(", ") },
  { key: "table", header: "References", nowrap: true },
  { key: "to", header: "Referenced columns", render: (_, key) => join(key.to, "(primary key)") },
  { key: "onUpdate", header: "On update" },
  { key: "onDelete", header: "On delete" },
];

const referencedByColumns: Column<ForeignKeyInfo>[] = [
  { key: "table", header: "Table", nowrap: true },
  { key: "from", header: "Columns", render: (_, key) => key.from.join(", ") },
  { key: "to", header: "Referenced columns", render: (_, key) => join(key.to, "(primary key)") },
  { key: "onUpdate", header: "On update" },
  { key: "onDelete", header: "On delete" },
];

export function StructureView(props: { structure: Structure }) {
  return (
    <div class="structure">
      <section>
        <h3>
          Columns <Badge>{props.structure.columns.length}</Badge>
        </h3>
        <Table columns={columnColumns} data={props.structure.columns} aria-label="Columns" />
      </section>
      <Show when={props.structure.type === "table"}>
        <section>
          <h3>
            Indexes <Badge>{props.structure.indexes.length}</Badge>
          </h3>
          <Show when={props.structure.indexes.length > 0} fallback={<p class="muted">No indexes</p>}>
            <Table columns={indexColumns} data={props.structure.indexes} aria-label="Indexes" />
          </Show>
        </section>
        <section>
          <h3>
            Foreign keys <Badge>{props.structure.foreignKeys.length}</Badge>
          </h3>
          <Show when={props.structure.foreignKeys.length > 0} fallback={<p class="muted">No foreign keys</p>}>
            <Table columns={foreignKeyColumns} data={props.structure.foreignKeys} aria-label="Foreign keys" />
          </Show>
        </section>
        <section>
          <h3>
            Referenced by <Badge>{props.structure.referencedBy.length}</Badge>
          </h3>
          <Show when={props.structure.referencedBy.length > 0} fallback={<p class="muted">No table references this table</p>}>
            <Table columns={referencedByColumns} data={props.structure.referencedBy} aria-label="Referenced by" />
          </Show>
        </section>
      </Show>
      <Show when={props.structure.sql}>
        {(sql) => (
          <section>
            <h3>SQL</h3>
            <pre class="sql-text">{sql()}</pre>
          </section>
        )}
      </Show>
    </div>
  );
}
