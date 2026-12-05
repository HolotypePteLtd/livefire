const headers = {
  "Cache-Control": "no-store",
  "Referrer-Policy": "no-referrer",
  "X-Content-Type-Options": "nosniff",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'; base-uri 'none'",
};
const json = (data, status) => Response.json(data, { status, headers });
const message = (title, detail, status) => new Response(
  `<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${title}</title><main><h1>${title}</h1><p>${detail}</p></main></html>`,
  { status, headers: { ...headers, "Content-Type": "text/html; charset=utf-8" } },
);
const hex = (bytes) => Array.from(new Uint8Array(bytes), b => b.toString(16).padStart(2, "0")).join("");
const hash = async (token) => hex(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(token)));
const validState = (s) => typeof s === "string" && /^[a-zA-Z0-9_-]{22,128}$/.test(s);

export async function handleHandoff(request, action, db) {
  const now = Math.floor(Date.now() / 1000);
  if (action === "start" && request.method === "POST") {
    const length = Number(request.headers.get("Content-Length"));
    if (!length || length > 2048) return json({ error: "Expected a small JSON request" }, 400);
    const input = await request.json().catch(() => null);
    const issuer = URL.canParse(input?.issuer) ? new URL(input.issuer) : null;
    if (!validState(input?.state) || issuer?.protocol !== "https:" ||
        issuer.username || issuer.password || issuer.search || issuer.hash) return json({ error: "Invalid request" }, 400);
    const token = hex(crypto.getRandomValues(new Uint8Array(32)));
    const [, inserted] = await db.batch([
      db.prepare("DELETE FROM agent_handoffs WHERE expires <= ?").bind(now),
      db.prepare(`INSERT OR IGNORE INTO agent_handoffs(state,issuer,poll_hash,expires)
        SELECT ?,?,?,? WHERE (SELECT count(*) FROM agent_handoffs) < 4096`)
        .bind(input.state, input.issuer, await hash(token), now + 600),
    ]);
    if (!inserted.meta.changes) return json({ error: "Could not start handoff. Try again shortly." }, 409);
    return json({ pollToken: token }, 201);
  }
  if (action === "callback" && request.method === "GET") {
    const q = new URL(request.url).searchParams;
    const state = q.get("state"), code = q.get("code"), error = q.get("error"), iss = q.get("iss");
    const invalid = () => message("Approval link unavailable", "Return to your agent and request a fresh link.", 400);
    if (!validState(state) || !!code === !!error || (code || error).length > 2048 ||
        (code && !iss) || ["state","code","error","iss"].some(k => q.getAll(k).length > 1)) return invalid();
    const result = JSON.stringify(error ? { state, error } : { state, iss, code });
    const saved = await db.prepare(`UPDATE agent_handoffs SET result=?
      WHERE state=? AND expires>? AND (? IS NULL OR issuer=?) AND (result IS NULL OR result=?)`)
      .bind(result, state, now, iss, iss, result).run();
    if (!saved.meta.changes) return invalid();
    return error ? message("Approval declined", "You can return to your agent.", 200)
      : message("Approval received", "Return to your agent. It will upload your creation and give you its record address.", 200);
  }
  if (action === "poll" && request.method === "POST") {
    const token = /^Bearer ([0-9a-f]{64})$/.exec(request.headers.get("Authorization") || "")?.[1];
    if (!token) return json({ error: "Missing handoff token" }, 401);
    const key = await hash(token);
    // Only the process that holds the poll secret can take a completed response.
    const [completed, pending] = await db.batch([
      db.prepare("DELETE FROM agent_handoffs WHERE poll_hash=? AND expires>? AND result IS NOT NULL RETURNING result").bind(key, now),
      db.prepare("SELECT 1 FROM agent_handoffs WHERE poll_hash=? AND expires>?").bind(key, now),
    ]);
    if (completed.results.length) return json(JSON.parse(completed.results[0].result), 200);
    return pending.results.length ? json({ pending: true }, 202) : json({ error: "Handoff unavailable" }, 410);
  }
  return json({ error: "Unknown handoff operation" }, 404);
}
