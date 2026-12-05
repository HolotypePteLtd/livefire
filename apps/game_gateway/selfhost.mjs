import { createServer } from "node:http";
import { readFileSync } from "node:fs";
import { DatabaseSync } from "node:sqlite";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { resolve } from "node:path";
import { pathToFileURL } from "node:url";
import { ReleaseArchive } from "./archive.mjs";
import gateway, { GameRoom } from "./worker.mjs";
import { assetUpload } from "../site/lib/game-assets.mjs";
import { validDid } from "./identity.mjs";
import { publicFetch } from "./public-fetch.mjs";

function origin(value) {
  const url = new URL(value);
  if (url.protocol !== "https:" || url.href !== url.origin + "/")
    throw Error("Configure an HTTPS origin.");
  return url.origin;
}

export function createHost(settings, transport = publicFetch) {
  const gameOrigin = origin(settings.GAME_ORIGIN);
  const publisher = origin(settings.PUBLISHER_ORIGIN);
  if (gameOrigin === publisher)
    throw Error("Use a separate origin for uploaded games.");
  if (!validDid(settings.ASSET_DID))
    throw Error("Configure the asset account DID.");
  const db = new DatabaseSync(settings.GAME_DATA);
  db.exec(
    "PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS rooms(id TEXT PRIMARY KEY, value TEXT NOT NULL)",
  );
  db.exec("BEGIN IMMEDIATE");
  try {
    if (
      !db
        .prepare("SELECT name FROM sqlite_master WHERE name='asset_uploads'")
        .get()
    )
      db.exec(
        readFileSync(
          new URL(
            "../site/migrations/0003_asset_uploads.sql",
            import.meta.url,
          ),
          "utf8",
        ),
      );
    db.exec("COMMIT");
  } catch (err) {
    db.exec("ROLLBACK");
    db.close();
    throw err;
  }
  const database = {
    prepare(sql) {
      const stmt = db.prepare(sql);
      return {
        bind(...values) {
          return {
            run: () => ({ meta: stmt.run(...values) }),
            first: () => stmt.get(...values),
            all: () => ({ results: stmt.all(...values) }),
          };
        },
      };
    },
  };
  const playerAssets = new Map(["/player.js", "/player-frame.js"].map((path) => [
    path,
    readFileSync(new URL("./public" + path, import.meta.url)),
  ]));
  const rooms = {
    idFromName: (id) => id,
    get(id) {
      const read = () => {
        const row = db.prepare("SELECT value FROM rooms WHERE id=?").get(id);
        return row && JSON.parse(row.value);
      };
      return new GameRoom({
        storage: {
          get: read,
          async transaction(fn) {
            // GameRoom computes the next state from one snapshot. Perform its
            // compare-and-swap in one SQL statement, including across processes.
            for (;;) {
              const before = read();
              let next;
              const result = await fn({
                get: () => before,
                put: (_, value) => {
                  next = value;
                },
              });
              if (!next) return result;
              const changed = before
                ? db
                    .prepare(
                      "UPDATE rooms SET value=? WHERE id=? AND json_extract(value,'$.version')=?",
                    )
                    .run(JSON.stringify(next), id, before.version)
                : db
                    .prepare("INSERT OR IGNORE INTO rooms VALUES(?,?)")
                    .run(id, JSON.stringify(next));
              if (changed.changes) return result;
            }
          },
        },
      });
    },
  };
  const env = {
    ...settings,
    GAME_ARCHIVE: new ReleaseArchive(db),
    PUBLISHER_ORIGIN: publisher,
    PUBLIC_FETCH: transport,
    PUBLISHERS: database,
    ASSET_PDS_ORIGIN: origin(settings.ASSET_PDS_ORIGIN),
    ASSET_NODE_ORIGIN: origin(settings.ASSET_NODE_ORIGIN),
    GAME_ROOMS: rooms,
    PLAYER_ASSETS: {
      fetch: (request) =>
        new Response(request.method === "HEAD" ? null : playerAssets.get(new URL(request.url).pathname), {
          headers: {
            "Content-Type": "text/javascript",
            "X-Content-Type-Options": "nosniff",
          },
        }),
    },
  };
  const server = createServer(async (incoming, outgoing) => {
    try {
      if (!incoming.url.startsWith("/") || incoming.url.startsWith("//")) {
        outgoing.writeHead(400).end();
        return;
      }
      const url = new URL(gameOrigin + incoming.url);
      const init = { method: incoming.method, headers: incoming.headers };
      if (!["GET", "HEAD"].includes(init.method)) {
        init.body = Readable.toWeb(incoming);
        init.duplex = "half";
      }
      const req = new Request(url, init);
      const upload = /^\/api\/asset-uploads(?:\/([a-z0-9]+))?$/.exec(
        url.pathname,
      );
      const result = upload
        ? await assetUpload(req, env, upload[1] ? [upload[1]] : [])
        : await gateway.fetch(req, env);
      for (const [name, value] of result.headers)
        if (name !== "set-cookie") outgoing.setHeader(name, value);
      const cookies = result.headers.getSetCookie();
      if (cookies.length) outgoing.setHeader("set-cookie", cookies);
      outgoing.writeHead(result.status);
      if (result.body) await pipeline(Readable.fromWeb(result.body), outgoing);
      else outgoing.end();
    } catch {
      if (!outgoing.headersSent) outgoing.writeHead(502);
      outgoing.end();
    }
  });
  server.once("close", () => db.close());
  return server;
}
if (
  process.argv[1] &&
  pathToFileURL(resolve(process.argv[1])).href === import.meta.url
) {
  createHost(process.env).listen(
    Number(process.env.PORT ?? 8081),
    process.env.LISTEN_HOST ?? "127.0.0.1",
  );
}
