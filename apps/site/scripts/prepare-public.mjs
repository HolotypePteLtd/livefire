// Keep old local demo builds and developer uploads outside platform releases.
import { cpSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";

const output = new URL("../.astro/platform-public/", import.meta.url);
const source = new URL("../public/", import.meta.url);
rmSync(output, { recursive: true, force: true });
mkdirSync(output, { recursive: true });
for (const entry of [
  "_headers",
  "agents/publish",
  "favicon.svg",
  "fonts",
  "llms.txt",
  "llms-full.txt",
  "spec",
]) {
  cpSync(new URL(entry, source), new URL(entry, output), { recursive: true });
}

const guide = new URL("agents/publish/instructions.txt", output);
const publisher = process.env.PUBLISHER_ORIGIN ?? "https://publish.example.com";
writeFileSync(guide, readFileSync(guide, "utf8").replaceAll("https://publish.example.com", new URL(publisher).origin));
