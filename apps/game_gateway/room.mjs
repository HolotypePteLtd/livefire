// A room is shared by holders of its random 256-bit invitation. Each game and
// preview has its own namespace. Version checks serialize concurrent moves.
const limit = 16 * 1024;
const headers = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Methods": "GET, PUT, OPTIONS",
  "Access-Control-Allow-Headers": "Content-Type",
  "Cache-Control": "no-store",
  "Cross-Origin-Resource-Policy": "cross-origin",
};
export class GameRoom {
  constructor(ctx) {
    this.storage = ctx.storage;
  }

  async fetch(request) {
    const respond = (body, status = 200) =>
      Response.json(body, { status, headers });
    if (request.method === "OPTIONS")
      return new Response(null, { status: 204, headers });
    const initial = { version: 0, state: null };
    if (request.method === "GET")
      return respond((await this.storage.get("game")) ?? initial);
    if (request.method !== "PUT")
      return respond({ error: "Use GET or PUT." }, 405);
    if (!request.headers.get("content-type")?.startsWith("application/json"))
      return respond({ error: "Expected JSON." }, 415);
    const reader = request.body?.getReader();
    if (!reader) return respond({ error: "Missing state." }, 400);
    const bytes = new Uint8Array(limit);
    let size = 0;
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      if (size + value.length > limit) {
        await reader.cancel();
        return respond({ error: "Room state exceeds 16 KiB." }, 413);
      }
      bytes.set(value, size);
      size += value.length;
    }
    let body;
    try {
      body = JSON.parse(new TextDecoder().decode(bytes.subarray(0, size)));
    } catch {
      return respond({ error: "Invalid JSON." }, 400);
    }
    if (
      !Number.isSafeInteger(body?.version) ||
      body.version < 0 ||
      !Object.hasOwn(body, "state")
    )
      return respond({ error: "Expected version and state." }, 400);
    const result = await this.storage.transaction(async (txn) => {
      const current = (await txn.get("game")) ?? initial;
      if (current.version !== body.version)
        return { status: 409, value: current };
      const next = { version: current.version + 1, state: body.state };
      await txn.put("game", next);
      return { status: 200, value: next };
    });
    return respond(result.value, result.status);
  }
}
