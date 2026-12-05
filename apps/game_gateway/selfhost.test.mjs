import assert from "node:assert/strict";
import test from "node:test";
import { once } from "node:events";
import { mkdtemp, rm } from "node:fs/promises";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { DatabaseSync } from "node:sqlite";
import { assetFixture } from "../publisher/tool/asset-fixture.mjs";
import {
  assetPlanKey,
  catalog,
  collection,
  fileCid,
  grantCollection,
  manifestKey,
  sha256Hex,
} from "./build/release_rules.mjs";
import { createHost } from "./selfhost.mjs";
import { ReleaseArchive } from "./build/gateway_runtime.mjs";
import { publicAddress } from "./build/public_fetch.mjs";

test("custom operator serves a split release, persistent rooms and a retained launch with its publisher offline", async (t) => {
  const creator = "did:web:creator.example.com",
    assetServiceDid = "did:plc:" + "a".repeat(24);
  const rkey = "al5sejmco4lf3",
    assetNode = "https://node.operator.example",
    assetPds = "https://pds.operator.example";
  const http = globalThis.fetch;
  t.after(() => {
    globalThis.fetch = http;
  });
  const f = await assetFixture(creator, "https://pds.creator.example", {
    assetServiceDid,
    assetNode,
    assetPds,
  });
  const remote = globalThis.fetch,
    data = await mkdtemp(join(tmpdir(), "lf-host-"));
  const settings = {
    ...f.env,
    GAME_ORIGIN: "https://games.operator.example",
    PUBLISHER_ORIGIN: "https://operator.example",
    GAME_DATA: join(data, "games.db"),
  };
  let host, origin;
  const boot = async () => {
    host = createHost(settings, remote);
    host.listen(0, "127.0.0.1");
    await once(host, "listening");
    origin = "http://127.0.0.1:" + host.address().port;
  };
  const stop = () =>
    new Promise((resolve, reject) =>
      host.close((err) => (err ? reject(err) : resolve())),
    );
  await boot();
  t.after(async () => {
    if (host.listening) await stop();
    f.db.close();
    await rm(data, { recursive: true, force: true });
  });
  const bytes = new Uint8Array([0, 11, 77]),
    cid = await fileCid(bytes),
    token = "b".repeat(64);
  const plan = [{ cid, path: "asset.bin", size: bytes.length }];
  await f.row({
    repo: creator,
    collection: grantCollection,
    rkey,
    record: {
      $type: grantCollection,
      planKey: await assetPlanKey(creator, plan),
      expiresAt: new Date(Date.now() + 3600000).toISOString(),
      tokenHash: await sha256Hex(token),
    },
  });
  const upload = (part, method, body) =>
    http(origin + "/api/asset-uploads" + part, {
      method,
      body,
      headers: { Authorization: "Bearer " + token },
    });
  assert.deepEqual(
    await (
      await upload(
        "",
        "POST",
        JSON.stringify({ did: creator, rkey, files: plan }),
      )
    ).json(),
    { missing: [cid] },
  );
  assert.equal((await upload("/" + cid, "PUT", bytes)).status, 200);
  const assets = await (await upload("/complete", "POST")).json();
  assert.ok(assets.uri.startsWith("at://" + assetServiceDid + "/"));
  const source = new TextEncoder().encode(
    "<html><title>Release</title></html>",
  );
  const build = {
    $type: collection,
    entry: "index.html",
    files: [
      { path: "index.html", blob: await f.blob(creator, source, "text/html") },
    ],
    assets,
    services: ["room-state"],
  };
  const key = await manifestKey(build, assetServiceDid);
  const release = await f.row({
    repo: creator,
    collection,
    rkey: key,
    record: build,
  });
  const listing = await f.row({
    repo: creator,
    collection: catalog,
    rkey,
    record: { $type: catalog, build: { uri: release.uri, cid: release.cid } },
  });
  const path = "/g/" + creator + "/" + rkey + "/";
  assert.match(
    await (await http(origin + path)).text(),
    /games\.operator\.example/,
  );
  const url = () => origin + path + "room/" + "e".repeat(64);
  assert.equal(
    (
      await http(url(), {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ version: 0, state: { value: 3 } }),
      })
    ).status,
    200,
  );
  const db = new DatabaseSync(settings.GAME_DATA),
    archive = new ReleaseArchive(db);
  const scope = "g/" + creator + "/" + rkey;
  await archive.save(scope, key, release, async (file) =>
    file
      ? new Uint8Array(
          await (await http(origin + path + "files/" + file)).arrayBuffer(),
        )
      : (await http(origin + path + "release.json")).json(),
  );
  await stop();
  await boot();
  assert.equal((await (await http(url())).json()).version, 1);
  f.records.delete(listing.uri);
  f.records.delete(release.uri);
  f.blobs.clear();
  assert.equal((await http(origin + path)).status, 404);
  const pinned = origin + path + "at/" + key + "/";
  assert.deepEqual(
    new Uint8Array(
      await (await http(pinned + "files/asset.bin")).arrayBuffer(),
    ),
    bytes,
  );
  assert.match(
    await (await http(pinned)).text(),
    new RegExp("at/" + key + "/files/"),
  );
  const matchKey = "e".repeat(64),
    matchUri =
      "at://did:web:ref.example/sg.com.holotype.game.match/" + matchKey;
  const receipt = {
    uri: "at://did:web:ref.example/sg.com.holotype.game.receipt/a",
    cid: release.cid,
    value: {
      match: matchUri,
      sequence: 0,
      status: "paused",
      checkpoint: '{"frame":7}',
    },
  };
  archive.hold(scope, key, "request");
  archive.settle(scope, key, "request", receipt.value, receipt);
  assert.deepEqual(await (await http(pinned + "replay/" + matchKey)).json(), {
    receipts: [receipt],
  });
  assert.deepEqual(
    await (await http(pinned + "replay/" + matchKey + "?after=0")).json(),
    { receipts: [] },
  );
  assert.equal(db.prepare("SELECT expires FROM releases").get().expires, null);
  archive.hold(scope, key, "next");
  archive.settle(scope, key, "next", {
    match: matchUri,
    sequence: 1,
    status: "closed",
  });
  assert.ok(
    db.prepare("SELECT expires FROM releases").get().expires > Date.now(),
  );
  archive.remove(scope, key);
  assert.equal((await http(pinned)).status, 404);
  db.close();
});
test("self-host public reads require globally routable IPv4 addresses", () => {
  for (const ip of [
    "127.0.0.1",
    "169.254.1.5",
    "192.168.2.1",
    "100.64.5.5",
    "ff01::1",
    "::ffff:127.0.0.1",
  ])
    assert.equal(publicAddress(ip), false);
  assert.equal(publicAddress("1.1.1.1"), true);
});
