import { existsSync, readdirSync } from "node:fs";

const site = new URL("../dist/", import.meta.url);
const roots = new Set([
  "404.html",
  "_astro",
  "_headers",
  "_routes.json",
  "agents",
  "developers",
  "docs",
  "favicon.svg",
  "fonts",
  "index.html",
  "llms-full.txt",
  "llms.txt",
  "pagefind",
  "publish",
  "sitemap-0.xml",
  "sitemap-index.xml",
  "spec",
]);
for (const name of readdirSync(site)) {
  if (!roots.has(name))
    throw Error("Unexpected platform release entry: " + name);
}
for (const name of readdirSync(new URL("agents/", site))) {
  if (name !== "publish")
    throw Error("Platform release contains an unregistered tool: " + name);
}

const publisher = new URL("publish/", site);
if (existsSync(publisher)) {
  const files = new Set([
    "account.js",
    "editor.js",
    "index.html",
    "oauth-client.json",
    "oauth.mjs",
    "publisher.css",
    "publisher.dart.js",
    "worker-guide.md",
  ]);
  for (const file of readdirSync(publisher))
    if (!files.has(file)) throw Error("Unexpected file in publisher: " + file);
}
