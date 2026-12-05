import { createServer } from "node:http";
import { createReadStream } from "node:fs";
import { readFile, stat } from "node:fs/promises";
import { extname, resolve, sep } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { fileURLToPath, pathToFileURL } from "node:url";

import { publicFetch } from "../game_gateway/public-fetch.mjs";
import { onRequest as games } from "./functions/api/games/[[path]].js";
import { handleAuth } from "./lib/publisher-auth.mjs";
import { handleHandoff } from "./lib/agent-handoff.mjs";
import { directoryPage } from "./lib/federated-directory.mjs";
import { renderDirectory } from "./lib/game-directory.mjs";
import { openSiteDatabase } from "./lib/sqlite-bindings.mjs";

const types = {
  ".html": "text/html; charset=utf-8", ".css": "text/css", ".js": "text/javascript",
  ".mjs": "text/javascript", ".json": "application/json", ".svg": "image/svg+xml",
  ".png": "image/png", ".webp": "image/webp", ".jpg": "image/jpeg",
  ".woff2": "font/woff2", ".txt": "text/plain; charset=utf-8",
  ".md": "text/plain; charset=utf-8", ".xml": "application/xml",
  ".wasm": "application/wasm", ".zip": "application/zip",
};
const headers = {
  "Content-Security-Policy": "frame-ancestors 'self'",
  "X-Frame-Options": "SAMEORIGIN",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "strict-origin-when-cross-origin",
};

export function createSiteHost(settings, transport = publicFetch) {
  const site = new URL(settings.PUBLISHER_ORIGIN);
  if (site.protocol !== "https:" || site.href !== site.origin + "/")
    throw Error("Set PUBLISHER_ORIGIN to an HTTPS origin.");
  const root = resolve(settings.SITE_DIST ?? fileURLToPath(new URL("./dist/", import.meta.url)));
  const env = {
    ...settings,
    PUBLIC_FETCH: transport,
    PUBLISHERS: openSiteDatabase(settings.SITE_DATA),
  };

  async function route(request, url) {
    const path = url.pathname;
    const directory = /^\/api\/games(?:\/(.*))?$/.exec(path);
    if (directory)
      return games({ request, env, params: { path: directory[1]?.split("/") } });
    const account = /^\/api\/publisher\/([a-z-]+)$/.exec(path);
    if (account) return handleAuth(request, env, account[1]);
    const agent = /^\/api\/agent-auth\/([a-z]+)$/.exec(path);
    if (agent) return handleHandoff(request, agent[1], env.PUBLISHERS);
    if (!["GET", "HEAD"].includes(request.method))
      return new Response(null, { status: 405 });
    const filename = resolve(root, "." + decodeURIComponent(path));
    if (filename !== root && !filename.startsWith(root + sep))
      return new Response(null, { status: 404 });
    if (path === "/" && request.method === "GET") {
      const [page, content] = await Promise.all([
        readFile(resolve(root, "index.html"), "utf8"),
        renderDirectory(url, (api) => directoryPage(env.PUBLISHERS, api.searchParams, env)),
      ]);
      return new Response(page.replace(
        /<div data-directory>.*?<\/div>/s,
        () => '<div data-directory data-rendered="true">' + content + "</div>",
      ), { headers: { "Content-Type": types[".html"], "Cache-Control": "no-store" } });
    }
    let file = filename;
    if ((await stat(file).catch(() => null))?.isDirectory())
      file = resolve(file, "index.html");
    const info = await stat(file).catch(() => null);
    if (!info?.isFile()) {
      const page = await readFile(resolve(root, "404.html")).catch(() => null);
      return new Response(request.method === "HEAD" ? null : page, {
        status: 404, headers: { "Content-Type": types[".html"] },
      });
    }
    return new Response(request.method === "HEAD" ? null : Readable.toWeb(createReadStream(file)), {
      headers: { "Content-Type": types[extname(file)] ?? "application/octet-stream", "Content-Length": info.size },
    });
  }

  const server = createServer(async (incoming, outgoing) => {
    try {
      if (!incoming.url.startsWith("/") || incoming.url.startsWith("//"))
        return outgoing.writeHead(400).end();
      const url = new URL(site.origin + incoming.url);
      const { method } = incoming;
      const request = new Request(url, {
        method, headers: incoming.headers,
        ...(["GET", "HEAD"].includes(method) ? {} : { body: Readable.toWeb(incoming), duplex: "half" }),
      });
      const response = await route(request, url);
      for (const [key, value] of Object.entries(headers)) outgoing.setHeader(key, value);
      for (const [key, value] of response.headers)
        if (key !== "set-cookie") outgoing.setHeader(key, value);
      const cookies = response.headers.getSetCookie();
      if (cookies.length) outgoing.setHeader("Set-Cookie", cookies);
      outgoing.writeHead(response.status);
      if (response.body) await pipeline(Readable.fromWeb(response.body), outgoing);
      else outgoing.end();
    } catch {
      if (!outgoing.headersSent) outgoing.writeHead(503);
      outgoing.end();
    }
  });
  server.once("close", () => env.PUBLISHERS.close());
  return server;
}

if (process.argv[1] && pathToFileURL(resolve(process.argv[1])).href === import.meta.url)
  createSiteHost(process.env).listen(Number(process.env.PORT ?? 8082), process.env.LISTEN_HOST ?? "127.0.0.1");
