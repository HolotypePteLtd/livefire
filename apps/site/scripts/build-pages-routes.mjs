// Let Pages serve current static files directly. Unknown paths go through the
// Functions router so withdrawn files cannot be served from an old edge cache.
import { readdirSync, writeFileSync } from "node:fs";
const dist = new URL("../dist/", import.meta.url);
const exclude = ["/index.html"];
function files(dir, prefix) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = prefix + entry.name;
    if (entry.isDirectory()) files(new URL(entry.name + "/", dir), path + "/");
    else if (entry.name === "index.html") {
      if (prefix !== "/") exclude.push(prefix.slice(0, -1), prefix, path);
    } else if (!entry.name.startsWith("_") && !path.endsWith(".html")) exclude.push(path);
  }
}
for (const entry of readdirSync(dist, { withFileTypes: true })) {
  if (entry.name === "index.html" || entry.name.startsWith("_") && entry.name !== "_astro") continue;
  if (entry.isDirectory() && ["docs","_astro","pagefind","fonts","spec"].includes(entry.name)) {
    exclude.push("/" + entry.name + "/*");
    if (entry.name === "docs") exclude.push("/docs");
  } else if (entry.isDirectory()) files(new URL(entry.name + "/", dist), "/" + entry.name + "/");
  else exclude.push("/" + entry.name);
}
if (exclude.length >= 100) throw Error("Static route inventory exceeds the Pages route limit.");
writeFileSync(new URL("_routes.json",dist), JSON.stringify({version:1,include:["/*"],exclude},null,2)+"\n");
