import assert from "node:assert/strict";
import { test } from "node:test";
import { GameRoom } from "./worker.mjs";

test("a room preserves the winning update and rejects stale or oversized writes", async () => {
  const values = new Map();
  const storage = {
    get: (key) => values.get(key),
    put: (key, value) => values.set(key, value),
    transaction: (action) => action(storage),
  };
  const room = new GameRoom({ storage });
  const url = "https://games.example/room/test";
  const get = () => room.fetch(new Request(url));
  const put = (version, state) =>
    room.fetch(
      new Request(url, {
        method: "PUT",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ version, state }),
      }),
    );
  assert.deepEqual(await (await get()).json(), { version: 0, state: null });
  assert.equal((await put(0, { move: 1 })).status, 200);
  const stale = await put(0, { move: 2 });
  assert.equal(stale.status, 409);
  assert.deepEqual(await stale.json(), { version: 1, state: { move: 1 } });
  assert.equal((await put(1, "x".repeat(16384))).status, 413);
  const reopened = new GameRoom({ storage });
  assert.deepEqual(await (await reopened.fetch(new Request(url))).json(), {
    version: 1,
    state: { move: 1 },
  });
});
