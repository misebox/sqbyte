import { createEffect, createSignal, For, Show } from "solid-js";
import { complete, tokenize, type Suggestion } from "./sql";

export interface CodeInputProps {
  value: string;
  onChange: (value: string) => void;
  /** Tables and their columns, for completion. */
  tables: { name: string; columns: string[] }[];
  /** An index in value to mark as the place of an error. */
  errorAt: number | undefined;
  /** Cmd/Ctrl+Enter runs the statement under the cursor; with Shift it runs everything. */
  onRun: (all: boolean) => void;
  textareaRef: (textarea: HTMLTextAreaElement) => void;
}

type Open = { from: number; suggestions: Suggestion[]; index: number; left: number; top: number };

/** A function name: an identifier followed by "(". */
function isCall(value: string, end: number): boolean {
  return /^\s*\(/.test(value.slice(end, end + 32));
}

/**
 * A textarea with a highlighted copy of its text drawn behind it. The textarea's own text is
 * transparent, so the browser still handles typing, selection, undo and IME input.
 */
export function CodeInput(props: CodeInputProps) {
  const [open, setOpen] = createSignal<Open>();
  let textarea: HTMLTextAreaElement | undefined;
  let highlight: HTMLPreElement | undefined;
  let wrapper: HTMLDivElement | undefined;
  /** Set while a suggestion is inserted, so that the insertion does not open the list again. */
  let isAccepting = false;

  function render(value: string, errorAt: number | undefined) {
    if (!highlight) return;
    const nodes: Node[] = [];
    let isMarked = errorAt === undefined;
    const mark = () => {
      const point = document.createElement("span");
      point.className = "tok-error-point";
      nodes.push(point);
      isMarked = true;
    };
    for (const token of tokenize(value)) {
      const text = value.slice(token.start, token.end);
      if (!isMarked && errorAt !== undefined && errorAt < token.end && (token.kind === "space" || errorAt < token.start)) {
        // The error is between tokens: mark the point itself
        const split = Math.max(0, errorAt - token.start);
        nodes.push(document.createTextNode(text.slice(0, split)));
        mark();
        nodes.push(document.createTextNode(text.slice(split)));
        continue;
      }
      if (token.kind === "space") {
        nodes.push(document.createTextNode(text));
        continue;
      }
      const span = document.createElement("span");
      const kind = token.kind === "identifier" && isCall(value, token.end) ? "function" : token.kind;
      span.className = `tok tok--${kind}`;
      if (!isMarked && errorAt !== undefined && errorAt >= token.start && errorAt < token.end) {
        span.classList.add("tok--error");
        isMarked = true;
      }
      span.textContent = text;
      nodes.push(span);
    }
    if (!isMarked) mark();
    // A final newline in a textarea makes an empty last line; the copy needs text there to have the same height
    nodes.push(document.createTextNode("\n\n"));
    highlight.replaceChildren(...nodes);
  }

  createEffect(
    () => [props.value, props.errorAt] as const,
    ([value, errorAt]) => render(value, errorAt),
  );

  function syncScroll() {
    if (!textarea || !highlight) return;
    highlight.scrollTop = textarea.scrollTop;
    highlight.scrollLeft = textarea.scrollLeft;
  }

  /** Where the character at index is drawn, relative to the wrapper. */
  function pointAt(index: number): { left: number; top: number } | undefined {
    if (!highlight || !wrapper) return undefined;
    const walker = document.createTreeWalker(highlight, NodeFilter.SHOW_TEXT);
    let rest = index;
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      const length = node.textContent?.length ?? 0;
      if (rest > length) {
        rest -= length;
        continue;
      }
      const range = document.createRange();
      range.setStart(node, rest);
      range.collapse(true);
      const rect = range.getClientRects()[0] ?? range.getBoundingClientRect();
      const base = wrapper.getBoundingClientRect();
      return { left: rect.left - base.left, top: rect.bottom - base.top };
    }
    return undefined;
  }

  function updateCompletion(force: boolean) {
    if (!textarea || textarea.selectionStart !== textarea.selectionEnd) return setOpen(undefined);
    const found = complete(textarea.value, textarea.selectionStart, props.tables, force);
    const point = found ? pointAt(found.from) : undefined;
    if (!found || !point) return setOpen(undefined);
    setOpen({ ...found, index: 0, ...point });
  }

  function accept(suggestion: Suggestion) {
    const current = open();
    if (!textarea || !current) return;
    setOpen(undefined);
    textarea.focus();
    textarea.setSelectionRange(current.from, textarea.selectionStart);
    isAccepting = true;
    // insertText keeps the browser's undo history; setRangeText is the fallback
    if (!document.execCommand("insertText", false, suggestion.insert)) {
      textarea.setRangeText(suggestion.insert, current.from, textarea.selectionEnd, "end");
      props.onChange(textarea.value);
    }
    isAccepting = false;
  }

  function handleKeyDown(event: KeyboardEvent) {
    const current = open();
    if (current) {
      const count = current.suggestions.length;
      if (event.key === "ArrowDown" || event.key === "ArrowUp") {
        const by = event.key === "ArrowDown" ? 1 : -1;
        setOpen({ ...current, index: (current.index + by + count) % count });
      } else if (event.key === "Enter" || event.key === "Tab") {
        const suggestion = current.suggestions[current.index];
        if (suggestion) accept(suggestion);
      } else if (event.key === "Escape") {
        setOpen(undefined);
      } else return;
      event.preventDefault();
      event.stopPropagation();
      return;
    }
    if (event.key === "Enter" && (event.metaKey || event.ctrlKey)) {
      event.preventDefault();
      props.onRun(event.shiftKey);
    } else if (event.key === " " && event.ctrlKey) {
      event.preventDefault();
      updateCompletion(true);
    }
  }

  function handleInput(event: InputEvent & { currentTarget: HTMLTextAreaElement }) {
    props.onChange(event.currentTarget.value);
    if (isAccepting) return;
    const typed = event.inputType === "insertText" && event.data !== null && /[\w.$\u0080-\uffff]$/.test(event.data);
    if (typed || (open() && event.inputType.startsWith("delete"))) updateCompletion(false);
    else setOpen(undefined);
  }

  return (
    <div class="code-input" ref={wrapper}>
      <pre class="code-input__highlight" ref={highlight} aria-hidden="true" />
      <textarea
        class="code-input__text"
        ref={(element) => {
          textarea = element;
          props.textareaRef(element);
        }}
        value={props.value}
        onInput={handleInput}
        onKeyDown={handleKeyDown}
        onScroll={syncScroll}
        onBlur={() => setOpen(undefined)}
        onClick={() => setOpen(undefined)}
        placeholder="SELECT * FROM ..."
        spellcheck={false}
        autocapitalize="off"
        autocomplete="off"
        wrap="off"
        aria-label="SQL"
        aria-autocomplete="list"
      />
      <Show when={open()}>
        {(current) => (
          <ul class="completion" role="listbox" style={{ left: `${current().left}px`, top: `${current().top}px` }}>
            <For each={current().suggestions}>
              {(suggestion, index) => (
                <li
                  role="option"
                  aria-selected={index() === current().index ? "true" : "false"}
                  class={["completion__item", { "completion__item--active": index() === current().index }]}
                  onMouseDown={(event) => {
                    event.preventDefault();
                    accept(suggestion);
                  }}
                >
                  <span class={`completion__label tok--${suggestion.kind === "keyword" ? "keyword" : "identifier"}`}>{suggestion.label}</span>
                  <span class="completion__detail">{suggestion.kind === "keyword" ? "keyword" : suggestion.detail}</span>
                </li>
              )}
            </For>
          </ul>
        )}
      </Show>
    </div>
  );
}
