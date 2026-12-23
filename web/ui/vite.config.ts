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

function replaceTag(html: string, tag: "script" | "link", fileName: string, replacement: string): string {
  const start = html.search(new RegExp(`<${tag}[^>]*"/${fileName.replaceAll(".", "\\.")}"`));
  if (start < 0) throw new Error(`no <${tag}> for ${fileName}`);
  const closing = tag === "script" ? "</script>" : ">";
  const end = html.indexOf(closing, start) + closing.length;
  return html.slice(0, start) + replacement + html.slice(end);
}

export default defineConfig({
  plugins: [solid(), inlineIntoHtml()],
  build: { modulePreload: false },
  server: {
    host: "127.0.0.1",
    // Start sqbyte-web, then open the dev server with ?token=... from its URL.
    proxy: { "/api": { target: process.env.SQBYTE_WEB ?? "http://127.0.0.1:8080", changeOrigin: true } },
  },
});
