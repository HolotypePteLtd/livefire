import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import gateway from "./worker.mjs";
import { collection, catalog, gameURL, manifestKey } from "./build/release_rules.mjs";
const env = {
  GATEWAY: "https://games.example",
  PDS_ORIGIN: "https://pds.example.com",
};
const tid = "al5sejmco4lf3";
const html = "<html>Play!</html>";
const blob = "bafkreigcqlwlzi7qpeuwpjql6fkmhhywrehmgnhlxpcsrocd52zdl3i5n4";
const cid = "bafyreic3rhyxb4pi5blapt37o4s5iefcyoqpe7g6qiulbzdmrvt5rumzua";
const manifest = {
  $type: collection,
  entry: "index.html",
  files: [
    {
      path: "index.html",
      blob: {
        $type: "blob",
        ref: { $link: blob },
        mimeType: "text/html",
        size: html.length,
      },
    },
  ],
};
for (const did of [
  "did:plc:flkx43fjxk4f7ikkijx4uie6",
  "did:web:studio.example.com",
]) {
  test(
    "preview, stable release, digest verification and withdrawal for " + did,
    async (t) => {
      // Generate an actual raw CID independently using the platform hash and a base32 bit string.
      const digest = createHash("sha256").update(html).digest();
      const bits = Array.from(
        Buffer.concat([Buffer.from([1, 0x55, 0x12, 0x20]), digest]),
        (b) => b.toString(2).padStart(8, "0"),
      ).join("");
      const cidOfHtml =
        "b" +
        bits
          .match(/.{1,5}/g)
          .map(
            (b) =>
              "abcdefghijklmnopqrstuvwxyz234567"[parseInt(b.padEnd(5, "0"), 2)],
          )
          .join("");
      manifest.files[0].blob.ref.$link = cidOfHtml;
      const action = {
        label: "Design an item",
        instructions: "guide.txt",
        collection: did.startsWith("did:web:")
          ? "org.studio.model"
          : "net.fixture.track",
        blobTypes: ["image/png"],
      };
      const value = {
        ...manifest,
        agent: action,
        files: [
          ...manifest.files,
          { ...manifest.files[0], path: action.instructions },
        ],
      };
      const key = await manifestKey(value),
        uri = "at://" + did + "/" + collection + "/" + key;
      const stable = gameURL("g", did, tid, env.GATEWAY),
        preview = gameURL("b", did, key, env.GATEWAY);
      let corrupt = false,
        withdrawn = false;
      t.mock.method(globalThis, "fetch", async (url, options) => {
        if (
          url.hostname ===
          (did.startsWith("did:plc:") ? "plc.directory" : "studio.example.com")
        )
          return Response.json({
            id: did,
            service: [
              {
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: env.PDS_ORIGIN,
              },
            ],
          });
        assert.equal(url.origin, env.PDS_ORIGIN);
        assert.equal(options.redirect, "manual");
        if (url.pathname.endsWith("getBlob"))
          return new Response(corrupt ? "x".repeat(html.length) : html);
        const c = url.searchParams.get("collection"),
          k = url.searchParams.get("rkey");
        if (c === catalog && k === tid && !withdrawn)
          return Response.json({
            uri: "at://" + did + "/" + catalog + "/" + tid,
            cid,
            value: { $type: catalog, build: { uri, cid } },
          });
        if (c === collection && k === key)
          return Response.json({ uri, cid, value });
        return new Response(null, { status: 404 });
      });
      const serve = (url, opts) => gateway.fetch(new Request(url, opts), env);
      assert.match(await (await serve(stable)).text(), /iframe/);
      const guide = await (await serve(stable + "agent/instructions")).text();
      assert.ok(guide.includes(preview + "files/guide.txt"));
      assert.ok(guide.includes(preview + "agent/oauth-client.json"));
      const metadata = await (
        await serve(preview + "agent/oauth-client.json")
      ).json();
      assert.equal(metadata.client_id, preview + "agent/oauth-client.json");
      assert.deepEqual(metadata.redirect_uris, [
        env.GATEWAY + "/api/agent-auth/callback",
      ]);
      assert.equal(
        metadata.scope,
        "atproto repo:" + action.collection + "?action=create blob:image/png",
      );
      assert.deepEqual(
        (await (await serve(preview + "release.json")).json()).agent,
        action,
      );
      assert.match(await (await serve(stable)).text(), /Copy instructions/);
      const ready = await serve(preview);
      assert.equal(ready.status, 200);
      assert.match(ready.headers.get("content-type"), /^text\/html/);
      assert.match(await ready.text(), /sandbox="allow-scripts/);
      assert.equal(
        await (await serve(preview + "files/index.html")).text(),
        html,
      );
      assert.equal((await serve(preview + "absent.js")).status, 404);
      assert.equal(
        (await serve(preview, { headers: { "Service-Worker": "script" } }))
          .status,
        405,
      );
      assert.equal((await serve("https://play.example/")).status, 404);
      corrupt = true;
      assert.equal((await serve(preview + "files/index.html")).status, 502);
      withdrawn = true;
      assert.equal((await serve(stable)).status, 404);
      await assert.rejects(manifestKey({ ...manifest, entry: "../bad" }));
    },
  );
}

test("DID discovery refuses redirected identities", async (t) => {
  const { publisherPds } = (await import("./build/identity.mjs")).default;
  const read = t.mock.method(globalThis, "fetch", async (url, init) => {
    assert.equal(init.redirect, "manual");
    return Response.redirect("https://elsewhere.example.com", 302);
  });
  await assert.rejects(publisherPds("did:web:studio.example.com"), /redirect/);
  assert.equal(read.mock.callCount(), 1);
});

test("release actions change the build identity and pin their own instructions", async () => {
  const files = [
    ...manifest.files,
    { ...manifest.files[0], path: "design.txt" },
  ];
  const base = { ...manifest, files };
  for (const collection of ["net.example.track", "org.studio.model"]) {
    const agent = {
      label: "Design",
      collection,
      instructions: "design.txt",
      blobTypes: ["image/png"],
    };
    const key = await manifestKey({ ...base, agent });
    assert.notEqual(key, await manifestKey(base));
    await assert.rejects(
      manifestKey({
        ...base,
        agent: { ...agent, instructions: "missing.txt" },
      }),
    );
    await assert.rejects(
      manifestKey({ ...base, agent: { ...agent, blobTypes: ["*/*"] } }),
    );
  }
  await assert.rejects(manifestKey({ ...base, services: ["unknown-runtime"] }));
});
