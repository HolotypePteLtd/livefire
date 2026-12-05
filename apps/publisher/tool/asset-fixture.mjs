// Isolated PDS, service login and SQLite D1 bindings for browser and gateway checks.
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import assert from "node:assert/strict";
import {
  assetServiceDid as primaryDid,
  fileCid,
} from "../../game_gateway/build/release_rules.mjs";
import {
  assetNode as primaryNode,
  assetPds as primaryPds,
} from "../../site/lib/asset-identity.mjs";
import assetUpload from "../../game_gateway/build/assets.mjs";
import gateway from "../../game_gateway/worker.mjs";
export async function assetFixture(
  owner,
  repo,
  {
    assetServiceDid = primaryDid,
    assetPds = primaryPds,
    assetNode = primaryNode,
  } = {},
) {
  const db = new DatabaseSync(":memory:");
  db.exec(
    readFileSync(
      new URL(
        "../../site/migrations/0003_asset_uploads.sql",
        import.meta.url,
      ),
      "utf8",
    ),
  );
  const wrap = (sql, args = []) => {
    const stmt = db.prepare(sql);
    return {
      bind: (...v) => wrap(sql, v),
      run: () => ({ meta: stmt.run(...args) }),
      first: () => stmt.get(...args),
      all: () => ({ results: stmt.all(...args) }),
    };
  };
  const keys = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  const env = {
    ASSET_DID: assetServiceDid,
    ASSET_PDS_ORIGIN: assetPds,
    ASSET_NODE_ORIGIN: assetNode,
    ASSET_SIGNING_KEY: JSON.stringify(
      await crypto.subtle.exportKey("jwk", keys.privateKey),
    ),
    PUBLISHERS: { prepare: wrap },
  };
  const records = new Map(),
    blobs = new Map(),
    metrics = { assetWrites: 0, codeWrites: 0 };
  const uri = (did, c, key) => "at://" + did + "/" + c + "/" + key;
  const row = async (body) => {
    const address = uri(body.repo, body.collection, body.rkey);
    const cid = (
      await fileCid(new TextEncoder().encode(JSON.stringify(body.record)))
    ).replace(/^bafkrei/, "bafyrei");
    const item = { uri: address, cid, value: body.record };
    records.set(address, item);
    return item;
  };
  function loadRecord(u) {
    return records.get(
      uri(
        u.searchParams.get("repo"),
        u.searchParams.get("collection"),
        u.searchParams.get("rkey"),
      ),
    );
  }
  async function blob(did, raw, mimeType = "application/octet-stream") {
    const bytes = new Uint8Array(raw),
      cid = await fileCid(bytes);
    blobs.set(did + "/" + cid, bytes);
    if (did === assetServiceDid) metrics.assetWrites++;
    else metrics.codeWrites++;
    return { $type: "blob", ref: { $link: cid }, size: bytes.length, mimeType };
  }
  globalThis.fetch = async (input, init = {}) => {
    const u = new URL(input);
    const method = u.pathname.split(".").at(-1);
    if (u.host === owner.slice(8) || u.host === "plc.directory") {
      const did = u.host === "plc.directory" ? assetServiceDid : owner;
      return Response.json({
        id: did,
        service: [
          {
            id: "#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: did === owner ? repo : assetPds,
          },
        ],
      });
    }
    if (u.origin === assetNode) {
      if (u.pathname === "/ident/nonce")
        return Response.json({ nonce: "fixture" });
      assert.equal(u.pathname, "/ident/recover");
      const { did, assertion } = JSON.parse(init.body);
      assert.equal(did, assetServiceDid);
      const [h, p, s] = assertion.split(".");
      assert.ok(
        await crypto.subtle.verify(
          { name: "ECDSA", hash: "SHA-256" },
          keys.publicKey,
          Buffer.from(s, "base64url"),
          Buffer.from(h + "." + p),
        ),
      );
      return Response.json({
        did,
        pdsUrl: assetPds,
        accessJwt: "fixture-service",
      });
    }
    assert.ok([repo, assetPds].includes(u.origin));
    if (method === "getRecord") {
      const result = loadRecord(u);
      return result
        ? Response.json(result)
        : Response.json({ error: "RecordNotFound" }, { status: 400 });
    }
    if (method === "getBlob") {
      const did = u.searchParams.get("did");
      assert.equal(u.origin, did === owner ? repo : assetPds);
      const bytes = blobs.get(did + "/" + u.searchParams.get("cid"));
      return new Response(bytes || null, { status: bytes ? 200 : 404 });
    }
    assert.equal(u.origin, assetPds);
    assert.equal(init.headers.Authorization, "Bearer fixture-service");
    if (method === "uploadBlob")
      return Response.json({ blob: await blob(assetServiceDid, init.body) });
    assert.equal(method, "createRecord");
    const body = JSON.parse(init.body);
    assert.equal(body.repo, assetServiceDid);
    if (records.has(uri(body.repo, body.collection, body.rkey)))
      return Response.json({ error: "RecordAlreadyExists" }, { status: 400 });
    return Response.json(await row(body));
  };
  return {
    db,
    env,
    records,
    blobs,
    metrics,
    row,
    blob,
    loadRecord,
    uri,
    upload: (request) =>
      assetUpload(
        request,
        env,
        new URL(request.url).pathname.split("/").slice(3).filter(Boolean),
      ),
    play: (request) => gateway.fetch(request, env),
  };
}
