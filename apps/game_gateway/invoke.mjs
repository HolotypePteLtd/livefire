import { publicBytes, validDid } from "./identity.mjs";
import { releaseCollections, validOperationName, sha256Hex } from "./manifest.mjs";

const encoder = new TextEncoder();
const json = (payload, status = 200, cookie) =>
  Response.json(payload, {
    status,
    headers: {
      "Cache-Control": "no-store",
      ...(cookie ? { "Set-Cookie": cookie } : {}),
    },
  });
function secureOrigin(value) {
  if (!URL.canParse(value)) return false;
  const url = new URL(value);
  return (
    url.protocol === "https:" &&
    url.origin + "/" === url.href &&
    !url.username &&
    !url.password
  );
}
export const workerEnabled = (env) =>
  secureOrigin(env.WORKER_EXECUTOR_URL) &&
  secureOrigin(env.WORKER_IDENTITY_ORIGIN) &&
  env.WORKER_EXECUTOR_TOKEN?.length >= 32 &&
  env.WORKER_SESSION_KEY?.length >= 32;

export const roomWorkerEnabled = (env) =>
  workerEnabled(env) && secureOrigin(env.WORKER_ROOM_URL);

async function roomExecutor(env, action, payload, signal) {
  return fetch(new URL("/" + action, env.WORKER_ROOM_URL), {
    method: "POST",
    redirect: "error",
    signal,
    headers: {
      "Content-Type": "application/json",
      Authorization: "Bearer " + env.WORKER_EXECUTOR_TOKEN,
    },
    body: JSON.stringify(payload),
  });
}

export async function validateRoomWorker(env, module) {
  if (!roomWorkerEnabled(env)) return false;
  const result = await roomExecutor(
    env, "validate", { module: encodeModule(module) }, AbortSignal.timeout(5000),
  );
  await result.body?.cancel();
  return result.ok;
}

// A ticket stays in the trusted shell. Hot paths need no PDS or catalog lookups.
export async function roomTransport(request, env, action) {
  if (!roomWorkerEnabled(env)) return json({ error: "Room workers are unavailable." }, 503);
  if (
    request.method !== "POST" ||
    request.headers.get("origin") !== new URL(request.url).origin ||
    request.headers.get("content-type")?.split(";")[0] !== "application/json"
  ) return json({ error: "Use the trusted player shell." }, 403);
  let body;
  try {
    body = await readJson(request, 8192);
  } catch {
    return json({ error: "Invalid room request." }, 400);
  }
  if (typeof body?.ticket !== "string" || !/^[0-9a-f]{64}$/.test(body.ticket))
    return json({ error: "Invalid room ticket." }, 400);
  try {
    const result = await roomExecutor(
      env, action, { ticket: body.ticket, ...(action === "input" ? { input: body.input } : {}) },
      action === "stream" ? request.signal : AbortSignal.timeout(5000),
    );
    if (action === "stream" && result.ok) return result;
    return json(await readJson(result, 8192), result.status);
  } catch {
    return json({ error: "Room worker is unavailable." }, 503);
  }
}

export function allowsGuest(releaseWorker) {
  return releaseWorker.room?.callers.includes("guest") ||
    Object.values(releaseWorker.operations).some((op) => op.callers.includes("guest"));
}

async function readJson(response, limit) {
  return JSON.parse(
    new TextDecoder("utf-8", { fatal: true }).decode(
      await publicBytes(response, limit),
    ),
  );
}
function encodeModule(bytes) {
  let binary = "";
  for (let i = 0; i < bytes.length; i += 8192)
    binary += String.fromCharCode(...bytes.subarray(i, i + 8192));
  return btoa(binary);
}
async function cookieMac(env, scope, name, payload, tag) {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(env.WORKER_SESSION_KEY),
    { name: "HMAC", hash: "SHA-256" },
    false,
    [tag ? "verify" : "sign"],
  );
  const data = encoder.encode(JSON.stringify([scope, name, payload]));
  if (tag)
    return crypto.subtle.verify(
      "HMAC",
      key,
      Uint8Array.from(tag.match(/../g), (s) => parseInt(s, 16)),
      data,
    );
  const mac = await crypto.subtle.sign("HMAC", key, data);
  return Array.from(new Uint8Array(mac), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}
