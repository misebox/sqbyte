import { createEffect, createMemo, createSignal, For, Show } from "solid-js";
import { TextFieldInput } from "./components/ui";
import { ChevronIcon } from "./icons";

export interface SideItem {
  name: string;
  /** A short note shown after the name, such as the number of columns. */
  detail: string;
  unsaved: boolean;
}

export interface SideSection {
  id: string;
  label: string;
  items: SideItem[];
  /** Starts folded. */
  folded?: boolean;
}

export interface SideMenuProps {
  sections: SideSection[];
  /** The item shown as picked. */
  current: { section: string; name: string } | undefined;
  onPick: (section: string, name: string) => void;
  /** Hands over the filter field, so that "/" can move to it. */
  onFilterRef: (input: HTMLInputElement) => void;
}

const optionId = (section: string, name: string) => `side-${section}-${encodeURIComponent(name)}`;

/** What the database holds, by kind. The filter field narrows every section; the arrow keys and Enter pick from it. */
export function SideMenu(props: SideMenuProps) {
  const [filter, setFilter] = createSignal("");
  const [collapsed, setCollapsed] = createSignal<ReadonlySet<string>>(
    new Set(props.sections.filter((section) => section.folded).map((section) => section.id)),
  );
  const isCurrent = (section: string, name: string) => props.current?.section === section && props.current.name === name;
  /** The item the arrow keys are on, as an index into reachable(); -1 when none. */
  const [cursor, setCursor] = createSignal(-1);

  const query = () => filter().trim().toLowerCase();
  const shown = createMemo(() =>
    props.sections.map((section) => ({
      ...section,
      items: query() === "" ? section.items : section.items.filter((item) => item.name.toLowerCase().includes(query())),
    })),
  );
  // A filter shows its matches in every section, collapsed or not.
  const isOpen = (id: string) => query() !== "" || !collapsed().has(id);
  const reachable = createMemo(() =>
    shown().flatMap((section) => (isOpen(section.id) ? section.items.map((item) => ({ section: section.id, item })) : [])),
  );
  const cursorEntry = () => reachable()[cursor()];
  const cursorId = () => {
    const entry = cursorEntry();
    return entry === undefined ? undefined : optionId(entry.section, entry.item.name);
  };

  createEffect(cursorId, (id) => {
    if (id !== undefined) document.getElementById(id)?.scrollIntoView({ block: "nearest" });
  });

  function toggle(id: string) {
    setCollapsed((known) => {
      const next = new Set(known);
      if (!next.delete(id)) next.add(id);
      return next;
    });
  }

  function handleInput(text: string) {
    setFilter(text);
    setCursor(text.trim() === "" ? -1 : 0);
  }

  function handleKeyDown(event: KeyboardEvent) {
    const count = reachable().length;
    const entry = cursorEntry();
    if (event.key === "ArrowDown" && count > 0) setCursor((at) => Math.min(count - 1, at + 1));
    else if (event.key === "ArrowUp" && count > 0) setCursor((at) => Math.max(0, at - 1));
    else if (event.key === "Enter" && entry !== undefined) props.onPick(entry.section, entry.item.name);
    else if (event.key === "Escape" && filter() !== "") handleInput("");
    else return;
    event.preventDefault();
  }

  return (
    <div class="side">
      <div class="side__filter">
        <TextFieldInput
          ref={props.onFilterRef}
          size="sm"
          type="search"
          value={filter()}
          onInput={handleInput}
          onKeyDown={handleKeyDown}
          placeholder="Filter"
          aria-label="Filter by name (/)"
          role="combobox"
          aria-expanded="true"
          aria-controls={props.sections.map((section) => `side-list-${section.id}`).join(" ")}
          aria-activedescendant={cursorId()}
          spellcheck={false}
          autocomplete="off"
        />
      </div>
      <div class="side__sections">
        <For each={shown()}>
          {(section) => (
            <section class="side__section">
              <button
                type="button"
                class="side__heading"
                aria-expanded={isOpen(section.id) ? "true" : "false"}
                aria-controls={`side-list-${section.id}`}
                disabled={query() !== ""}
                onClick={() => toggle(section.id)}
              >
                <span class={["side__chevron", { "side__chevron--open": isOpen(section.id) }]}>
                  <ChevronIcon />
                </span>
                <span class="side__label">{section.label}</span>
                <span class="side__count">{section.items.length}</span>
              </button>
              <div class={["side__fold", { "side__fold--closed": !isOpen(section.id) }]}>
                <ul class="side__list" id={`side-list-${section.id}`} role="listbox" aria-label={section.label}>
                  <For each={section.items}>
                    {(item) => (
                      <li
                        id={optionId(section.id, item.name)}
                        role="option"
                        aria-selected={isCurrent(section.id, item.name) ? "true" : "false"}
                        class={[
                          "side__item",
                          {
                            "side__item--current": isCurrent(section.id, item.name),
                            "side__item--cursor": optionId(section.id, item.name) === cursorId(),
                          },
                        ]}
                        title={`${item.name} (${item.detail})`}
                        onClick={() => props.onPick(section.id, item.name)}
                      >
                        <span class="side__name">{item.name}</span>
                        <Show when={item.unsaved}>
                          <span class="side__unsaved" title="Unsaved changes" aria-label="Unsaved changes">
                            ●
                          </span>
                        </Show>
                        <span class="side__detail">{item.detail}</span>
                      </li>
                    )}
                  </For>
                </ul>
              </div>
            </section>
          )}
        </For>
        <Show when={query() !== "" && reachable().length === 0}>
          <p class="side__note">Nothing matches “{filter().trim()}”.</p>
        </Show>
      </div>
    </div>
  );
}
