import { createMemo, createSignal, For } from "solid-js";
import { Dialog, DialogBody, Kbd } from "./components/ui";

export interface Command {
  label: string;
  /** A group shown beside the label, such as "Table". */
  group: string;
  shortcut?: string;
  run: () => void;
}

/** Whether every character of query appears in text in order, ignoring case. */
function matches(text: string, query: string): boolean {
  let at = 0;
  const lower = text.toLowerCase();
  for (const character of query.toLowerCase()) {
    at = lower.indexOf(character, at);
    if (at < 0) return false;
    at++;
  }
  return true;
}

/** Lists commands; typing filters them, the arrow keys move, Enter runs. */
export function CommandPalette(props: { open: boolean; onClose: () => void; commands: Command[] }) {
  const [query, setQuery] = createSignal("");
  const [index, setIndex] = createSignal(0);
  let list: HTMLUListElement | undefined;

  const found = createMemo(() => {
    const text = query().trim();
    return text === "" ? props.commands : props.commands.filter((command) => matches(`${command.group} ${command.label}`, text));
  });

  function choose(command: Command | undefined) {
    if (!command) return;
    props.onClose();
    command.run();
  }

  function move(by: number) {
    const count = found().length;
    if (count === 0) return;
    const next = (index() + by + count) % count;
    setIndex(next);
    list?.children[next]?.scrollIntoView({ block: "nearest" });
  }

  function handleKeyDown(event: KeyboardEvent) {
    if (event.key === "ArrowDown") move(1);
    else if (event.key === "ArrowUp") move(-1);
    else if (event.key === "Enter") choose(found()[index()]);
    else return;
    event.preventDefault();
  }

  return (
    <Dialog open={props.open} onClose={props.onClose} size="md" class="palette">
      <DialogBody>
        <input
          class="text-input palette__input"
          ref={(input) =>
            queueMicrotask(() => {
              setQuery("");
              setIndex(0);
              input.focus();
            })
          }
          value={query()}
          onInput={(event) => {
            setQuery(event.currentTarget.value);
            setIndex(0);
          }}
          onKeyDown={handleKeyDown}
          placeholder="Type a command or a table name"
          spellcheck={false}
          role="combobox"
          aria-expanded="true"
          aria-controls="palette-list"
          aria-activedescendant={found().length > 0 ? `palette-${index()}` : undefined}
          aria-label="Command"
        />
        <ul class="palette__list" id="palette-list" role="listbox" ref={list}>
          <For each={found()} fallback={<li class="muted palette__empty">No command matches.</li>}>
            {(command, position) => (
              <li
                id={`palette-${position()}`}
                role="option"
                aria-selected={position() === index() ? "true" : "false"}
                class={["palette__item", { "palette__item--active": position() === index() }]}
                onMouseMove={() => setIndex(position())}
                onClick={() => choose(command)}
              >
                <span class="palette__group">{command.group}</span>
                <span class="palette__label">{command.label}</span>
                {command.shortcut && <Kbd>{command.shortcut}</Kbd>}
              </li>
            )}
          </For>
        </ul>
      </DialogBody>
    </Dialog>
  );
}
