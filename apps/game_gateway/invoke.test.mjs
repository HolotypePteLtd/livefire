import { test } from "node:test";
import assert from "node:assert/strict";
import runtime from "./build/gateway_runtime.mjs";
const { workerRoute } = runtime;
import { workerDescriptor, manifestKey, collection } from "./build/release_rules.mjs";

const issuer = "did:web:studio.example.com",
  alice = "did:web:alice.example.com",
  bob = "did:web:bob.example.com";
const origin = "https://game.example.com",
  scope = "g/" + issuer + "/one";
const env = {
  WORKER_IDENTITY_ORIGIN: "https://node.example.com",
  WORKER_EXECUTOR_URL: "https://executor.example.com",
  WORKER_EXECUTOR_TOKEN: "t".repeat(40),
  WORKER_SESSION_KEY: "k".repeat(40),
};
const operations = Object.fromEntries(
  Object.entries({
    all: "public",
    play: "player",
    manage: "publisher",
    move: "participant",
    service: bob,
    guest: "guest",
  }).map(([name, caller]) => [name, { callers: [caller], capabilities: [] }]),
);
const worker = workerDescriptor({ abi: 1, module: "rules.wasm", operations });
const release = { cid: "pinned", value: { worker } };

test("checks the authenticated principal and pinned scope before loading Wasm", async (t) => {
  let did = alice,
    wakes = 0;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    if (url.pathname === "/auth/player/start")
      return Response.json({
        authorizationUrl: "https://auth.example.com/login",
        flow: "x".repeat(24),
      });
    if (url.pathname === "/auth/result")
      return Response.json({ status: "ok", purpose: "player", did });
    if (url.pathname === "/auth/player/guest")
      return Response.json({ did, expires: Date.now() + 60000 });
    assert.equal(url.origin, env.WORKER_EXECUTOR_URL);
    assert.equal(
      init.headers.Authorization,
      "Bearer " + env.WORKER_EXECUTOR_TOKEN,
    );
    return Response.json({ result: JSON.parse(init.body).actor });
  });
  async function req(
    route,
    body = {},
    cookie = "",
    bound = scope,
    from = origin,
  ) {
    const request = new Request(origin + "/g/one/worker/" + route, {
      method: "POST",
      headers: { origin: from, cookie, "content-type": "application/json" },
      body: JSON.stringify({ release: release.cid, ...body }),
    });
    return workerRoute({
      request,
      env,
      route,
      release,
      scope: bound,
      publisher: issuer,
      membership: (actor, match) => actor === alice && match === "one",
      wasm: () => {
        wakes++;
        return new Uint8Array([1]);
      },
    });
  }
  const cookie = (r) => r.headers.getSetCookie()[0].split(";")[0];
  const start = await req("login", { handle: "alice.example.com" });
  const authenticated = cookie(await req("poll", {}, cookie(start)));
  const invoke = (operation, token = "", extra = {}, bound = scope) =>
    req(
      "invoke",
      { operation, input: {}, requestId: "random-request-id-01", ...extra },
      token,
      bound,
    );
  assert.equal((await invoke("play", "", { did: alice })).status, 401);
  assert.equal((await invoke("manage", authenticated)).status, 403);
  assert.equal((await invoke("service", authenticated)).status, 403);
  assert.equal((await invoke("move", authenticated)).status, 403);
  assert.equal(
    (await invoke("play", authenticated, {}, "g/another/game")).status,
    401,
  );
  assert.equal(
    (await invoke("play", authenticated, { release: "old" })).status,
    409,
  );
  assert.equal(
    (await req("invoke", {}, authenticated, scope, "null")).status,
    403,
  );
  assert.equal(
    (await invoke("play", authenticated.slice(0, -2) + "xx")).status,
    401,
  );
  assert.equal(wakes, 0);
  assert.equal(
    (await (await invoke("play", authenticated, { did: bob })).json()).result,
    alice,
  );
  assert.equal(
    (await invoke("move", authenticated, { input: { match: "one" } })).status,
    200,
  );
  assert.equal((await invoke("all")).status, 200);
  did = bob;
  const service = cookie(
    await req(
      "poll",
      {},
      cookie(await req("login", { handle: "bob.example.com" })),
    ),
  );
  assert.equal((await invoke("service", service)).status, 200);
  const guest = cookie(await req("guest", { session: "gs_fixture" }));
  assert.equal((await req("guest", {session: "gs_fixture"}, authenticated)).status, 409);
  assert.equal((await req("guest", {session: "gs_fixture"}, guest)).status, 200);
  assert.equal((await invoke("play", guest)).status, 403);
  assert.equal((await invoke("guest", guest)).status, 200);
  assert.equal(wakes, 5);
});

