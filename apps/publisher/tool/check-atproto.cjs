// Browser OAuth and repository writes with an isolated authorization server and PDS.
const assert = require("node:assert/strict");
const { createHash, createPublicKey, verify } = require("node:crypto");
const { chromium } = require("playwright");
const local = new URL(process.argv[2]);
assert.equal(local.hostname, "127.0.0.1");
const operator = process.env.LIVEFIRE_TEST_OPERATOR === "1";
const app = operator
    ? "https://publisher.operator.example"
    : "https://publish.example.com",
  issuer = "https://login.example.com",
  repo = "https://repo.example.com";
const handle = "studio.example.com",
  did = "did:web:" + handle;
const scope = require("../web/oauth-client.json").scope;
(async () => {
  const browser = await chromium.launch({ channel: "chrome" });
  try {
    const fs = require("node:fs/promises"),
      path = require("node:path"),
      os = require("node:os");
    const { unzipSync } = require("fflate");
    const {
      assetServiceDid: defaultDid,
      grantCollection,
      gatewayOrigin: defaultGateway,
    } = await import("../../game_gateway/build/release_rules.mjs");
    const assetServiceDid = operator ? "did:plc:" + "a".repeat(24) : defaultDid;
    const gatewayOrigin = operator
      ? "https://games.operator.example"
      : defaultGateway;
    const settings = operator
      ? {
          assetServiceDid,
          assetNode: "https://node.operator.example",
          assetPds: "https://pds.operator.example",
        }
      : {};
    const localFetch = globalThis.fetch;
    const f = await (
      await import("./asset-fixture.mjs")
    ).assetFixture(did, repo, settings);
    let server, hostOrigin, siteServer, siteOrigin;
    if (operator) {
      const { createHost } =
        await import("../../game_gateway/selfhost.mjs");
      server = createHost(
        {
          ...f.env,
          GAME_DATA: ":memory:",
          GAME_ORIGIN: gatewayOrigin,
          PUBLISHER_ORIGIN: app,
        },
        globalThis.fetch,
      );
      await new Promise((resolve, reject) =>
        server.once("error", reject).listen(0, "127.0.0.1", resolve),
      );
      hostOrigin = "http://127.0.0.1:" + server.address().port;
    }
    const folder = await fs.mkdtemp(
      path.join(os.tmpdir(), "livefire-game-test-"),
    );
    try {
      await fs.cp(
        process.env.LIVEFIRE_TEST_BUILD ||
          path.resolve(__dirname, "fixtures/folder"),
        folder,
        { recursive: true },
      );
      const changed = process.env.LIVEFIRE_TEST_ASSET || "pieces/knight.svg";
      if (!process.env.LIVEFIRE_TEST_ASSET) {
        await fs.mkdir(path.join(folder, "pieces"), { recursive: true });
        await fs.writeFile(
          path.join(folder, changed),
          '<svg xmlns="http://www.w3.org/2000/svg"><rect width="8" height="8"/></svg>',
        );
      }
      const context = await browser.newContext();
      const page = await context.newPage();
      const errors = [];
      page.setDefaultTimeout(45000);
      page.on("pageerror", (e) => errors.push(e.message));
      if (process.env.LIVEFIRE_TEST_SITE_DIST) {
        const { createSiteHost } = await import("../../site/selfhost.mjs");
        const repositoryFetch = globalThis.fetch;
        globalThis.fetch = async (url, init) => {
          const request = new URL(url);
          if (request.origin === settings.assetNode && request.pathname === "/v1/games")
            return Response.json({ items: [] });
          return repositoryFetch(url, init);
        };
        siteServer = createSiteHost({
          ...f.env, PUBLISHER_ORIGIN: app, SITE_DATA: ":memory:",
          SITE_DIST: process.env.LIVEFIRE_TEST_SITE_DIST,
        }, globalThis.fetch);
        await new Promise((resolve, reject) =>
          siteServer.once("error", reject).listen(0, "127.0.0.1", resolve),
        );
        siteOrigin = "http://127.0.0.1:" + siteServer.address().port;
      }
      let state,
        challenge,
        listing,
        manifest,
        key,
        listed = false,
        proofs = 0;
      await context.route("**/*", async (route) => {
        const req = route.request(),
          u = new URL(req.url());
        const cors = {
          "Access-Control-Allow-Origin": app,
          "Access-Control-Allow-Headers": "*",
          "Access-Control-Allow-Methods": "GET,POST,OPTIONS",
          "Access-Control-Expose-Headers": "DPoP-Nonce",
        };
        const send = (json, status = 200) =>
          route.fulfill({ json, status, headers: cors });
        if (req.method() === "OPTIONS")
          return route.fulfill({ status: 204, headers: cors });
        if (
          u.origin === gatewayOrigin ||
          (u.origin === app && u.pathname.startsWith("/api/asset-uploads"))
        ) {
          const isRead = ["GET", "HEAD"].includes(req.method());
          const request = new Request(u, {
            method: req.method(),
            headers: req.headers(),
            body: isRead ? undefined : req.postDataBuffer(),
          });
          const res = operator
            ? await localFetch(hostOrigin + u.pathname + u.search, {
                method: req.method(),
                headers: req.headers(),
                body: isRead ? undefined : req.postDataBuffer(),
              })
            : u.origin === gatewayOrigin
              ? await f.play(request)
              : await f.upload(request);
          return route.fulfill({
            status: res.status,
            body: Buffer.from(await res.arrayBuffer()),
            headers: Object.fromEntries(res.headers),
          });
        }
        if (
          operator &&
          u.origin === settings.assetNode &&
          u.pathname.startsWith("/v1/games")
        ) {
          if (u.pathname === "/v1/games") return send({ items: [] });
          listed = true;
          return send({ game: listing });
        }
        if (u.origin === app) {
          if (siteOrigin) {
            const response = await localFetch(siteOrigin + u.pathname + u.search, {
              method: req.method(), headers: req.headers(),
              body: req.method() === "POST" ? req.postDataBuffer() : undefined,
            });
            if (u.pathname.startsWith("/api/games/") && response.ok) listed = true;
            return route.fulfill({
              status: response.status, headers: Object.fromEntries(response.headers),
              body: Buffer.from(await response.arrayBuffer()),
            });
          }
          if (u.pathname.startsWith("/publish/")) {
            const res = await context.request.get(
              new URL(u.pathname.slice(9) || "index.html", local).href,
            );
            return route.fulfill({ response: res });
          }
          if (u.pathname === "/api/publisher/session")
            return send({ signedIn: false, providers: [] });
          if (u.pathname === "/api/games") return send({ items: [] });
          if (u.pathname.startsWith("/api/games/")) {
            listed = true;
            return send({ game: listing });
          }
        }
        if (u.pathname.endsWith("resolveHandle")) return send({ did });
        if (u.hostname === handle && u.pathname === "/.well-known/did.json")
          return send({
            id: did,
            alsoKnownAs: ["at://" + handle],
            service: [
              {
                id: "#atproto_pds",
                type: "AtprotoPersonalDataServer",
                serviceEndpoint: repo,
              },
            ],
          });
        if (
          u.origin === repo &&
          u.pathname === "/.well-known/oauth-protected-resource"
        )
          return send({ resource: repo, authorization_servers: [issuer] });
        if (
          u.origin === issuer &&
          u.pathname === "/.well-known/oauth-authorization-server"
        )
          return send({
            issuer,
            client_id_metadata_document_supported: true,
            authorization_endpoint: issuer + "/authorize",
            pushed_authorization_request_endpoint: issuer + "/par",
            require_pushed_authorization_requests: true,
            token_endpoint: issuer + "/token",
            revocation_endpoint: issuer + "/revoke",
            scopes_supported: scope.split(" "),
            response_types_supported: ["code"],
            response_modes_supported: ["query"],
            grant_types_supported: ["authorization_code", "refresh_token"],
            token_endpoint_auth_methods_supported: ["none"],
            code_challenge_methods_supported: ["S256"],
            dpop_signing_alg_values_supported: ["ES256"],
          });
        if (u.origin === issuer && u.pathname === "/par") {
          const data = new URLSearchParams(req.postData());
          state = data.get("state");
          challenge = data.get("code_challenge");
          assert.ok(state && challenge);
          assert.equal(data.get("scope"), scope);
          return send(
            {
              request_uri: "urn:ietf:params:oauth:request_uri:fixture",
              expires_in: 90,
            },
            201,
          );
        }
        if (u.origin === issuer && u.pathname === "/authorize")
          return route.fulfill({
            contentType: "text/html",
            body:
              "<script>location.replace(" +
              JSON.stringify(
                app +
                  "/publish/?" +
                  new URLSearchParams({
                    iss: issuer,
                    state,
                    code: "fixture-code",
                  }),
              ) +
              ")</script>",
          });
        if (u.origin === issuer && u.pathname === "/token") {
          assert.equal(
            createHash("sha256")
              .update(new URLSearchParams(req.postData()).get("code_verifier"))
              .digest("base64url"),
            challenge,
          );
          return send({
            token_type: "DPoP",
            access_token: "fixture-write",
            refresh_token: "fixture-refresh",
            scope,
            sub: did,
            expires_in: 3600,
          });
        }
        if (u.origin === issuer && u.pathname === "/revoke") return send({});
        if (u.origin === repo && u.pathname.includes("/xrpc/")) {
          assert.equal(req.headers().authorization, "DPoP fixture-write");
          const [h, p, s] = req.headers().dpop.split(".");
          const { jwk } = JSON.parse(Buffer.from(h, "base64url"));
          const claims = JSON.parse(Buffer.from(p, "base64url"));
          assert.ok(
            verify(
              "sha256",
              Buffer.from(h + "." + p),
              {
                key: createPublicKey({ key: jwk, format: "jwk" }),
                dsaEncoding: "ieee-p1363",
              },
              Buffer.from(s, "base64url"),
            ),
          );
          assert.equal(claims.htm, req.method());
          assert.equal(claims.htu, repo + u.pathname);
          proofs++;
          const method = u.pathname.split(".").pop();
          if (method === "uploadBlob")
            return send({ blob: await f.blob(did, req.postDataBuffer()) });
          if (method === "getRecord") {
            const held = f.loadRecord(u);
            return held ? send(held) : send({ error: "RecordNotFound" }, 400);
          }
          const body = req.postDataJSON();
          assert.equal(body.repo, did);
          if (method === "deleteRecord") {
            f.records.delete(f.uri(did, body.collection, body.rkey));
            if (body.collection !== grantCollection) listing = null;
            return send({});
          }
          const row = await f.row(body);
          if (body.collection === grantCollection) return send(row);
          if (body.collection.endsWith(".build")) manifest = row;
          else {
            listing = row;
            key = body.rkey;
          }
          return send(row);
        }
        console.error("Unexpected fixture request", u.origin + u.pathname);
        return route.abort();
      });
      await page.goto(app + "/publish/?start=idea");
      await page.fill("#atHandle", handle);
      await page.click("#atLogin button");
      try {
        await page.locator("#pitch").waitFor();
      } catch (e) {
        throw Error(
          "Callback did not open editor. " +
            new URL(page.url()).pathname +
            " " +
            (await page.locator("body").innerText()).slice(0, 1200) +
            " " +
            errors.join(","),
        );
      }
      assert.equal(await page.locator("#accountSummary").textContent(), did);
      await page.click("#toListing");
      await page.fill("#name", "Federated fixture");
      await page.setInputFiles("#buildFolder", folder);
      await page.click("#uploadBuild");
      await page.getByText("Build uploaded.", { exact: false }).waitFor();
      assert.ok(manifest.uri.startsWith("at://" + did + "/"));
      await page.getByRole("button", { name: "Review listing" }).click();
      await page.check("#played");
      await page.click("#publish");
      await page.getByText("Listed", { exact: true }).waitFor();
      assert.ok(listed && proofs >= 5);
      assert.ok(listing.value.playUrl.includes("/g/" + did + "/" + key + "/"));
      assert.ok(
        manifest.value.assets.uri.startsWith("at://" + assetServiceDid + "/"),
      );
      const stable = listing.value.playUrl,
        oldBuild = manifest.uri,
        initialCode = f.metrics.codeWrites,
        initialAssets = f.metrics.assetWrites;
      const firstAsset = await fs.readFile(path.join(folder, changed));
      const replacement = process.env.LIVEFIRE_TEST_REPLACEMENT
        ? await fs.readFile(
            path.join(folder, process.env.LIVEFIRE_TEST_REPLACEMENT),
          )
        : Buffer.from(
            '<svg xmlns="http://www.w3.org/2000/svg"><circle r="4"/></svg>',
          );
      assert.notDeepEqual(firstAsset, replacement);
      await fs.writeFile(path.join(folder, changed), replacement);
      await page.click("#edit");
      await page.setInputFiles("#buildFolder", folder);
      await page.click("#uploadBuild");
      await page.getByText("Build uploaded.", { exact: false }).waitFor();
      await page.getByRole("button", { name: "Review listing" }).click();
      await page.check("#played");
      await page.click("#publish");
      await page.getByText("Listed", { exact: true }).waitFor();
      assert.equal(listing.value.playUrl, stable);
      assert.notEqual(manifest.uri, oldBuild);
      assert.equal(f.metrics.codeWrites, initialCode);
      assert.ok(f.metrics.assetWrites <= initialAssets + 1);
      const served = await f.play(new Request(stable + "files/" + changed));
      assert.equal(served.status, 200);
      assert.deepEqual(Buffer.from(await served.arrayBuffer()), replacement);
      await page.click("#edit");
      if (process.env.LIVEFIRE_ASSET_CAPTURE) {
        await page.locator("#downloadRelease").scrollIntoViewIfNeeded();
        await page.screenshot({ path: process.env.LIVEFIRE_ASSET_CAPTURE });
      }
      const download = page.waitForEvent("download");
      await page.click("#downloadRelease");
      const zip = unzipSync(
        new Uint8Array(await fs.readFile(await (await download).path())),
      );
      const inventory = await (
        await f.play(new Request(stable + "release.json"))
      ).json();
      for (const file of inventory.files)
        assert.deepEqual(
          Buffer.from(zip[file.path]),
          await fs.readFile(path.join(folder, file.path)),
        );
      assert.equal(
        JSON.parse(new TextDecoder().decode(zip["livefire.json"])).entry,
        inventory.entry,
      );
      console.log(
        "Two repositories, stable release update, unchanged code reused, verified ZIP export of " +
          inventory.files.length +
          " files.",
      );
      await page.reload();
      await page.locator("#publisherView").waitFor();
      assert.equal(await page.locator("#accountSummary").textContent(), did);
      await page.click("#accountOut");
      await page.locator("#atHandle").waitFor();
      assert.deepEqual(errors, []);
      if (siteOrigin) {
        const directory = await localFetch(siteOrigin).then((response) => response.text());
        assert.match(directory, /data-rendered="true"/);
        assert.match(directory, /Federated fixture/);
      }
      console.log(
        "External did:web OAuth callback, PKCE, DPoP proofs, actual browser upload, catalog publication, discovery, reload and sign-out passed.",
      );
    } finally {
      if (siteServer) await new Promise((resolve) => siteServer.close(resolve));
      if (server) await new Promise((resolve) => server.close(resolve));
      await fs.rm(folder, { recursive: true, force: true });
    }
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
