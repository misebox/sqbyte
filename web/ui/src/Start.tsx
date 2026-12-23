import { createSignal, Match, onSettled, Show, Switch } from "solid-js";
import { api, MissingDatabase } from "./api";
import { App } from "./App";
import { Alert, Button, Spinner } from "./components/ui";

type State =
  | { kind: "checking" }
  | { kind: "missing"; path: string; problem: string | null }
  | { kind: "cancelled" }
  | { kind: "open"; notice: string };

/** Opens the app, or first asks whether to create the database file when it does not exist. */
export function Start() {
  const [state, setState] = createSignal<State>({ kind: "checking" });
  const [isCreating, setIsCreating] = createSignal(false);
  const [error, setError] = createSignal("");

  async function check() {
    setError("");
    try {
      await api.info();
      setState({ kind: "open", notice: "" });
    } catch (reason) {
      // Any other failure is shown by the app itself.
      if (reason instanceof MissingDatabase) setState({ kind: "missing", path: reason.path, problem: reason.problem });
      else setState({ kind: "open", notice: "" });
    }
  }

  async function create(path: string) {
    setIsCreating(true);
    setError("");
    try {
      const { opened } = await api.create();
      setState({ kind: "open", notice: opened === "existed" ? `Another program created ${path} meanwhile. It was opened as is.` : "" });
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : String(reason));
    } finally {
      setIsCreating(false);
    }
  }

  onSettled(() => {
    void check();
  });

  const missingState = () => {
    const current = state();
    return current.kind === "missing" ? current : undefined;
  };
  const openState = () => {
    const current = state();
    return current.kind === "open" ? current : undefined;
  };

  return (
    <Switch>
      <Match when={state().kind === "checking"}>
        <div class="centered">
          <Spinner />
        </div>
      </Match>
      <Match when={missingState()}>
        {(missing) => (
          <main class="start">
            <h1 class="start__title">Create a new database?</h1>
            <p>This file does not exist:</p>
            <code class="start__path">{missing().path}</code>
            <Show
              when={missing().problem}
              fallback={
                <>
                  <p class="muted">Create makes an empty database at this path and opens it. Nothing is written until then.</p>
                  <Show when={error()}>
                    <Alert variant="danger">{error()}</Alert>
                  </Show>
                  <div class="start__actions">
                    <Button variant="primary" loading={isCreating()} onClick={() => void create(missing().path)}>
                      Create
                    </Button>
                    <Button variant="ghost" disabled={isCreating()} onClick={() => setState({ kind: "cancelled" })}>
                      Cancel
                    </Button>
                  </div>
                </>
              }
            >
              {(problem) => (
                <>
                  <Alert variant="danger">{problem()} The file cannot be created here. Start sqbyte-web with another path.</Alert>
                  <div class="start__actions">
                    <Button variant="ghost" onClick={() => void check()}>
                      Check again
                    </Button>
                  </div>
                </>
              )}
            </Show>
          </main>
        )}
      </Match>
      <Match when={state().kind === "cancelled"}>
        <main class="start">
          <h1 class="start__title">Nothing was created</h1>
          <p class="muted">You can close this tab and stop sqbyte-web.</p>
          <div class="start__actions">
            <Button variant="ghost" onClick={() => void check()}>
              Back
            </Button>
          </div>
        </main>
      </Match>
      <Match when={openState()}>{(open) => <App notice={open().notice} />}</Match>
    </Switch>
  );
}
