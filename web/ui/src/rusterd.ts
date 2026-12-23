import init, { erdToSvg, type DrawOptions } from "rusterd";
// The page is one file behind the token, so the WASM is written into it.
import wasmBase64 from "rusterd/rusterd_bg.wasm?base64";

export type Detail = "tables" | "pk" | "pk_fk" | "all";

let loading: Promise<unknown> | undefined;

function decodeBase64(base64: string): Uint8Array<ArrayBuffer> {
  const text = atob(base64);
  const bytes = new Uint8Array(text.length);
  for (let i = 0; i < text.length; i++) bytes[i] = text.charCodeAt(i);
  return bytes;
}

/** Compiles the WASM the first time it is called. */
export function loadRusterd(): Promise<unknown> {
  loading ??= init({ module_or_path: decodeBase64(wasmBase64) });
  return loading;
}

/** rusterd throws its complaint as a string. */
export function drawErd(source: string, options: DrawOptions): { svg: string } | { error: string } {
  try {
    return { svg: erdToSvg(source, options) };
  } catch (message) {
    return { error: String(message) };
  }
}
