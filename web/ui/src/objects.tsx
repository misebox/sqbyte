import { For, Show } from "solid-js";
import type { JSX } from "@solidjs/web";
import type { DatabaseProperties, IndexDetails, KeyColumn, TriggerDetails } from "./api";
import { Button, Table, type Column } from "./components/ui";
import { formatBytes } from "./values";

/** Opens a table, view, index or trigger by name. */
export interface ObjectLinks {
  onOpenTable: (name: string) => void;
  onOpenIndex: (name: string) => void;
  onOpenTrigger: (name: string) => void;
}

export const indexOrigins: Record<IndexDetails["origin"], string> = {
  c: "CREATE INDEX",
  u: "UNIQUE constraint",
  pk: "PRIMARY KEY constraint",
};

/** A column of an index or a constraint as SQL writes it. BINARY, the default collation, is left out. */
export function keyColumnText(column: KeyColumn): string {
  const parts = [column.name ?? column.expression ?? ""];
  if (column.collation !== null && column.collation !== "BINARY") parts.push(`COLLATE ${column.collation}`);
  if (column.descending) parts.push("DESC");
  return parts.join(" ");
}

export function triggerEventText(trigger: { event: string; columns: string[] }): string {
  return trigger.columns.length > 0 ? `${trigger.event} OF ${trigger.columns.join(", ")}` : trigger.event;
}

export function ObjectLink(props: { name: string; onOpen: (name: string) => void }) {
  return (
    <button type="button" class="object-link" onClick={() => props.onOpen(props.name)}>
      {props.name}
    </button>
  );
}

/** A CREATE statement exactly as the database stores it. */
export function CreateStatement(props: { sql: string | null; missing: string; onCopySql: (sql: string) => void }) {
  return (
    <section class="details__section">
      <div class="details__heading">
        <h3>CREATE statement</h3>
        <Show when={props.sql}>
          {(sql) => (
            <Button size="sm" variant="ghost" onClick={() => props.onCopySql(sql())}>
              Copy to SQL editor
            </Button>
          )}
        </Show>
      </div>
      <Show when={props.sql} fallback={<p class="muted">{props.missing}</p>}>
        {(sql) => <pre class="sql-text">{sql()}</pre>}
      </Show>
    </section>
  );
}

export interface Fact {
  label: string;
  value: JSX.Element;
}

export function Facts(props: { facts: Fact[] }) {
  return (
    <dl class="facts">
      <For each={props.facts}>
        {(fact) => (
          <>
            <dt>{fact.label}</dt>
            <dd>{fact.value}</dd>
          </>
        )}
      </For>
    </dl>
  );
}

const code = (text: string) => <code class="code">{text}</code>;

const indexColumnColumns: Column<KeyColumn>[] = [
  { key: "name", header: "Column or expression", render: (_, column) => code(column.name ?? column.expression ?? "") },
  { key: "descending", header: "Order", nowrap: true, render: (_, column) => (column.descending ? "DESC" : "ASC") },
  { key: "collation", header: "Collation", nowrap: true, render: (_, column) => column.collation ?? "" },
];

export function IndexView(props: { index: IndexDetails; onCopySql: (sql: string) => void } & ObjectLinks) {
  const automatic = () => props.index.origin !== "c";
  return (
    <div class="details">
      <Facts
        facts={[
          { label: "Table", value: <ObjectLink name={props.index.table} onOpen={props.onOpenTable} /> },
          { label: "Unique", value: props.index.unique ? "Yes" : "No" },
          { label: "Created by", value: automatic() ? `${indexOrigins[props.index.origin]} (automatic)` : indexOrigins.c },
          { label: "Partial", value: props.index.where === null ? "No" : code(`WHERE ${props.index.where}`) },
        ]}
      />
      <section class="details__section">
        <h3>Columns</h3>
        <Table columns={indexColumnColumns} data={props.index.columns} aria-label="Columns" />
      </section>
      <CreateStatement sql={props.index.sql} missing="SQLite creates this index for the constraint, so it has no CREATE statement." onCopySql={props.onCopySql} />
    </div>
  );
}

export function TriggerView(props: { trigger: TriggerDetails; onCopySql: (sql: string) => void } & ObjectLinks) {
  return (
    <div class="details">
      <Facts
        facts={[
          {
            label: props.trigger.onView ? "View" : "Table",
            value: <ObjectLink name={props.trigger.table} onOpen={props.onOpenTable} />,
          },
          { label: "Timing", value: props.trigger.timing },
          { label: "Event", value: code(triggerEventText(props.trigger)) },
          { label: "When", value: props.trigger.when === null ? "Always" : code(props.trigger.when) },
        ]}
      />
      <section class="details__section">
        <h3>Body</h3>
        <pre class="sql-text">{props.trigger.body}</pre>
      </section>
      <CreateStatement sql={props.trigger.sql} missing="No CREATE statement is stored." onCopySql={props.onCopySql} />
    </div>
  );
}

const sizeText = (size: number | null) => (size === null ? "No file" : `${size.toLocaleString()} bytes (${formatBytes(size)})`);

export function DatabaseView(props: { properties: DatabaseProperties }) {
  const properties = () => props.properties;
  return (
    <div class="details">
      <Facts
        facts={[
          { label: "File size", value: sizeText(properties().fileSize) },
          ...(properties().walSize === null ? [] : [{ label: "WAL file size", value: sizeText(properties().walSize) }]),
          { label: "Page size", value: `${properties().pageSize.toLocaleString()} bytes` },
          { label: "Pages", value: properties().pageCount.toLocaleString() },
          { label: "Free pages", value: properties().freelistCount.toLocaleString() },
          { label: "Encoding", value: properties().encoding },
          { label: "Journal mode", value: properties().journalMode },
          { label: "Auto vacuum", value: properties().autoVacuum },
          { label: "User version", value: String(properties().userVersion) },
          { label: "Application ID", value: String(properties().applicationId) },
          { label: "Schema version", value: String(properties().schemaVersion) },
        ]}
      />
    </div>
  );
}
