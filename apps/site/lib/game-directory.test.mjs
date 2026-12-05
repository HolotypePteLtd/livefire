import { test } from "node:test";
import assert from "node:assert/strict";
import { renderDirectory } from "./game-directory.mjs";

test("directory uses the requested tag and cursor and links to the next page", async () => {
  const render = await renderDirectory(
    new URL("https://site.test/?tag=co-op&cursor=first"),
    async (api) => {
      assert.equal(api.origin, "https://site.test");
      assert.equal(api.pathname, "/api/games");
      assert.equal(api.searchParams.get("tag"), "co-op");
      assert.equal(api.searchParams.get("cursor"), "first");
      return Response.json({
        items: [
          {
            record: {
              name: "Fish & Chips",
              playUrl: "https://game.test/",
              tags: ["co-op"],
            },
          },
        ],
        cursor: "next",
      });
    },
  );
  assert.match(render, /Play Fish &amp; Chips/);
  assert.match(render, /href="\/\?tag=co-op&amp;cursor=next"/);
});

test("only web links and escaped catalog text reach the storefront", async () => {
  const items = [
    { record: { name: "Hidden game", playUrl: "file:///draft" } },
    {
      record: {
        name: "<demo>",
        playUrl: "https://game.test/",
        spectateUrl: "data:text/plain,no",
      },
    },
  ];
  const render = await renderDirectory(new URL("https://site.test/"), () =>
    Response.json({ items }),
  );
  assert.match(render, /Play &lt;demo&gt;/);
  assert.doesNotMatch(render, /Hidden game|data:text|<demo>/);
});

test("an empty catalog and an unavailable catalog have distinct states", async () => {
  const url = new URL("https://site.test/?tag=puzzle");
  assert.match(
    await renderDirectory(url, () => Response.json({ items: [] })),
    /no published games with this tag/,
  );
  const failed = await renderDirectory(
    url,
    () => new Response(null, { status: 503 }),
  );
  assert.match(failed, /temporarily unavailable/);
  assert.match(failed, /href="\/\?tag=puzzle"/);
});
