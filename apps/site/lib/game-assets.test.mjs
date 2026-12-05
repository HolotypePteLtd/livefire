import test from "node:test";
import assert from "node:assert/strict";
import { assetFixture } from "../../publisher/tool/asset-fixture.mjs";
import {
  assetServiceDid,
  assetPlanKey,
  assetPlan,
  collection,
  manifestKey,
  gameURL,
  fileCid,
  grantCollection,
  sha256Hex,
} from "../../game_gateway/build/release_rules.mjs";
test("a scoped publisher grant stores pinned assets once, checks bytes, limits storage and expires", async (t) => {
  const old = globalThis.fetch;
  t.after(() => {
    globalThis.fetch = old;
  });
  const did = "did:web:studio.example.com",
    f = await assetFixture(did, "https://external.example.com"),
    secret = "a".repeat(64),
    rkey = "al5sejmco4lf3";
  const base = "https://livefire.pages.dev/api/asset-uploads";
  const call = (path, method, body, token = secret) =>
    f.upload(
      new Request(base + path, {
        method,
        headers: { Authorization: "Bearer " + token },
        body:
          body instanceof Uint8Array
            ? body
            : body
              ? JSON.stringify(body)
              : undefined,
      }),
    );
  const bytes = new Uint8Array([11, 12]),
    cid = await fileCid(bytes);
  const files = [{ path: "piece.png", cid, size: 2 }],
    plan = { did, rkey, files },
    hash = await sha256Hex(secret);
  assert.throws(() => assetPlan([...files, {path: "copy.png", cid, size: 3}]), /size/);
  assert.equal((await call("", "POST", plan)).status, 403);
  await f.row({
    repo: did,
    collection: grantCollection,
    rkey,
    record: {
      $type: grantCollection,
      tokenHash: hash,
      planKey: await assetPlanKey(did, files),
      expiresAt: new Date(Date.now() + 900000).toISOString(),
    },
  });
  assert.equal(
    (
      await call("", "POST", {
        ...plan,
        files: [{ ...files[0], path: "renamed.png" }],
      })
    ).status,
    403,
  );
  assert.deepEqual(await (await call("", "POST", plan)).json(), {
    missing: [cid],
  });
  assert.equal((await call("/complete", "POST")).status, 409);
  assert.equal(
    (await call("/" + cid, "PUT", bytes, "b".repeat(64))).status,
    401,
  );
  assert.equal(
    (await call("/" + cid, "PUT", new Uint8Array([12, 11]))).status,
    400,
  );
  assert.equal((await call("/" + cid, "PUT", bytes)).status, 200);
  const first = await (await call("/complete", "POST")).json();
  assert.ok(first.uri.startsWith("at://" + assetServiceDid + "/"));
  assert.deepEqual(await (await call("", "POST", plan)).json(), {
    missing: [],
  });
  assert.deepEqual(await (await call("/complete", "POST")).json(), first);
  assert.equal(f.metrics.assetWrites, 1);

  const code = await f.blob(did, new TextEncoder().encode("<title>Test</title>"), "text/html");
  const build = { $type: collection, entry: "index.html", files: [{path: "index.html", blob: code}], assets: first };
  const buildKey = await manifestKey(build);
  await f.row({ repo: did, collection, rkey: buildKey, record: build });
  const read = () => f.play(new Request(gameURL("b", did, buildKey) + "files/piece.png"));
  assert.deepEqual(new Uint8Array(await (await read()).arrayBuffer()), bytes);
  const set = f.records.get(first.uri);
  f.records.delete(first.uri);
  assert.equal((await read()).status, 404);
  f.records.set(first.uri, { ...set, cid: "bafyrei" + "a".repeat(52) });
  assert.equal((await read()).status, 404);
  f.records.set(first.uri, { ...set, value: { ...set.value, publisher: "did:web:other.example.com" } });
  assert.equal((await read()).status, 502);
  f.records.set(first.uri, set);
  f.blobs.set(assetServiceDid + "/" + cid, new Uint8Array([12, 11]));
  assert.equal((await read()).status, 502);
  f.db.exec("UPDATE asset_uploads SET expires=0");
  assert.equal((await call("/complete", "POST")).status, 401);
  assert.throws(
    () =>
      f.db
        .prepare("INSERT INTO asset_storage VALUES(?,?,?,NULL)")
        .run(did, "over-quota", 268435456),
    /quota/,
  );
});
