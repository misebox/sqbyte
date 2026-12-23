import { readFile } from "node:fs/promises";
import solid from "@solidjs/vite-plugin";
import { defineConfig, type Plugin } from "vite";

// sqbyte-web serves only index.html, behind its token, so the script and the
// CSS are written into that one file.
function inlineIntoHtml(): Plugin {
  return {
    name: "inline-into-html",
    enforce: "post",
    generateBundle(_, bundle) {
      const page = bundle["index.html"];
      if (page?.type !== "asset" || typeof page.source !== "string") throw new Error("index.html is missing");
      let html = page.source;
      for (const [fileName, file] of Object.entries(bundle)) {
        if (fileName === "index.html") continue;
        if (file.type === "chunk") {
          if (file.code.includes("</script")) throw new Error(`${fileName} contains </script`);
          html = replaceTag(html, "script", fileName, `<script type="module">${file.code}</script>`);
        } else if (fileName.endsWith(".css") && typeof file.source === "string") {
          html = replaceTag(html, "link", fileName, `<style>${file.source}</style>`);
        } else {
          throw new Error(`${fileName} cannot be inlined`);
        }
        delete bundle[fileName];
      }
      page.source = html;
    },
  };
}

// `import text from "file?base64"` gives the file's bytes in base64, so that a WASM can be written into the page.
function base64Import(): Plugin {
  const suffix = "?base64";
  return {
    name: "base64-import",
    enforce: "pre",
    async load(id) {
      if (!id.endsWith(suffix)) return;
      const bytes = await readFile(id.slice(0, -suffix.length));
      return `export default ${JSON.stringify(bytes.toString("base64"))};`;
    },
  };
}

// rusterd's init falls back to fetching rusterd_bg.wasm beside the script, and Vite would emit that file.
// The page passes the bytes to init, so the fallback is removed.
function dropRusterdWasmUrl(): Plugin {
  const fallback = "new URL('rusterd_bg.wasm', import.meta.url)";
  return {
    name: "drop-rusterd-wasm-url",
    enforce: "pre",
    transform(code, id) {
      if (!id.endsWith("/rusterd/rusterd.js")) return;
      if (!code.includes(fallback)) throw new Error(`rusterd.js no longer contains ${fallback}`);
      return code.replace(fallback, "undefined");
    },
  };
}

function replaceTag(html: string, tag: "script" | "link", fileName: string, replacement: string): string {
  const start = html.search(new RegExp(`<${tag}[^>]*"/${fileName.replaceAll(".", "\\.")}"`));
  if (start < 0) throw new Error(`no <${tag}> for ${fileName}`);
  const closing = tag === "script" ? "</script>" : ">";
  const end = html.indexOf(closing, start) + closing.length;
  return html.slice(0, start) + replacement + html.slice(end);
}

export default defineConfig({
  plugins: [base64Import(), dropRusterdWasmUrl(), solid(), inlineIntoHtml()],
  build: { modulePreload: false },
  server: {
    host: "127.0.0.1",
    // Start sqbyte-web, then open the dev server with ?token=... from its URL.
    proxy: { "/api": { target: process.env.SQBYTE_WEB ?? "http://127.0.0.1:8080", changeOrigin: true } },
  },
});
