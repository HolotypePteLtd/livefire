import {
  validDid,
  publisherPds,
  fetchWithoutRedirects,
  publicBytes,
} from "../../game_gateway/identity.mjs";
import {
  catalog,
  validRecordCid,
  validBlobCid,
} from "../../game_gateway/manifest.mjs";
import { nodeOrigin, pdsOrigin } from "../../game_gateway/hosting-config.mjs";
const tid = /^[2-7a-z]{13}$/;
const reply = (body, status = 200) =>
  Response.json(body, { status, headers: { "Cache-Control": "no-store" } });
function safeURL(value) {
  try {
    const u = new URL(value);
    return u.protocol === "https:" && !u.username && !u.password;
  } catch {
    return false;
  }
}
async function inspect(did, rkey, env) {
  const transport = env.PUBLIC_FETCH ?? fetch;
  const pds = await publisherPds(did, transport);
  if (pds === (env.ASSET_PDS_ORIGIN ?? pdsOrigin)) return { hosted: true };
  const rpc = new URL("/xrpc/com.atproto.repo.getRecord", pds);
  rpc.search = new URLSearchParams({ repo: did, collection: catalog, rkey });
  const res = await fetchWithoutRedirects(rpc, {
    signal: AbortSignal.timeout(7000),
  }, transport);
  if (res.status === 404) return { game: null };
  const row = JSON.parse(
    new TextDecoder().decode(await publicBytes(res, 128 * 1024)),
  );
  if (res.status === 400 && row.error === "RecordNotFound")
    return { game: null };
  if (!res.ok) throw Error("Publisher repository unavailable.");
  const uri = "at://" + did + "/" + catalog + "/" + rkey;
  if (row.uri !== uri || !validRecordCid(row.cid))
    throw Error("Unexpected repository reply.");
  const v = row.value;
  if (
    v?.$type !== catalog ||
    typeof v.name !== "string" ||
    !v.name.trim() ||
    v.name.length > 64 ||
    !safeURL(v.playUrl) ||
    (v.tagline != null &&
      (typeof v.tagline !== "string" || v.tagline.length > 160)) ||
    (v.tags != null &&
      (!Array.isArray(v.tags) ||
        v.tags.length > 8 ||
        v.tags.some((t) => typeof t !== "string" || t.length > 24)))
  )
    return { game: null };
  const blob = (image) =>
    validBlobCid(image?.ref?.$link) &&
    ["image/png", "image/jpeg", "image/webp"].includes(image.mimeType)
      ? pds +
        "/xrpc/com.atproto.sync.getBlob?" +
        new URLSearchParams({ did, cid: image.ref.$link })
      : null;
  return {
    game: {
      uri,
      did,
      rkey,
      cid: row.cid,
      record: v,
      name: v.name,
      iconUrl: blob(v.icon),
      screenshots: Array.isArray(v.screenshots)
        ? v.screenshots.slice(0, 8).map(blob).filter(Boolean)
        : [],
      playingNow: 0,
    },
  };
}
function nativeFetch(suffix, env) {
  const origin = env.ASSET_NODE_ORIGIN ?? nodeOrigin;
  return fetchWithoutRedirects(origin + "/v1/games" + suffix, {
    signal: AbortSignal.timeout(7500),
  });
}
export async function syncGame(db, did, rkey, env = {}) {
  if (!validDid(did) || !tid.test(rkey))
    return reply({ error: "Invalid game address." }, 400);
  const prior = await db
    .prepare("SELECT revision FROM external_games WHERE did=? AND rkey=?")
    .bind(did, rkey)
    .first();
  const { game, hosted: local } = await inspect(did, rkey, env);
  if (game)
    await db
      .prepare(
        "INSERT INTO external_games(did,rkey,revision) VALUES(?,?,?) ON CONFLICT(did,rkey) DO UPDATE SET revision=excluded.revision",
      )
      .bind(did, rkey, crypto.randomUUID())
      .run();
  else if (prior)
    await db
      .prepare(
        "DELETE FROM external_games WHERE did=? AND rkey=? AND revision=?",
      )
      .bind(did, rkey, prior.revision)
      .run();
  return local
    ? nativeFetch("/" + encodeURIComponent(did) + "/" + rkey, env)
    : reply({ game }, game ? 200 : 404);
}
export async function directoryPage(db, query, env = {}) {
  const token = query.get("cursor") || "",
    tag = query.get("tag") || "",
    limit = Math.max(1, Math.min(Number(query.get("limit")) || 24, 50));
  if (token.length > 512 || tag.length > 24)
    return reply({ error: "Invalid directory query." }, 400);
  const params = new URLSearchParams({ limit: String(limit) });
  if (tag) params.set("tag", tag);
  if (token.startsWith("n.")) {
    params.set("cursor", token.slice(2));
  } else {
    if (token && !/^e\.[1-9][0-9]{0,15}$/.test(token))
      return reply({ error: "Invalid cursor." }, 400);
    const count = Math.min(limit, 8);
    const { results } = await db
      .prepare(
        "SELECT seq,did,rkey FROM external_games WHERE seq<? ORDER BY seq DESC LIMIT ?",
      )
      .bind(token ? Number(token.slice(2)) : Number.MAX_SAFE_INTEGER, count + 1)
      .all();
    const items = [];
    for (const result of await Promise.all(
      results.slice(0, count).map(async (row) => {
        try {
          return (await inspect(row.did, row.rkey, env)).game;
        } catch {
          return null;
        }
      }),
    ))
      if (
        result &&
        (!tag ||
          result.record.tags?.some(
            (t) => t.toLowerCase() === tag.toLowerCase(),
          ))
      )
        items.push(result);
    if (results.length > count)
      return reply({ items, cursor: "e." + results[count - 1].seq });
    if (items.length === limit) return reply({ items, cursor: "n." });
    if (items.length) {
      params.set("limit", String(limit - items.length));
      const res = await nativeFetch("?" + params, env);
      if (!res.ok) return reply({ items, cursor: "n." });
      const page = await res.json();
      return reply({
        items: [...items, ...page.items],
        cursor: page.cursor ? "n." + page.cursor : null,
      });
    }
  }
  if (params.get("cursor") === "") params.delete("cursor");
  const res = await nativeFetch("?" + params, env);
  if (!res.ok) return res;
  const page = await res.json();
  return reply({ ...page, cursor: page.cursor ? "n." + page.cursor : null });
}
export async function gameDetail(db, did, rkey, env = {}) {
  if (!validDid(did) || !tid.test(rkey))
    return reply({ error: "Invalid game address." }, 400);
  const row = await db
    .prepare("SELECT seq FROM external_games WHERE did=? AND rkey=?")
    .bind(did, rkey)
    .first();
  if (row) {
    const result = await inspect(did, rkey, env);
    if (!result.hosted)
      return reply({ game: result.game }, result.game ? 200 : 404);
  }
  return nativeFetch("/" + encodeURIComponent(did) + "/" + rkey, env);
}
