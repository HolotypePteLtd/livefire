// Run against the locally served publisher. API routes are isolated fixtures.
const assert = require("node:assert/strict");
const { chromium } = require("playwright");
const base = new URL(process.argv[2] || "http://127.0.0.1:8899");
assert.equal(base.hostname, "127.0.0.1");
const did = "did:plc:abcdefghijklmnopqrstuvwx",
  collection = "sg.com.holotype.game.catalog";
(async () => {
  const { fileCid } = await import("../../game_gateway/build/release_rules.mjs");
  const browser = await chromium.launch({
    channel: process.env.CHROME_CHANNEL || "chrome",
  });
  try {
    const ctx = await browser.newContext({
      viewport: { width: 1280, height: 980 },
    });
    let online = false,
      indexed = false,
      accountCount = 0,
      writes = 0,
      record = null,
      deletion = null;
    const signedIn = new WeakSet();
    const address = "studio@example.com";
    const code = "62481357";
    let handle,
      blobWrites = 0,
      buildWrites = 0;
    const fixture = async (route) => {
      const u = new URL(route.request().url()),
        path = u.pathname;
      if (path === "/.well-known/livefire-hosting")
        return route.fulfill({
          headers: { "access-control-allow-origin": base.origin },
          json: { service: "livefire-game-gateway", services: [] },
        });
      if (u.origin !== base.origin) return route.abort();
      const send = (json, status = 200) => route.fulfill({ json, status });
      if (path === "/v1/games")
        return send(
          online ? { items: [] } : { error: "unavailable" },
          online ? 200 : 401,
        );
      if (path.startsWith("/v1/games/"))
        return indexed && record
          ? send({ game: record })
          : send({ error: "not_found" }, 404);
      if (path.startsWith("/api/publisher/")) {
        const context = route.request().frame().page().context();
        const authenticated = signedIn.has(context);
        switch (path.split("/").pop()) {
          case "session":
            return send({
              providers: ["email"],
              signedIn: authenticated,
              hostedDid: authenticated && handle ? did : undefined,
            });
          case "email":
            assert.equal(route.request().postDataJSON().email, address);
            return send({ ok: true });
          case "verify": {
            const input = route.request().postDataJSON();
            if (input.email !== address || input.code !== code)
              return send({ error: "Invalid code." }, 401);
            signedIn.add(context);
            return send({ ok: true });
          }
          case "logout":
            signedIn.delete(context);
            return send({ ok: true });
          case "preference":
            return send({}, authenticated ? 200 : 401);
          case "repository":
            if (!authenticated) return send({}, 401);
            if (!handle) {
              assert.equal(
                route.request().postDataJSON().handle,
                "pond-studio",
              );
              handle = "pond-studio.pds.holotype.com.sg";
              accountCount++;
            }
            return send({
              did,
              handle,
              pdsUrl: base.origin,
              accessJwt: "pds_test",
            });
          default:
            throw Error("Unexpected publisher API");
        }
      }
      if (path.endsWith(".listRecords")) {
        assert.equal(u.searchParams.get("repo"), did);
        return send({ records: record ? [record] : [] });
      }
      if (path.endsWith(".getBlob")) return route.fulfill({ status: 204 });
      if (path.endsWith(".getRecord"))
        return record ? send(record) : send({ error: "RecordNotFound" }, 400);
      if (path.startsWith("/xrpc/")) {
        assert.equal(
          route.request().headers().authorization,
          "Bearer pds_test",
        );
        if (path.endsWith(".uploadBlob")) {
          blobWrites++;
          const bytes = route.request().postDataBuffer();
          return send({
            blob: {
              $type: "blob",
              ref: { $link: await fileCid(bytes) },
              mimeType: "image/png",
              size: bytes.length,
            },
          });
        }
        const body = route.request().postDataJSON();
        if (body.collection === "sg.com.holotype.game.build") {
          assert.equal(body.repo, did);
          buildWrites++;
          return send({
            uri: "at://" + did + "/" + body.collection + "/" + body.rkey,
            cid: "bafyreia" + "a".repeat(51),
          });
        }
        assert.equal(body.collection, collection);
        assert.equal(body.repo, did);
        if (path.endsWith(".deleteRecord")) {
          assert.equal(body.swapRecord, record.cid);
          deletion = body.rkey;
          record = null;
          return send({});
        }
        if (!path.endsWith(".createRecord") && !path.endsWith(".putRecord"))
          throw Error("Unexpected XRPC method");
        if (record && body.swapRecord !== record.cid)
          return send({ error: "InvalidSwap" }, 400);
        if (record) assert.equal(body.rkey, record.uri.split("/").at(-1));
        writes++;
        record = {
          uri: "at://" + did + "/" + collection + "/" + body.rkey,
          cid: "bafyre" + "i" + "a".repeat(50) + "abcdefghijklmnopqrstuvwxyz"[writes] + "a",
          value: body.record,
        };
        return send({ uri: record.uri, cid: record.cid });
      }
      return route.continue();
    };
    await ctx.route("**/*", fixture);
    let p = await ctx.newPage();
    const errors = [];
    p.on("pageerror", (e) => errors.push(e.message));
    const publisher = base.origin + "/?node=" + encodeURIComponent(base.origin);
    async function atSignIn(page) {
      await page.locator("#accountGate").waitFor();
      await page.getByRole("button", { name: "Continue with email" }).waitFor();
      assert.equal(
        await page
          .locator("#accountFile, #accountPassword, #accountDownload")
          .count(),
        0,
      );
      assert.equal(
        await page.getByText(/device account|recovery file/i).count(),
        0,
      );
      assert.equal(await page.title(), "Sign in to publish · Livefire");
      assert.ok(await page.locator("#publisherView").isHidden());
      assert.ok(await page.locator("#name").isHidden());
      assert.ok(await page.locator("#listingPreview").isHidden());
      assert.ok(await page.locator("#buildFolder").isHidden());
    }
    async function signInWithEmail(page) {
      await atSignIn(page);
      await page.getByRole("button", { name: "Continue with email" }).click();
      await page.fill("#loginEmail", address);
      await page.getByRole("button", { name: "Send sign-in code" }).click();
      await page.fill("#loginCode", code);
      await page.getByRole("button", { name: "Verify code" }).click();
    }
    async function editorReady(page) {
      await page.locator("#publisherView").waitFor();
      assert.ok(await page.locator("#accountGate").isHidden());
    }
    const savedId = "previously-saved";
    await ctx.addInitScript(
      ({ origin, id }) => {
        if (location.origin !== origin) return;
        const key = "livefire.listing." + origin + "|" + id;
        if (localStorage.getItem(key)) return;
        localStorage.setItem(
          key,
          JSON.stringify({
            id,
            step: "listing",
            pitch: "",
            multiplayer: false,
            name: "Previously saved game",
            tagline: "A saved tagline",
            tags: "Strategy",
            url: "",
            art: null,
            owner: null,
            key: null,
            cid: null,
          }),
        );
        localStorage.setItem(
          key + "-other",
          JSON.stringify({
            id: id + "-other",
            owner: "did:plc:anotherpublisher",
            name: "Someone else's draft",
          }),
        );
        sessionStorage.setItem("livefire.activeListing." + origin, id);
      },
      { origin: base.origin, id: savedId },
    );
    await p.goto(publisher);
    await atSignIn(p);
    assert.equal(accountCount, 0);
    assert.equal(writes, 0);
    assert.deepEqual(await p.locator("#drafts option").allTextContents(), []);
    if (process.env.GATE_CAPTURE)
      await p.screenshot({ path: process.env.GATE_CAPTURE });
    await signInWithEmail(p);
    await p.locator("#hostedSetup").waitFor();
    assert.equal(accountCount, 0);
    await p.fill("#hostedHandle", "pond-studio");
    await p.getByRole("button", { name: "Create my hosted publisher" }).click();
    await p
      .getByText("Publishing as @pond-studio.pds.holotype.com.sg")
      .waitFor();
    assert.equal(writes, 0);

    await p.locator("#name").waitFor();
    assert.equal(await p.locator("#previewName").innerText(), "Your game");
    assert.equal(await p.inputValue("#name"), "");
    assert.ok(
      !(await p.locator("#drafts option").allTextContents()).includes(
        "Someone else's draft",
      ),
    );
    await p.selectOption("#drafts", savedId);
    assert.equal(
      await p.locator("#previewName").innerText(),
      "Previously saved game",
    );
    await p.reload();
    await editorReady(p);
    await p.locator("#name").waitFor();
    assert.equal(await p.inputValue("#drafts"), savedId);
    assert.equal(await p.inputValue("#name"), "Previously saved game");
    await p.goto(
      base.origin + "/index.html?node=" + encodeURIComponent(base.origin),
    );
    await editorReady(p);
    await p.locator("#name").waitFor();
    for (const id of ["name", "url", "tagline", "tags"])
      assert.equal(await p.inputValue("#" + id), "");
    assert.ok(await p.locator("#image").isHidden());
    assert.equal(writes, 0);
    if (process.env.CAPTURE)
      await p.screenshot({ path: process.env.CAPTURE, fullPage: true });
    const title = "Lily Pad Rally";
    await p.fill("#name", title);
    await p.fill("#tagline", "Race to the far side of the pond.");
    await p.fill("#tags", "Racing, Multiplayer");
    await p.getByText("Use an existing game link", { exact: true }).click();
    await p.fill("#url", "https://games.example/lily-pad/");
    await p.locator("#art").setInputFiles({
      name: "cover.png",
      mimeType: "image/png",
      buffer: Buffer.from(
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jN1IAAAAASUVORK5CYII=",
        "base64",
      ),
    });
    await p.locator("#image:not([hidden])").waitFor();
    await p.getByRole("button", { name: "Review listing" }).click();
    await p
      .getByText("The public directory is unavailable.", { exact: false })
      .waitFor();
    assert.equal(accountCount, 1);
    assert.equal(await p.locator("#publish").isDisabled(), true);
    online = true;
    await p.getByText("Retry connection").click();
    await p.check("#played");
    await p.click("#publish");
    await p.getByText("Written to repository", { exact: true }).waitFor();
    const original = record.uri;
    assert.equal(record.value.name, title);
    assert.equal(record.value.playUrl, "https://games.example/lily-pad/");
    assert.equal(record.value.icon.mimeType, "image/png");
    indexed = true;
    await p.getByText("Listed", { exact: true }).waitFor();
    await p.reload();
    await editorReady(p);
    await p.getByText("Listed", { exact: true }).waitFor();
    await p.click("#accountOut");
    await atSignIn(p);
    const fresh = await browser.newContext({
      viewport: { width: 390, height: 844 },
    });
    await fresh.route("**/*", fixture);
    p = await fresh.newPage();
    p.on("pageerror", (e) => errors.push(e.message));
    await p.goto(publisher);
    await atSignIn(p);
    await signInWithEmail(p);
    await editorReady(p);
    assert.equal(await p.locator("#accountSummary").innerText(), did);
    record.value.description = "Other catalog fields survive an edit.";
    await p.click("#publishedLoad");
    await p.getByRole("button", { name: title, exact: true }).click();
    await p.fill("#tagline", "A new season.");
    await p.getByRole("button", { name: "Review listing" }).click();
    await p.check("#played");
    await p.click("#publish");
    await p.getByText("Listed", { exact: true }).waitFor();
    assert.equal(writes, 2);
    assert.equal(record.uri, original);
    assert.equal(record.value.tagline, "A new season.");
    assert.equal(
      record.value.description,
      "Other catalog fields survive an edit.",
    );
    assert.equal(record.value.icon.mimeType, "image/png");
    assert.equal(accountCount, 1);
    await p.getByText("Remove listing", { exact: true }).click();
    await p.click("#remove");
    await p
      .getByText("Listing removed from your repository.", { exact: false })
      .waitFor();
    assert.equal(record, null);
    assert.equal(deletion, original.split("/").at(-1));
    await p.setViewportSize({ width: 390, height: 844 });
    assert.ok(
      await p.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
    );
    if (process.env.MOBILE_CAPTURE)
      await p.screenshot({ path: process.env.MOBILE_CAPTURE, fullPage: true });
    await p.click("#accountOut");
    await signInWithEmail(p);
    await editorReady(p);
    assert.equal(blobWrites, 1);
    assert.equal(buildWrites, 0);
    const fixtureFolder = require("node:path").resolve(__dirname, "fixtures/folder");
    await p.setInputFiles("#buildFolder", fixtureFolder);
    await p.click("#uploadBuild");
    await p
      .getByText("Build uploaded. Open the preview", { exact: false })
      .waitFor();
    assert.equal(blobWrites, 3);
    assert.equal(buildWrites, 1);
    assert.equal(writes, 2);
    const accountsBeforeIdea = accountCount;
    await p.context().grantPermissions(["clipboard-read", "clipboard-write"], {
      origin: base.origin,
    });
    await p.goto(
      base.origin + "/?node=" + encodeURIComponent(base.origin) + "&start=idea",
    );
    await editorReady(p);
    await p.locator("#pitch").waitFor();
    assert.ok(await p.locator("#url").isHidden());
    assert.ok(await p.locator("#copyBrief").isDisabled());
    const idea = "Race tiny frogs to a lily pad";
    await p.fill("#pitch", idea);
    await p.check("#multiplayer");
    await p.click("#copyBrief");
    await p.getByText("Prompt copied.", { exact: false }).waitFor();
    const copied = await p.evaluate(() => navigator.clipboard.readText());
    assert.ok(
      copied.includes(idea) && copied.includes("two local browser tabs"),
    );
    await p.reload();
    await editorReady(p);
    assert.equal(await p.inputValue("#pitch"), idea);
    assert.ok(await p.locator("#multiplayer").isChecked());
    assert.ok(
      await p.evaluate(
        () => document.documentElement.scrollWidth <= innerWidth,
      ),
    );
    if (process.env.IDEA_CAPTURE) {
      await p.setViewportSize({ width: 1280, height: 980 });
      await p.reload();
      await editorReady(p);
      await p.locator("#pitch").waitFor();
      await p.screenshot({ path: process.env.IDEA_CAPTURE, fullPage: true });
    }
    await p.click("#toListing");
    await p.locator("#buildFolder").waitFor();
    assert.equal(await p.inputValue("#url"), "");
    await p.click("#toIdea");
    assert.equal(await p.inputValue("#pitch"), idea);
    assert.equal(accountCount, accountsBeforeIdea);
    assert.equal(writes, 2);
    assert.deepEqual(errors, []);
    console.log(
      "Passed sign-in before editor load, sign-out, draft resumption, email sign-in, hosted handle selection, cross-browser ownership, editing, removal, upload gating and mobile layout.",
    );
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
