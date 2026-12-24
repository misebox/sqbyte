import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { ColumnInfo, ForeignKey, IndexDetails, Structure, TableConstraint } from "./api";
import { CellValue } from "./CellValue";
import { Table, type Column } from "./components/ui";
import { CreateStatement, indexOrigins, keyColumnText, ObjectLink, triggerEventText, type ObjectLinks } from "./objects";

type TriggerSummary = Structure["triggers"][number];

const join = (names: (string | null)[], nullName: string) => names.map((name) => name ?? nullName).join(", ");

/** The constraints written on a column, in the order SQL usually puts them. */
function columnConstraints(column: ColumnInfo, autoincrement: boolean, isOnlyKey: boolean): string[] {
  const list: string[] = [];
  if (column.primaryKey > 0 && isOnlyKey) list.push(autoincrement ? "PRIMARY KEY AUTOINCREMENT" : "PRIMARY KEY");
  if (column.notNull) list.push("NOT NULL");
  if (column.unique) list.push("UNIQUE");
  if (column.collation !== null) list.push(`COLLATE ${column.collation}`);
  for (const check of column.checks) list.push(`${check.name === null ? "" : `CONSTRAINT ${check.name} `}CHECK (${check.expression})`);
  return list;
}

function Chips(props: { items: string[] }) {
  return (
    <span class="chips">
      <For each={props.items}>{(item) => <code class="chip">{item}</code>}</For>
    </span>
  );
}

function constraintText(constraint: TableConstraint): string {
  const name = constraint.name === null ? "" : `CONSTRAINT ${constraint.name} `;
  if (constraint.kind === "CHECK") return `${name}CHECK (${constraint.expression ?? ""})`;
  return `${name}${constraint.kind} (${constraint.columns.map(keyColumnText).join(", ")})`;
}

function foreignKeyActions(key: ForeignKey): string[] {
  const list: string[] = [];
  if (key.onDelete !== "NO ACTION") list.push(`ON DELETE ${key.onDelete}`);
  if (key.onUpdate !== "NO ACTION") list.push(`ON UPDATE ${key.onUpdate}`);
  if (key.deferred) list.push("DEFERRABLE INITIALLY DEFERRED");
  return list;
}

function Section(props: { title: string; count?: number; children: JSX.Element }) {
  return (
    <section class="details__section">
      <h3>
        {props.title}
        <Show when={props.count !== undefined}>
          <span class="details__count">{props.count}</span>
        </Show>
      </h3>
      {props.children}
    </section>
  );
}

