import assert from "node:assert/strict";
import { spawn, execFileSync } from "node:child_process";
import { once } from "node:events";
import { createRequire } from "node:module";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:https";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Readable } from "node:stream";
import { pipeline } from "node:stream/promises";
import { fileURLToPath } from "node:url";
import gateway from "../../game_gateway/worker.mjs";
import {
  catalog,
  collection,
  fileCid,
  gameURL,
  manifestKey,
} from "../../game_gateway/build/release_rules.mjs";

const { chromium } = createRequire(import.meta.url)("playwright");
const temporary = await mkdtemp(join(tmpdir(), "livefire-room-test-"));
const cwd = fileURLToPath(new URL("..", import.meta.url));
const token = "t".repeat(40);
const native = globalThis.fetch;
let server, runtime, browser;
try {
  const wasmPath = process.argv[2];
  const module = wasmPath
    ? await readFile(wasmPath)
    : Buffer.from(
        execFileSync(
          process.env.RUNTIME_PYTHON || "python3",
          [
            "-c",
            "from test_simulation import COUNTER; from wasmtime import wat2wasm; import sys; sys.stdout.buffer.write(wat2wasm(COUNTER))",
          ],
          { cwd },
        ),
      );
  const keyPath = join(temporary, "key.pem"),
    certPath = join(temporary, "cert.pem");
  execFileSync(
    "openssl",
    [
      "req",
      "-x509",
      "-newkey",
      "rsa:2048",
      "-nodes",
      "-keyout",
      keyPath,
      "-out",
      certPath,
      "-days",
      "1",
      "-subj",
      "/CN=localhost",
    ],
    { stdio: "ignore" },
  );
  runtime = spawn(
    process.env.RUNTIME_PYTHON || "python3",
    [
      "-m",
      "gunicorn",
      "--no-control-socket",
      "--bind",
      "127.0.0.1:0",
      "--workers",
      "1",
      "--threads",
      "40",
      "--graceful-timeout",
      "2",
      "room_server:application",
    ],
    {
      cwd,
      env: { ...process.env, WORKER_EXECUTOR_TOKEN: token },
      stdio: ["ignore", "ignore", "pipe"],
    },
  );
  const port = await new Promise((resolve, reject) => {
    let lines = "";
    runtime.stderr.on("data", (bytes) => {
      lines += bytes;
      const match = /Listening at: http:\/\/127\.0\.0\.1:(\d+)/.exec(lines);
      if (match) resolve(match[1]);
    });
    runtime.on("exit", () => reject(Error(lines)));
    runtime.on("error", reject);
  });
  const did = "did:web:studio.example.com",
    key = "al5sejmco4lf3";
  const html = Buffer.from(
    "<!doctype html><title>Room fixture</title><p>Room fixture</p>",
  );
  const files = [],
    blobs = new Map();
  for (const [path, bytes, mimeType] of [
    ["index.html", html, "text/html"],
    ["room.wasm", module, "application/wasm"],
  ]) {
    const cid = await fileCid(bytes);
    files.push({
      path,
      blob: {
        $type: "blob",
        mimeType,
        size: bytes.length,
        ref: { $link: cid },
      },
    });
    blobs.set(cid, bytes);
  }
  const release = {
    $type: collection,
    entry: "index.html",
    worker: {
      abi: 1,
      module: "room.wasm",
      operations: {},
      room: {
        callers: ["player"],
        capacity: 2,
        tickHz: 20,
      },
    },
    services: ["room-worker", "worker"],
    files,
  };
  const releaseKey = await manifestKey(release);
  const releaseCid =
    "bafyreic3rhyxb4pi5blapt37o4s5iefcyoqpe7g6qiulbzdmrvt5rumzua";
  const releaseUri = "at://" + did + "/" + collection + "/" + releaseKey;
  const players = new Map();
  globalThis.fetch = async (url, init) => {
    url = new URL(url);
    switch (url.hostname) {
      case "rooms.example.com":
        return native("http://127.0.0.1:" + port + url.pathname, init);
      case "node.example.com": {
        if (url.pathname.endsWith("start")) {
          const flow = crypto.randomUUID(),
            handle = url.searchParams.get("handle");
          players.set(flow, "did:web:" + handle);
          return Response.json({
            flow,
            authorizationUrl: "https://auth.example.com/ok",
          });
        }
        return Response.json({
          status: "ok",
          purpose: "player",
          did: players.get(url.searchParams.get("flow")),
        });
      }
      case "studio.example.com":
        return Response.json({
          id: did,
          service: [
            {
              id: "#atproto_pds",
              type: "AtprotoPersonalDataServer",
              serviceEndpoint: "https://pds.example.com",
            },
          ],
        });
      case "pds.example.com":
        if (url.pathname.endsWith("getBlob"))
          return new Response(blobs.get(url.searchParams.get("cid")));
        if (url.searchParams.get("collection") === catalog)
          return Response.json({
            uri: "at://" + did + "/" + catalog + "/" + key,
            cid: releaseCid,
            value: {
              $type: catalog,
              build: { uri: releaseUri, cid: releaseCid },
            },
          });
        return Response.json({
          uri: releaseUri,
          cid: releaseCid,
          value: release,
        });
      default:
        throw Error("Unexpected upstream: " + url.hostname);
    }
  };
  const env = {
    WORKER_ROOM_URL: "https://rooms.example.com",
    WORKER_EXECUTOR_URL: "https://executor.example.com",
    WORKER_IDENTITY_ORIGIN: "https://node.example.com",
    WORKER_EXECUTOR_TOKEN: token,
    WORKER_SESSION_KEY: "s".repeat(40),
    PLAYER_ASSETS: {
      fetch: async (request) =>
        new Response(await readFile(
          new URL("../../game_gateway/public" + new URL(request.url).pathname, import.meta.url),
        ), { headers: { "Content-Type": "text/javascript" } }),
    },
  };
  let origin;
  server = createServer(
    { key: await readFile(keyPath), cert: await readFile(certPath) },
    async (req, res) => {
      try {
        const signal = new AbortController();
        res.on("close", () => signal.abort());
        const body =
          req.method === "POST"
            ? { body: Readable.toWeb(req), duplex: "half" }
            : {};
        const response = await gateway.fetch(
          new Request(origin + req.url, {
            method: req.method,
            headers: req.headers,
            signal: signal.signal,
            ...body,
          }),
          env,
        );
        for (const [name, value] of response.headers)
          if (name !== "set-cookie") res.setHeader(name, value);
        if (response.headers.has("set-cookie"))
          res.setHeader("set-cookie", response.headers.getSetCookie());
        res.writeHead(response.status);
        if (response.body) await pipeline(Readable.fromWeb(response.body), res);
        else res.end();
      } catch (error) {
        if (!res.headersSent) res.writeHead(500);
        res.end();
        if (!["ERR_STREAM_PREMATURE_CLOSE", "ABORT_ERR"].includes(error.code))
          console.error(error);
      }
    },
  ).listen(0, "127.0.0.1");
  await once(server, "listening");
  origin = "https://127.0.0.1:" + server.address().port;
  const stable = gameURL("g", did, key, origin);
  const preview =
    gameURL("b", did, releaseKey, origin) + "preview/" + key + "/";
  const readiness = await gateway.fetch(
    new Request(preview + "readiness.json"),
    env,
  );
  assert.equal(readiness.status, 200);
  assert.deepEqual(await readiness.json(), {
    release: releaseCid,
    missing: [],
    needsReferee: false,
  });
  browser = await chromium.launch({ channel: "chrome", headless: true });
  async function player(handle, checkSignedOut) {
    const context = await browser.newContext({ ignoreHTTPSErrors: true });
    await context.route("https://auth.example.com/**", (route) =>
      route.fulfill({ body: "Authorized fixture" }),
    );
    const page = await context.newPage();
    await page.goto(stable);
    await page.frameLocator("iframe").getByText("Room fixture").waitFor();
    let frame = page.frames().find((frame) => frame.parentFrame());
    if (checkSignedOut) {
      await frame.evaluate(() => localStorage.setItem("fixture", "saved"));
      await page.waitForFunction(() => {
        const entries = localStorage.getItem("livefire.game:" + location.pathname);
        return entries?.includes('"fixture","saved"');
      });
      await page.reload();
      await page.frameLocator("iframe").getByText("Room fixture").waitFor();
      frame = page.frames().find((frame) => frame.parentFrame());
      assert.equal(await frame.evaluate(() => localStorage.getItem("fixture")), "saved");
      await frame.evaluate(() => localStorage.removeItem("fixture"));
      assert.equal(await frame.evaluate(() => localStorage.getItem("fixture")), null);
      assert.equal(
        await frame.evaluate(async () => {
          try {
            await livefire.joinWorkerRoom("1".repeat(64));
          } catch (error) {
            return error.status;
          }
        }),
        401,
      );
    }
    await page.getByText("Player account", { exact: true }).click();
    await page.getByLabel("AT Protocol handle").fill(handle);
    await page.getByRole("button", { name: "Sign in", exact: true }).click();
    await page.getByText("Signed in as did:web:" + handle).waitFor();
    return frame;
  }
  async function joinRoom(frame) {
    return frame.evaluate(async () => {
      globalThis.snapshots = [];
      globalThis.connection = await livefire.joinWorkerRoom("1".repeat(64), {
        onSnapshot: (snapshot) => snapshots.push(snapshot),
        onClose: () => {
          globalThis.roomClosed = true;
        },
      });
      return connection.player;
    });
  }
  const first = await player("first.example.com", true);
  const second = await player("second.example.com", false);
  const firstId = await joinRoom(first),
    secondId = await joinRoom(second);
  assert.notEqual(firstId, secondId);
  await first.evaluate(() => connection.send({ move: "right" }));
  await Promise.all(
    [first, second].map((frame) =>
      frame.waitForFunction(() => snapshots.length >= 4),
    ),
  );
  const received = await Promise.all(
    [first, second].map((frame) => frame.evaluate(() => snapshots.slice())),
  );
  const shared = received[1].find(({ tick }) =>
    received[0].some((snapshot) => snapshot.tick === tick),
  );
  assert.ok(shared);
  assert.deepEqual(
    shared,
    received[0].find(({ tick }) => shared.tick === tick),
  );
  if (wasmPath) {
    assert.ok(received[0].some(({ state }) => state[0] > 0));
    assert.ok(received[0].some(({ state }) => state[1] < 3000));
  }
  await first.evaluate(() => connection.close());
  await second.evaluate(() => connection.close());
  console.log(
    "Two authenticated browser players shared authoritative Wasm snapshots and sent input through Livefire.",
  );
} finally {
  await browser?.close();
  server?.closeAllConnections();
  server?.close();
  if (runtime && runtime.exitCode === null) {
    runtime.kill();
    await once(runtime, "exit");
  }
  await rm(temporary, { force: true, recursive: true });
}