async function issue(env, scope, name, value, seconds) {
  const payload = btoa(
    JSON.stringify([value, Math.floor(Date.now() / 1000) + seconds]),
  );
  return (
    name +
    "=" +
    payload +
    "." +
    (await cookieMac(env, scope, name, payload)) +
    "; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=" +
    seconds
  );
}
async function readCookie(request, env, scope, name, includeExpiry = false) {
  const cookie = (request.headers.get("cookie") || "")
    .split(/;\s*/)
    .find((v) => v.startsWith(name + "="));
  if (!cookie || cookie.length > 1200) return null;
  const [payload, tag] = cookie.slice(name.length + 1).split(".");
  if (!/^[0-9a-f]{64}$/.test(tag || "")) return null;
  if (!(await cookieMac(env, scope, name, payload, tag))) return null;
  const [value, expires] = JSON.parse(atob(payload));
  if (expires <= Date.now() / 1000 || value == null) return null;
  return includeExpiry ? { ...value, expires } : value;
}

export async function workerRoute({
  request,
  env,
  route,
  release,
  publisher,
  scope,
  wasm,
  membership,
  pinned = false,
  productionScope = null,
  actionRecord,
  archive,
  releaseKey,
  retain,
}) {
  if (!workerEnabled(env))
    return json({ error: "Worker hosting is unavailable." }, 503);
  const origin = new URL(request.url).origin;
  if (
    request.method !== "POST" ||
    (route !== "deliver" && request.headers.get("origin") !== origin) ||
    request.headers.get("content-type")?.split(";")[0] !== "application/json"
  )
    return json({ error: "Use the trusted player shell." }, 403);
  let body;
  try {
    body = await readJson(request, 24576);
  } catch {
    return json({ error: "Invalid request." }, 400);
  }
  if (!body || body.release !== release.cid)
    return json({ error: "The release changed. Reload the game." }, 409);
  const cookieScope = origin + "/" + scope + "/" + release.cid;
  const suffix = (await sha256Hex(cookieScope)).slice(0, 24);
  const sessionName = "__Host-lf-player-" + suffix,
    flowName = "__Host-lf-login-" + suffix;
  const actor =
    route === "deliver"
      ? null
      : await readCookie(request, env, cookieScope, sessionName, route === "room-join");
  if (route === "room-join") {
    const room = release.value.worker.room;
    if (!room || !roomWorkerEnabled(env))
      return json({ error: "Room workers are unavailable." }, 503);
    if (!actor) return json({ error: "Sign in from Player account to join." }, 401);
    const allowed = room.callers.includes(actor.did) ||
      room.callers.includes(actor.guest ? "guest" : "player") ||
      (!actor.guest && actor.did === publisher && room.callers.includes("publisher"));
    if (!allowed) return json({ error: "This account cannot join this room." }, 403);
    if (typeof body.room !== "string" || !/^[0-9a-f]{64}$/.test(body.room))
      return json({ error: "Invalid room invitation." }, 400);
    const module = await wasm(release.value.worker.module);
    const lifetime = Math.min(1800, Math.floor(actor.expires - Date.now() / 1000));
    if (lifetime < 1) return json({ error: "Sign in again to join." }, 401);
    const result = await roomExecutor(env, "join", {
      publisher, scope, release: release.cid, room: body.room, actor: actor.did,
      lifetime, capacity: room.capacity, tickHz: room.tickHz, module: encodeModule(module),
    }, AbortSignal.timeout(10000));
    const reply = await readJson(result, 8192);
    return json(result.ok ? { result: reply } : reply, result.status);
  }
  if (route === "session") return json({ did: actor?.did || null });
  if (route === "logout")
    return json(
      { ok: true },
      200,
      await issue(env, cookieScope, sessionName, null, 0),
    );
  if (route === "login" || route === "poll") {
    const node = new URL(env.WORKER_IDENTITY_ORIGIN);
    const start = route === "login";
    const url = new URL(start ? "/auth/player/start" : "/auth/result", node);
    if (start) {
      if (
        typeof body.handle !== "string" ||
        !body.handle ||
        body.handle.length > 253
      )
        return json({ error: "Enter your AT Protocol handle." }, 400);
      url.searchParams.set("handle", body.handle);
    } else {
      const flow = await readCookie(request, env, cookieScope, flowName);
      if (!flow) return json({ error: "Sign in again." }, 401);
      url.searchParams.set("flow", flow);
    }
    const res = await fetch(url, {
      redirect: "error",
      signal: AbortSignal.timeout(12000),
    });
    if (!res.ok) return json({ error: "Sign-in could not be completed." }, 400);
    if (res.status === 202) return json({ pending: true }, 202);
    const data = await readJson(res, 8192);
    if (start) {
      if (
        !/^[A-Za-z0-9_-]{20,100}$/.test(data.flow) ||
        new URL(data.authorizationUrl).protocol !== "https:"
      )
        return json({ error: "Invalid authorization response." }, 502);
      return json(
        { authorizationUrl: data.authorizationUrl },
        200,
        await issue(env, cookieScope, flowName, data.flow, 600),
      );
    }
    if (
      data.purpose !== "player" ||
      data.status !== "ok" ||
      !validDid(data.did)
    )
      return json({ error: "Identity was not verified." }, 401);
    const reply = json(
      { did: data.did },
      200,
      await issue(
        env,
        cookieScope,
        sessionName,
        { did: data.did, guest: false },
        1800,
      ),
    );
    reply.headers.append(
      "Set-Cookie",
      await issue(env, cookieScope, flowName, null, 0),
    );
    return reply;
  }
  if (route === "device") {
    if (
      !allowsGuest(release.value.worker)
    )
      return json({ error: "This release does not offer guest access." }, 403);
    const key = body.publicKey;
    if (
      !key ||
      key.kty !== "EC" ||
      key.crv !== "P-256" ||
      ![key.x, key.y].every(
        (v) => typeof v === "string" && /^[a-zA-Z0-9_-]{43}$/.test(v),
      )
    )
      return json({ error: "Invalid guest key." }, 400);
    const input = {
      rotationPubJwk: { kty: key.kty, crv: key.crv, x: key.x, y: key.y },
    };
    if (body.assertion) {
      input.nonce = body.nonce;
      input.assertion = body.assertion;
    }
    const res = await fetch(
      new URL("/ident/device-account", env.WORKER_IDENTITY_ORIGIN),
      {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify(input),
        redirect: "error",
        signal: AbortSignal.timeout(20000),
      },
    );
    const data = await readJson(res, 20000);
    if (
      data.error?.code === "recovery_required" &&
      validDid(data.did) &&
      typeof data.nonce === "string"
    )
      return json({ challenge: { did: data.did, nonce: data.nonce } });
    if (
      !res.ok ||
      !validDid(data.did) ||
      typeof data.session !== "string" ||
      !data.session.startsWith("gs_")
    )
      return json(
        { error: "Guest sign-in unavailable." },
        res.status === 429 ? 429 : 401,
      );
    return json(
      { did: data.did },
      200,
      await issue(
        env,
        cookieScope,
        sessionName,
        { did: data.did, guest: true },
        1800,
      ),
    );
  }
  if (route === "guest") {
    if (!allowsGuest(release.value.worker))
      return json({error: "This release does not offer guest access."}, 403);
    if (
      typeof body.session !== "string" ||
      !body.session.startsWith("gs_") ||
      body.session.length > 2048
    )
      return json({ error: "Invalid guest session." }, 401);
    const res = await fetch(
      new URL("/auth/player/guest", env.WORKER_IDENTITY_ORIGIN),
      {
        headers: { authorization: "Bearer " + body.session },
        redirect: "error",
        signal: AbortSignal.timeout(6000),
      },
    );
    if (!res.ok) return json({ error: "Guest session expired." }, 401);
    const { did, expires } = await readJson(res, 2048);
    if (
      !validDid(did) ||
      !Number.isSafeInteger(expires) ||
      expires <= Date.now()
    )
      return json({ error: "Guest identity unavailable." }, 401);
    if (actor && (!actor.guest || actor.did !== did))
      return json({error: "Sign out in the player panel before switching accounts."}, 409);
    return json(
      { did },
      200,
      await issue(
        env,
        cookieScope,
        sessionName,
        { did, guest: true },
        Math.min(1800, Math.floor((expires - Date.now()) / 1000)),
      ),
    );
  }
  async function dispatch(path, payload) {
    const result = await fetch(new URL(path, env.WORKER_EXECUTOR_URL), {
      method: "POST",
      redirect: "error",
      signal: AbortSignal.timeout(25000),
      headers: {
        "Content-Type": "application/json",
        Authorization: "Bearer " + env.WORKER_EXECUTOR_TOKEN,
      },
      body: JSON.stringify(payload),
    });
    return json(await readJson(result, 96000), result.status);
  }
  const hasRules = Object.values(release.value.worker.operations).some((op) =>
    op.capabilities.some((cap) => cap.startsWith("match.")),
  );
  if (route === "retain") {
    if (
      !actor ||
      actor.guest ||
      actor.did !== publisher ||
      !retain ||
      pinned ||
      (!productionScope && !scope.startsWith("g/"))
    )
      return json({ error: "Publisher approval required." }, 403);
    return json({ result: { url: await retain(productionScope ?? scope) } });
  }
  if (route === "authority") {
    const collections = releaseCollections(release.value.worker);
    if (
      (!hasRules && !collections.length) ||
      pinned ||
      !actor ||
      actor.guest ||
      actor.did !== publisher
    )
      return json({ error: "Publisher approval required." }, 403);
    return dispatch("/authority", {
      release: release.cid,
      collections,
      rules: hasRules,
      ...(hasRules && !body.revoke
        ? {
            module: encodeModule(
              await wasm(
                release.value.worker.rules || release.value.worker.module,
              ),
            ),
          }
        : {}),
      revoke: body.revoke === true,
      scope: body.production && productionScope ? productionScope : scope,
    });
  }
  if (route === "match")
    return hasRules
      ? dispatch("/match", { scope, match: body.match })
      : json({ error: "No referee declared." }, 404);
  const ruling = ["deliver", "create", "transition"].includes(route);
  let action;
  if (ruling) {
    if (!hasRules) return json({ error: "No referee declared." }, 404);
    action = await actionRecord(body.action);
    if (!action || (route !== "deliver" && actor?.did !== action.actor))
      return json(
        { error: "A verified player or service action is required." },
        403,
      );
    const data = action.row.value;
    if (
      !["create", "transition"].includes(data.kind) ||
      (route !== "deliver" && route !== data.kind) ||
      data.scope !== scope ||
      data.release !== release.cid ||
      (data.kind === "create" && pinned)
    )
      return json(
        { error: "Action does not target this release and operation." },
        409,
      );
    body = {
      ...body,
      operation: data.operation,
      input: { match: data.match },
      requestId: data.requestId,
    };
  }
  if (["status", "cancel", "resume"].includes(route)) {
    if (!actor?.did) return json({ error: "Sign in to manage jobs." }, 401);
    if (!/^[a-f0-9]{64}$/.test(body.jobId ?? ""))
      return json({ error: "Invalid job ID." }, 400);
    return dispatch("/" + route, {
      scope,
      actor: actor.did,
      jobId: body.jobId,
      step: body.step,
    });
  }
  if (route === "binding" || route === "profiles") {
    if (!actor || actor.guest || actor.did !== publisher)
      return json({ error: "Publisher sign-in required." }, 403);
    if (pinned)
      return json(
        { error: "Configure credentials on the current release." },
        403,
      );
    const bindingScope =
      body.production && productionScope ? productionScope : scope;
    if (route === "profiles") {
      const response = await dispatch("/profiles", {
        scope: bindingScope,
        release: release.cid,
      });
      if (!response.ok) return response;
      const { profiles, enabled = [] } = await response.json();
      const bindings = [
        ...new Set(
          Object.values(release.value.worker.operations).flatMap((op) =>
            op.capabilities
              .filter((cap) => cap.startsWith("provider:"))
              .map((cap) => cap.slice("provider:".length)),
          ),
        ),
      ];
      return json({
        profiles,
        bindings,
        enabled,
        missing: bindings.filter((name) => !enabled.includes(name)),
      });
    }
    if (
      typeof body.binding !== "string" ||
      !Object.values(release.value.worker.operations).some((op) =>
        op.capabilities.includes("provider:" + body.binding),
      )
    )
      return json(
        { error: "This release does not declare that binding." },
        400,
      );
    return dispatch("/binding", {
      scope: bindingScope,
      allApproved: body.allApproved === true,
      release: release.cid,
      binding: body.binding,
      profile: body.profile,
      secret: body.secret,
    });
  }
  if (
    (!ruling && !["invoke", "jobs"].includes(route)) ||
    typeof body.operation !== "string" ||
    !validOperationName(body.operation) ||
    !Object.hasOwn(release.value.worker.operations, body.operation)
  )
    return json({ error: "Unknown worker operation." }, 404);
  const policy = release.value.worker.operations[body.operation],
    callers = policy.callers;
  const did = ruling ? action.actor : actor?.did || null;
  if (
    ruling !== policy.capabilities.some((c) => c.startsWith("match.")) ||
    (ruling && !policy.capabilities.includes("match." + action.row.value.kind))
  )
    return json({ error: "Operation profile mismatch." }, 403);
  if (route === "deliver" && !callers.includes(did))
    return json({ error: "This service DID has no delivery grant." }, 403);
  let allowed =
    callers.includes("public") ||
    (did &&
      (callers.includes(did) ||
        callers.includes(actor?.guest ? "guest" : "player") ||
        (did === publisher && callers.includes("publisher"))));
  if (!allowed && did && callers.includes("participant"))
    allowed = await membership(did, body.input?.match);
  if (!allowed)
    return json(
      {
        error: did
          ? "This account cannot run this operation."
          : "Sign in to run this operation.",
      },
      did ? 403 : 401,
    );
  if (
    typeof body.requestId !== "string" ||
    !/^[\w-]{16,80}$/.test(body.requestId) ||
    !Object.hasOwn(body, "input")
  )
    return json({ error: "A request ID and input are required." }, 400);
  if (route === "jobs" && !did)
    return json({ error: "Sign in to start a durable job." }, 401);
  const modulePath =
    (ruling && release.value.worker.rules) || release.value.worker.module;
  const module = await wasm(modulePath);
  const retained = ruling && archive?.get(scope, releaseKey);
  if (retained) archive.hold(scope, releaseKey, action.row.cid);
  const reply = await dispatch(ruling ? "/ruling" : "/" + route, {
    ...(ruling
      ? {
          action: action.row,
          build: release.uri,
          moduleCid: release.value.files.find((f) => f.path === modulePath).blob
            .ref.$link,
        }
      : {}),
    scope,
    release: release.cid,
    actor: did,
    operation: body.operation,
    requestId: body.requestId,
    input: body.input,
    capabilities: policy.capabilities,
    module: encodeModule(module),
  });
  if (
    retained &&
    (reply.ok || [400, 403, 409, 422, 429].includes(reply.status))
  ) {
    const data = await reply.clone().json();
    archive.settle(
      scope,
      releaseKey,
      action.row.cid,
      data.result?.value,
      data.result,
    );
  }
  return reply;
}