export function StructureView(props: { structure: Structure; onCopySql: (sql: string) => void } & ObjectLinks) {
  const isTable = () => props.structure.type === "table";
  const keyCount = () => props.structure.columns.filter((column) => column.primaryKey > 0).length;
  const options = () =>
    [props.structure.strict && "STRICT", props.structure.withoutRowid && "WITHOUT ROWID"].filter((option) => typeof option === "string");

  const columnColumns: Column<ColumnInfo>[] = [
    { key: "name", header: "Name", nowrap: true, render: (_, column) => <code class="code">{column.name}</code> },
    { key: "type", header: "Type", nowrap: true },
    {
      key: "constraints",
      header: "Constraints",
      render: (_, column) => <Chips items={columnConstraints(column, props.structure.autoincrement, keyCount() === 1)} />,
    },
    {
      key: "default",
      header: "Default",
      render: (_, column) => (
        <Show when={column.default !== null}>
          <CellValue cell={column.default} />
        </Show>
      ),
    },
    {
      key: "generated",
      header: "Generated",
      render: (_, column) => (
        <Show when={column.generated}>
          {(expression) => <Chips items={[`AS (${expression()}) ${column.hidden === 3 ? "STORED" : "VIRTUAL"}`]} />}
        </Show>
      ),
    },
  ];

  const indexColumns: Column<IndexDetails>[] = [
    { key: "name", header: "Name", nowrap: true, render: (_, index) => <ObjectLink name={index.name} onOpen={props.onOpenIndex} /> },
    { key: "columns", header: "Columns", render: (_, index) => <code class="code">{index.columns.map(keyColumnText).join(", ")}</code> },
    { key: "unique", header: "Unique", render: (_, index) => (index.unique ? "Yes" : "") },
    { key: "where", header: "Where", render: (_, index) => (index.where === null ? "" : <code class="code">{index.where}</code>) },
    { key: "origin", header: "Created by", nowrap: true, render: (_, index) => indexOrigins[index.origin] },
  ];

  const triggerColumns: Column<TriggerSummary>[] = [
    { key: "name", header: "Name", nowrap: true, render: (_, trigger) => <ObjectLink name={trigger.name} onOpen={props.onOpenTrigger} /> },
    { key: "timing", header: "Timing", nowrap: true },
    { key: "event", header: "Event", nowrap: true, render: (_, trigger) => triggerEventText(trigger) },
  ];

  const foreignKeyColumns: Column<ForeignKey>[] = [
    { key: "from", header: "Columns", render: (_, key) => <code class="code">{key.from.join(", ")}</code> },
    { key: "table", header: "References", nowrap: true, render: (_, key) => <ObjectLink name={key.table} onOpen={props.onOpenTable} /> },
    { key: "to", header: "Referenced columns", render: (_, key) => <code class="code">{join(key.to, "(primary key)")}</code> },
    { key: "actions", header: "Actions", render: (_, key) => <Chips items={foreignKeyActions(key)} /> },
  ];

  const referencedByColumns: Column<ForeignKey>[] = [
    { key: "table", header: "Table", nowrap: true, render: (_, key) => <ObjectLink name={key.table} onOpen={props.onOpenTable} /> },
    { key: "from", header: "Columns", render: (_, key) => <code class="code">{key.from.join(", ")}</code> },
    { key: "to", header: "Referenced columns", render: (_, key) => <code class="code">{join(key.to, "(primary key)")}</code> },
    { key: "actions", header: "Actions", render: (_, key) => <Chips items={foreignKeyActions(key)} /> },
  ];

  return (
    <div class="details">
      <Show when={options().length > 0}>
        <p class="details__options">
          <Chips items={options()} />
        </p>
      </Show>
      <Section title="Columns" count={props.structure.columns.length}>
        <Table columns={columnColumns} data={props.structure.columns} aria-label="Columns" />
      </Section>
      <Show when={props.structure.constraints.length > 0}>
        <Section title="Table constraints" count={props.structure.constraints.length}>
          <ul class="details__list">
            <For each={props.structure.constraints}>{(constraint) => <li><code class="code">{constraintText(constraint)}</code></li>}</For>
          </ul>
        </Section>
      </Show>
      <Show when={isTable()}>
        <Section title="Indexes" count={props.structure.indexes.length}>
          <Show when={props.structure.indexes.length > 0} fallback={<p class="muted">No indexes</p>}>
            <Table columns={indexColumns} data={props.structure.indexes} aria-label="Indexes" />
          </Show>
        </Section>
      </Show>
      <Section title="Triggers" count={props.structure.triggers.length}>
        <Show when={props.structure.triggers.length > 0} fallback={<p class="muted">No triggers</p>}>
          <Table columns={triggerColumns} data={props.structure.triggers} aria-label="Triggers" />
        </Show>
      </Section>
      <Show when={isTable()}>
        <Section title="Foreign keys" count={props.structure.foreignKeys.length}>
          <Show when={props.structure.foreignKeys.length > 0} fallback={<p class="muted">No foreign keys</p>}>
            <Table columns={foreignKeyColumns} data={props.structure.foreignKeys} aria-label="Foreign keys" />
          </Show>
        </Section>
        <Section title="Referenced by" count={props.structure.referencedBy.length}>
          <Show when={props.structure.referencedBy.length > 0} fallback={<p class="muted">No table references this table</p>}>
            <Table columns={referencedByColumns} data={props.structure.referencedBy} aria-label="Referenced by" />
          </Show>
        </Section>
      </Show>
      <CreateStatement
        sql={props.structure.sql}
        missing={props.structure.internal ? "SQLite creates this table itself, so it has no CREATE statement." : "No CREATE statement is stored."}
        onCopySql={props.onCopySql}
      />
    </div>
  );
}