test("caller grants and code path are part of the release identity", async () => {
  const file = {
    blob: {
      $type: "blob",
      size: 10,
      mimeType: "application/wasm",
      ref: { $link: "bafkrei" + "a".repeat(52) },
    },
  };
  const manifest = {
    $type: collection,
    entry: "index.html",
    services: ["worker"],
    worker,
    files: [
      { ...file, path: "rules.wasm" },
      { ...file, path: "index.html" },
    ],
  };
  const key = await manifestKey(manifest);
  assert.notEqual(
    await manifestKey({
      ...manifest,
      worker: {
        ...worker,
        operations: { play: { callers: ["public"], capabilities: [] } },
      },
    }),
    key,
  );
  await assert.rejects(
    manifestKey({ ...manifest, worker: { ...worker, module: "missing.wasm" } }),
  );
  assert.throws(() =>
    workerDescriptor({
      ...worker,
      operations: { play: { callers: [], capabilities: [] } },
    }),
  );
});

test("public action delivery checks the authoritative actor and exact operation grant before loading rules", async (t) => {
  const operations = {
    advance: { callers: [alice], capabilities: ["match.transition"] },
    reward: { callers: [bob], capabilities: ["match.transition"] },
    request: { callers: ["player"], capabilities: ["provider:meter"] },
  };
  const rules = {
    module: "private.wasm",
    rules: "rules.wasm",
    operations,
    abi: 1,
  };
  const value = {
    cid: "release",
    uri: "at://" + issuer + "/sg.com.holotype.game.build/key",
    value: {
      worker: workerDescriptor(rules),
      files: [{ path: rules.rules, blob: { ref: { $link: "cid" } } }],
    },
  };
  const ref = {
    uri: "at://" + alice + "/sg.com.holotype.game.action/one",
    cid: "a",
  };
  let author = alice,
    op = "advance",
    loads = 0;
  t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.equal(url.pathname, "/ruling");
    const body = JSON.parse(init.body);
    assert.equal(body.actor, alice);
    assert.equal(body.operation, "advance");
    return Response.json({ result: { accepted: true } });
  });
  async function deliver() {
    const request = new Request(origin + "/worker/deliver", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        release: value.cid,
        action: ref,
        actor: bob,
        operation: "reward",
      }),
    });
    return workerRoute({
      request,
      env,
      route: "deliver",
      scope,
      publisher: issuer,
      release: value,
      actionRecord: async () => ({
        actor: author,
        row: {
          ...ref,
          value: {
            scope,
            release: value.cid,
            kind: "transition",
            operation: op,
            requestId: "signed-service-request",
            match: "one",
          },
        },
      }),
      wasm: async (path) => {
        assert.equal(path, "rules.wasm");
        loads++;
        return new Uint8Array([1]);
      },
    });
  }
  assert.equal((await deliver()).status, 200);
  author = bob;
  assert.equal((await deliver()).status, 403);
  author = alice;
  op = "reward";
  assert.equal((await deliver()).status, 403);
  op = "request";
  assert.equal((await deliver()).status, 403);
  assert.equal(loads, 1);
});
