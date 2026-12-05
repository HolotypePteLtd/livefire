import test from "node:test";
import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import { readFileSync } from "node:fs";
import { handleAuth } from "./publisher-auth.mjs";
import { directoryPage, gameDetail, syncGame } from "./federated-directory.mjs";
const origin = "https://livefire.pages.dev",
  did = "did:web:studio.example.com",
  pds = "https://repo.example.com";
const collection = "sg.com.holotype.game.catalog",
  key = "al5sejmco4lf3",
  cid = "bafyrei" + "a".repeat(52);
function database() {
  const db = new DatabaseSync(":memory:");
  db.exec(
    readFileSync(
      new URL("../migrations/0001_publishers.sql", import.meta.url),
      "utf8",
    ),
  );
  db.exec(
    readFileSync(
      new URL("../migrations/0002_directory_revision.sql", import.meta.url),
      "utf8",
    ),
  );
  function prep(sql, args = []) {
    const stmt = db.prepare(sql);
    return {
      bind: (...v) => prep(sql, v),
      first: () => stmt.get(...args),
      all: () => ({ results: stmt.all(...args) }),
      run: () => ({ meta: stmt.run(...args) }),
    };
  }
  return { prepare: prep, batch: async (q) => q.map((stmt) => stmt.run()) };
}
test("external discovery, play link, tag filtering, update and removal use the owning PDS", async (t) => {
  const db = database(),
    uri = "at://" + did + "/" + collection + "/" + key;
  let game = {
    uri,
    cid,
    value: {
      $type: collection,
      name: "Test release",
      tags: ["Racing"],
      playUrl: "https://games.example.com/play",
    },
  };
  t.mock.method(globalThis, "fetch", async (uri, init) => {
    const u = new URL(uri);
    if (u.host === "studio.example.com")
      return Response.json({
        id: did,
        service: [
          {
            id: "#atproto_pds",
            type: "AtprotoPersonalDataServer",
            serviceEndpoint: pds,
          },
        ],
      });
    if (u.origin === pds) {
      assert.equal(u.searchParams.get("repo"), did);
      return game
        ? Response.json(game)
        : Response.json({ error: "RecordNotFound" }, { status: 400 });
    }
    if (u.host === "node.example.com") return Response.json({ items: [] });
    throw Error("Unknown URL");
  });
  assert.equal((await syncGame(db, did, key)).status, 200);
  assert.equal((await syncGame(db, did, key)).status, 200);
  assert.equal(
    (
      await (
        await directoryPage(db, new URLSearchParams({ tag: "racing" }))
      ).json()
    ).items.length,
    1,
  );
  game.value.name = "Revised";
  assert.equal(
    (await (await gameDetail(db, did, key)).json()).game.name,
    "Revised",
  );
  game = null;
  assert.deepEqual(
    (await (await directoryPage(db, new URLSearchParams())).json()).items,
    [],
  );
  assert.equal((await syncGame(db, did, key)).status, 404);
  assert.equal(
    db.prepare("SELECT COUNT(*) n FROM external_games").first().n,
    0,
  );
});
test("verified provider logins, explicit linking and hosted PDS session", async (t) => {
  const db = database(),
    env = { PUBLISHERS: db, ASSET_NODE_ORIGIN: "https://node.example.com", ASSET_PDS_ORIGIN: "https://pds.example.com" },
    jar = new Map();
  async function api(action, body, path = "") {
    const headers = {
      cookie: Array.from(jar, ([k, v]) => k + "=" + v).join("; "),
    };
    if (body)
      Object.assign(headers, {
        Origin: origin,
        "Content-Type": "application/json",
      });
    const req = new Request(origin + "/api/publisher/" + action + path, {
      method: body ? "POST" : "GET",
      headers,
      body: body ? JSON.stringify(body) : undefined,
    });
    const res = await handleAuth(req, env, action);
    for (const field of res.headers.getSetCookie()) {
      const [key, val] = field.split(";")[0].split("=");
      jar.set(key, val);
    }
    return res;
  }
  assert.deepEqual((await (await api("session")).json()).providers, []);
  Object.assign(env, {
    PUBLISHER_KEY: Buffer.alloc(32, 7).toString("base64url"),
    GOOGLE_CLIENT_ID: "fixture",
    GOOGLE_CLIENT_SECRET: "fixture",
    GITHUB_CLIENT_ID: "fixture",
    GITHUB_CLIENT_SECRET: "fixture",
    PUBLISHER_EMAIL_FROM: "fixture",
    RESEND_API_KEY: "fixture",
  });
  let emailCode, publicKey;
  const owner = "did:plc:abcdefghijklmnopqrstuvwx";
  const session = {
    did: owner,
    handle: "studio.pds.example.com",
    pdsUrl: "https://pds.example.com",
    accessJwt: "fixture",
  };
  t.mock.method(globalThis, "fetch", async (u, init) => {
    const url = new URL(u);
    if (url.hostname === "api.resend.com") {
      emailCode = JSON.parse(init.body).text.match(/[0-9]{8}/)[0];
      return Response.json({ id: "fixture" });
    }
    if (url.pathname.endsWith("/access_token") || url.pathname === "/token") {
      assert.ok(init.body.get("code_verifier"));
      return Response.json({ access_token: "fixture" });
    }
    if (url.hostname === "api.github.com") return Response.json({ id: 823 });
    if (url.hostname === "openidconnect.googleapis.com")
      return Response.json({ sub: "google-one" });
    if (url.pathname === "/ident/device-account") {
      publicKey = await crypto.subtle.importKey(
        "jwk",
        JSON.parse(init.body).rotationPubJwk,
        { name: "ECDSA", namedCurve: "P-256" },
        false,
        ["verify"],
      );
      return Response.json(session);
    }
    if (url.pathname === "/ident/nonce")
      return Response.json({ nonce: "once" });
    if (url.pathname === "/ident/recover") {
      const assertion = JSON.parse(init.body).assertion.split(".");
      assert.equal(
        JSON.parse(Buffer.from(assertion[1], "base64url")).iss,
        owner,
      );
      assert.ok(
        await crypto.subtle.verify(
          { name: "ECDSA", hash: "SHA-256" },
          publicKey,
          Buffer.from(assertion[2], "base64url"),
          Buffer.from(assertion.slice(0, 2).join(".")),
        ),
      );
      return Response.json(session);
    }
    throw Error("Unexpected URL");
  });
  async function oauth(provider, link = false) {
    const dest = new URL(
      (await (await api("start", { provider, link })).json()).url,
    );
    assert.equal(dest.searchParams.get("code_challenge_method"), "S256");
    const callback = await api(
      "callback",
      null,
      "?code=sample&state=" + dest.searchParams.get("state"),
    );
    assert.equal(callback.headers.get("location"), "/publish/");
  }
  await oauth("github");
  assert.equal(
    (await (await api("repository", { handle: "studio" })).json()).did,
    owner,
  );
  await oauth("google", true);
  await api("email", { email: "studio@example.com", link: true });
  assert.equal(
    (await api("verify", { email: "studio@example.com", code: "wrong" }))
      .status,
    401,
  );
  assert.equal(
    (await api("verify", { email: "studio@example.com", code: emailCode }))
      .status,
    200,
  );
  assert.equal(
    (await api("verify", { email: "studio@example.com", code: emailCode }))
      .status,
    400,
  );
  await api("preference", { did });
  await api("logout", {});
  assert.equal((await api("repository", {})).status, 401);
  await oauth("google");
  assert.equal((await (await api("session")).json()).preferredDid, did);
  assert.equal((await (await api("repository", {})).json()).did, owner);
  assert.equal(
    db.prepare("SELECT COUNT(*) n FROM publisher_accounts").first().n,
    1,
  );
});
