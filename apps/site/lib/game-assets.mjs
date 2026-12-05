// Only this service holds the Livefire asset account credential. A publisher
// grants one short-lived upload plan by writing a proof in their own repo.
import {
  publicBytes,
  publisherPds,
  validDid,
  fetchWithoutRedirects,
} from "../../game_gateway/identity.mjs";
import {
  assetCollection,
  assetPlan,
  assetPlanKey,
  validBlobCid,
  fileCid,
  grantCollection,
  maxManifest,
  validRecordCid,
  sha256Hex,
} from "../../game_gateway/manifest.mjs";
import { assetPds, assetToken } from "./asset-identity.mjs";
const anchor = "sg.com.holotype.game.assetBlob";
const epoch = () => Math.floor(Date.now() / 1000);
const reply = (data, status = 200) =>
  Response.json(data, { status, headers: { "Cache-Control": "no-store" } });
function reject(message, status = 400) {
  throw Object.assign(Error(message), { status });
}
async function json(response, limit = maxManifest + 16384) {
  return JSON.parse(
    new TextDecoder().decode(await publicBytes(response, limit)),
  );
}
async function lookup(pds, did, collection, rkey, transport = fetch) {
  const url = new URL("/xrpc/com.atproto.repo.getRecord", pds);
  url.search = new URLSearchParams({ repo: did, collection, rkey });
  const res = await fetchWithoutRedirects(
    url,
    {
      signal: AbortSignal.timeout(12000),
    },
    transport,
  );
  if (res.status === 404) return null;
  const row = await json(res);
  if (res.status === 400 && row.error === "RecordNotFound") return null;
  if (
    !res.ok ||
    row.uri !== "at://" + did + "/" + collection + "/" + rkey ||
    !validRecordCid(row.cid) ||
    row.value?.$type !== collection
  )
    throw Error("Unexpected record.");
  return row;
}
async function write(env, method, data, binary = false) {
  for (let attempt = 0; attempt < 2; attempt++) {
    const token = await assetToken(env, attempt !== 0);
    const res = await fetchWithoutRedirects(
      (env.ASSET_PDS_ORIGIN ?? assetPds) + "/xrpc/com.atproto.repo." + method,
      {
        method: "POST",
        signal: AbortSignal.timeout(25000),
        headers: {
          Authorization: "Bearer " + token,
          "Content-Type": binary
            ? "application/octet-stream"
            : "application/json",
        },
        body: binary ? data : JSON.stringify(data),
      },
    );
    if (res.status === 401 && !attempt) {
      await res.body?.cancel();
      continue;
    }
    if (!res.ok) {
      await res.body?.cancel();
      throw Error("Asset repository refused the write.");
    }
    return json(res);
  }
}
async function createOnce(env, collection, rkey, record, check) {
  const read = () =>
    lookup(env.ASSET_PDS_ORIGIN ?? assetPds, env.ASSET_DID, collection, rkey);
  let stored = await read();
  if (!stored) {
    try {
      const result = await write(env, "createRecord", {
        repo: env.ASSET_DID,
        collection,
        rkey,
        record,
      });
      if (
        result.uri !==
          "at://" + env.ASSET_DID + "/" + collection + "/" + rkey ||
        !validRecordCid(result.cid)
      )
        throw Error("Unexpected write result.");
      return { uri: result.uri, cid: result.cid, value: record };
    } catch (error) {
      stored = await read();
      if (!stored) throw error;
    }
  }
  if (!(await check(stored.value))) throw Error("Conflicting asset record.");
  return stored;
}
async function ready(db, owner, files) {
  const { results } = await db
    .prepare(
      "SELECT key,descriptor FROM asset_storage WHERE owner=? AND descriptor IS NOT NULL AND key IN (SELECT value FROM json_each(?))",
    )
    .bind(owner, JSON.stringify(files.map((f) => f.cid)))
    .all();
  const known = new Map(results.map((r) => [r.key, JSON.parse(r.descriptor)]));
  for (const { cid, size } of files) {
    if (known.has(cid) && known.get(cid).size !== size)
      reject("File size differs from the stored blob.");
  }
  return known;
}
async function reserve(db, owner, key, size) {
  try {
    await db
      .prepare(
        "INSERT OR IGNORE INTO asset_storage(owner,key,charge) VALUES(?,?,?)",
      )
      .bind(owner, key, Math.max(16384, size))
      .run();
  } catch (error) {
    if (String(error).includes("asset quota"))
      reject("Livefire asset storage quota reached.", 413);
    throw error;
  }
}
async function openUpload(env, request, hash) {
  let data;
  try {
    data = await json(request);
  } catch {
    reject("Invalid upload plan.");
  }
  const { did, rkey } = data || {};
  if (!validDid(did) || !/^([2-7a-z]{13})$/.test(rkey))
    reject("Invalid publisher grant.");
  let plan;
  try {
    plan = assetPlan(data.files);
  } catch {
    reject("Invalid asset files.");
  }
  const key = await assetPlanKey(did, plan),
    db = env.PUBLISHERS,
    now = epoch();
  const existing = await db
    .prepare(
      "SELECT owner,plan FROM asset_uploads WHERE token_hash=? AND expires>?",
    )
    .bind(hash, now)
    .first();
  if (existing) {
    if (existing.owner !== did || existing.plan !== JSON.stringify(plan))
      reject("This upload belongs to another release.", 403);
  } else {
    const grant = await lookup(
      await publisherPds(did, env.PUBLIC_FETCH),
      did,
      grantCollection,
      rkey,
      env.PUBLIC_FETCH,
    );
    const expiry = Math.floor(Date.parse(grant?.value.expiresAt) / 1000);
    if (
      !grant ||
      grant.value.tokenHash !== hash ||
      grant.value.planKey !== key ||
      !Number.isFinite(expiry) ||
      expiry <= now ||
      expiry > now + 3900
    )
      reject("Publishing account did not authorize this upload.", 403);
    await db
      .prepare("DELETE FROM asset_uploads WHERE expires<=?")
      .bind(now)
      .run();
    const result = await db
      .prepare(
        "INSERT OR IGNORE INTO asset_uploads(token_hash,owner,plan,expires) SELECT ?,?,?,? WHERE (SELECT count(*) FROM asset_uploads WHERE owner=?)<16 AND (SELECT count(*) FROM asset_uploads)<4096",
      )
      .bind(hash, did, JSON.stringify(plan), expiry, did)
      .run();
    if (
      !result.meta.changes &&
      !(await db
        .prepare(
          "SELECT 1 AS ok FROM asset_uploads WHERE token_hash=? AND owner=? AND plan=? AND expires>?",
        )
        .bind(hash, did, JSON.stringify(plan), now)
        .first())
    )
      reject("Too many active uploads. Retry later.", 429);
  }
  const known = await ready(db, did, plan);
  return reply({
    missing: [
      ...new Set(plan.map((f) => f.cid).filter((cid) => !known.has(cid))),
    ],
  });
}
async function receiveFile(env, request, owner, plan, cid) {
  const file = plan.find((f) => f.cid === cid);
  if (!file) reject("File is outside the approved release.", 403);
  const db = env.PUBLISHERS;
  if ((await ready(db, owner, [file])).has(cid)) return reply({ ok: true });
  let bytes;
  try {
    bytes = request.body
      ? await publicBytes(request, file.size)
      : new Uint8Array();
  } catch {
    reject("File exceeds its declared size.", 413);
  }
  if (bytes.length !== file.size || (await fileCid(bytes)) !== cid)
    reject("File differs from the approved release.");
  await reserve(db, owner, cid, file.size);
  // A blob anchor makes a successful file durable even if the upload stops
  // before its assetSet is written. Retrying reuses the same immutable key.
  const matches = (b) =>
    b?.$type === "blob" &&
    b.ref?.$link === cid &&
    b.size === file.size &&
    typeof b.mimeType === "string";
  let stored = await lookup(
    env.ASSET_PDS_ORIGIN ?? assetPds,
    env.ASSET_DID,
    anchor,
    cid,
  );
  if (!stored) {
    const { blob } = await write(env, "uploadBlob", bytes, true);
    if (!matches(blob)) throw Error("PDS returned different asset bytes.");
    stored = await createOnce(env, anchor, cid, { $type: anchor, blob }, (r) =>
      matches(r.blob),
    );
  }
  if (!matches(stored.value.blob)) throw Error("Invalid stored asset.");
  await db
    .prepare("UPDATE asset_storage SET descriptor=? WHERE owner=? AND key=?")
    .bind(JSON.stringify(stored.value.blob), owner, cid)
    .run();
  return reply({ ok: true });
}
async function finish(env, owner, plan) {
  const db = env.PUBLISHERS,
    known = await ready(db, owner, plan);
  if (plan.some((f) => !known.has(f.cid)))
    reject("Upload the missing files before completing this release.", 409);
  const key = await assetPlanKey(owner, plan);
  const files = plan.map((f) => ({ path: f.path, blob: known.get(f.cid) }));
  const record = { $type: assetCollection, publisher: owner, files };
  const size = new TextEncoder().encode(JSON.stringify(record)).length;
  if (size > maxManifest)
    reject("The asset record exceeds the release metadata limit.", 413);
  await reserve(db, owner, key, size);
  const stored = await createOnce(
    env,
    assetCollection,
    key,
    record,
    async (r) =>
      r.publisher === owner &&
      Array.isArray(r.files) &&
      (await assetPlanKey(
        owner,
        r.files.map((f) => ({
          path: f.path,
          cid: f.blob.ref.$link,
          size: f.blob.size,
        })),
      )) === key,
  );
  return reply({ uri: stored.uri, cid: stored.cid });
}
export async function assetUpload(request, env, parts = []) {
  try {
    if (!validDid(env.ASSET_DID) || !env.ASSET_SIGNING_KEY || !env.PUBLISHERS)
      reject("Livefire asset hosting is unavailable.", 503);
    const secret = /^Bearer ([0-9a-f]{64})$/.exec(
      request.headers.get("Authorization") || "",
    )?.[1];
    if (!secret) reject("A publisher upload token is required.", 401);
    const hash = await sha256Hex(secret);
    if (parts.length === 0 && request.method === "POST")
      return await openUpload(env, request, hash);
    const session = await env.PUBLISHERS.prepare(
      "SELECT owner,plan FROM asset_uploads WHERE token_hash=? AND expires>?",
    )
      .bind(hash, epoch())
      .first();
    if (!session)
      reject("Upload expired. Select the folder again to resume.", 401);
    const plan = JSON.parse(session.plan);
    if (
      parts.length === 1 &&
      parts[0] === "complete" &&
      request.method === "POST"
    )
      return await finish(env, session.owner, plan);
    if (
      parts.length === 1 &&
      validBlobCid(parts[0]) &&
      request.method === "PUT"
    )
      return await receiveFile(env, request, session.owner, plan, parts[0]);
    return reply({ error: "Unknown upload operation." }, 405);
  } catch (error) {
    return reply(
      {
        error: error.status
          ? error.message
          : "Livefire could not store the release. Retry the upload.",
      },
      error.status || 503,
    );
  }
}
