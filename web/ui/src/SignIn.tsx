import { createSignal, Show } from "solid-js";
import { session } from "./api";
import { Alert, Button } from "./components/ui";

/** Asks for the password given to sqbyte-web, when it was started with --host. */
export function SignIn(props: { onSignedIn: () => void }) {
  const [password, setPassword] = createSignal("");
  const [isSigningIn, setIsSigningIn] = createSignal(false);
  const [error, setError] = createSignal("");

  async function signIn(event: SubmitEvent) {
    event.preventDefault();
    setIsSigningIn(true);
    setError("");
    try {
      await session.signIn(password());
      setPassword("");
      props.onSignedIn();
    } catch (reason) {
      setError(reason instanceof Error ? reason.message : String(reason));
    } finally {
      setIsSigningIn(false);
    }
  }

  return (
    <main class="start">
      <h1 class="start__title">Sign in to sqbyte-web</h1>
      <form class="sign-in" onSubmit={(event) => void signIn(event)}>
        <label class="sign-in__field">
          <span>Password</span>
          <input
            class="text-input"
            type="password"
            autocomplete="current-password"
            autofocus
            required
            value={password()}
            onInput={(event) => setPassword(event.currentTarget.value)}
          />
        </label>
        <Show when={error()}>
          <Alert variant="danger">{error()}</Alert>
        </Show>
        <div class="start__actions">
          <Button type="submit" variant="primary" loading={isSigningIn()}>
            Sign in
          </Button>
        </div>
      </form>
    </main>
  );
}
