import { createRequire } from "node:module";
import { spawn } from "node:child_process";
import { createInterface } from "node:readline";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { once } from "node:events";
import { fileURLToPath } from "node:url";
import assert from "node:assert/strict";
import gateway from "../../game_gateway/worker.mjs";
import {
  catalog,
  collection,
  fileCid,
  manifestKey,
  gameURL,
} from "../../game_gateway/build/release_rules.mjs";
const { chromium } = createRequire(import.meta.url)("playwright");
const pkg = fileURLToPath(new URL("..", import.meta.url));
const py = spawn(
  process.env.RUNTIME_PYTHON || "python3",
  [fileURLToPath(new URL("hosts.py", import.meta.url))],
  {
    env: { ...process.env, PYTHONPATH: pkg, PYTHONDONTWRITEBYTECODE: "1" },
    stdio: ["ignore", "pipe", "inherit"],
  },
);
let browser, gatewayServer;
try {
  const { value: line } = await createInterface({ input: py.stdout })
    [Symbol.asyncIterator]()
    .next();
  const fixture = JSON.parse(line),
    module = Buffer.from(fixture.module, "base64");
  const native = globalThis.fetch;
  const did = "did:web:studio.example.com",
    tid = "al5sejmco4lf3",
    cid = "bafyreic3rhyxb4pi5blapt37o4s5iefcyoqpe7g6qiulbzdmrvt5rumzua";
  const testHtml = Buffer.from(
    '<!doctype html><title>Worker fixture</title><button id="run">Invoke</button><output></output><script>run.onclick=async()=>{try{document.querySelector("output").textContent=JSON.stringify(await livefire.invoke("compute",{}, {requestId:"browser-00000000001"}))}catch(e){document.querySelector("output").textContent=e.status+" "+e.message}}</script>',
  );
  const worker = {
    abi: 1,
    module: "worker.wasm",
    operations: {
      compute: { callers: ["publisher"], capabilities: ["provider:sample"] },
    },
  };
  const files = [];
  for (const [path, bytes] of [
    ["index.html", testHtml],
    ["worker.wasm", module],
  ])
    files.push({
      path,
      blob: {
        $type: "blob",
        mimeType: path.endsWith(".html") ? "text/html" : "application/wasm",
        size: bytes.length,
        ref: { $link: await fileCid(bytes) },
      },
    });
  const value = {
      $type: collection,
      entry: "index.html",
      worker,
      services: ["worker"],
      files,
    },
    key = await manifestKey(value);
  const env = {
    WORKER_IDENTITY_ORIGIN: "https://node.example.com",
    WORKER_EXECUTOR_URL: "https://executor.example.com",
    WORKER_EXECUTOR_TOKEN: "t".repeat(40),
    WORKER_SESSION_KEY: "s".repeat(40),
    PLAYER_ASSETS: {
      fetch: async (request) =>
        new Response(
          await readFile(
            new URL("../../game_gateway/public" + new URL(request.url).pathname, import.meta.url),
          ),
          { headers: { "Content-Type": "application/javascript" } },
        ),
    },
  };
  let moduleReads = 0;
  globalThis.fetch = async (url, init) => {
    url = new URL(url);
    if (url.hostname === "studio.example.com")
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
    if (url.hostname === "node.example.com")
      return Response.json(
        url.pathname.endsWith("start")
          ? {
              flow: "f".repeat(24),
              authorizationUrl: "https://auth.example.com/ok",
            }
          : { status: "ok", purpose: "player", did },
      );
    if (url.hostname === "executor.example.com")
      return native("http://127.0.0.1:" + fixture.port + url.pathname, init);
    assert.equal(url.hostname, "pds.example.com");
    const qs = url.searchParams;
    if (url.pathname.endsWith("getBlob")) {
      if (qs.get("cid") === files[1].blob.ref.$link) {
        moduleReads++;
        return new Response(module);
      }
      return new Response(testHtml);
    }
    const buildUri = "at://" + did + "/" + collection + "/" + key;
    if (qs.get("collection") === catalog)
      return Response.json({
        uri: "at://" + did + "/" + catalog + "/" + tid,
        cid,
        value: { $type: catalog, build: { uri: buildUri, cid } },
      });
    return Response.json({ uri: buildUri, cid, value });
  };
  // Use a loopback server so the opaque frame can load the compiled script.
  gatewayServer = createServer(async (req, reply) => {
    try {
      const chunks = [];
      for await (const chunk of req) chunks.push(chunk);
      const origin = "http://127.0.0.1:" + gatewayServer.address().port;
      const response = await gateway.fetch(
        new Request(new URL(req.url, origin), {
          method: req.method,
          headers: req.headers,
          ...(chunks.length ? { body: Buffer.concat(chunks) } : {}),
        }),
        env,
      );
      const headers = Object.fromEntries(response.headers);
      if (response.headers.has("set-cookie"))
        headers["set-cookie"] = response.headers.getSetCookie();
      reply.writeHead(response.status, headers);
      reply.end(Buffer.from(await response.arrayBuffer()));
    } catch (error) {
      console.error(error);
      reply.destroy();
    }
  }).listen(0, "127.0.0.1");
  await once(gatewayServer, "listening");
  const origin = "http://127.0.0.1:" + gatewayServer.address().port;
  const stable = gameURL("g", did, tid, origin);
  browser = await chromium.launch({ channel: "chrome", headless: true });
  const context = await browser.newContext();
  await context.route("https://auth.example.com/**", (route) =>
    route.fulfill({ body: "Authorized fixture", contentType: "text/plain" }),
  );
  const page = await context.newPage();
  page.on("pageerror", (err) => console.error("page:", err.message));
  await page.goto(stable);
  const game = page.frameLocator("iframe");
  await game.getByRole("button").click();
  await game.getByText(/^401 /).waitFor();
  assert.equal(moduleReads, 0);
  await page.getByText("Player account", { exact: true }).click();
  await page.getByLabel("AT Protocol handle").fill("studio.example.com");
  await page.getByRole("button", { name: "Sign in", exact: true }).click();
  await page.getByText("Signed in as " + did).waitFor({ timeout: 10000 });
  await page.getByText("Worker credentials", { exact: true }).click();
  await page.getByLabel("Binding name").fill("sample");
  await page.getByLabel("Provider profile").fill("fixture");
  await page.getByLabel("API key").fill("fixture-private-key");
  await page.getByRole("button", { name: "Save binding" }).click();
  await page.getByText("Credential saved for this release.").waitFor();
  await page.getByText("Player account", { exact: true }).click();
  await game.getByRole("button").click();
  await game.getByText('{"calls":1}', { exact: true }).waitFor();
  await Promise.all([
    page.waitForResponse((res) => res.url() === stable + "worker/invoke"),
    game.getByRole("button").click(),
  ]);
  assert.equal(await game.locator("output").textContent(), '{"calls":1}');
  const liveFrame = page.frames().find((frame) => frame.parentFrame());
  const { jobId } = await liveFrame.evaluate(() =>
    livefire.startJob("compute", {}, { requestId: "durable-browser-000001" }),
  );
  await page.reload();
  await page.frameLocator("iframe").getByRole("button").waitFor();
  const resumed = page.frames().find((frame) => frame.parentFrame());
  await resumed.waitForFunction(
    async (id) => (await livefire.jobStatus(id)).status === "complete",
    jobId,
  );
  const receipt = await resumed.evaluate((id) => livefire.jobStatus(id), jobId);
  assert.deepEqual(receipt.result, { calls: 2 });
  assert.equal(receipt.confirmedEffects, 1);
  if (process.env.LIVEFIRE_WORKER_CAPTURE)
    await page.screenshot({ path: process.env.LIVEFIRE_WORKER_CAPTURE });
  console.log(
    "Browser verified signed-out refusal, DID sign-in, encrypted publisher binding, real Wasmtime and authenticated HTTPS provider, idempotent redelivery, and durable job completion across a reload.",
  );
} finally {
  py.kill();
  await browser?.close();
  gatewayServer?.closeAllConnections();
  gatewayServer?.close();
}
