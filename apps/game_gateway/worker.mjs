import { publisherOrigin } from "./hosting-config.mjs";
import {
  publisherPds,
  publicBytes as boundedBytes,
  validDid,
} from "./identity.mjs";
import {
  allowsGuest, roomTransport, roomWorkerEnabled, validateRoomWorker, workerEnabled, workerRoute,
} from "./invoke.mjs";
import { agentResources } from "./agent.mjs";
import { gameShell } from "./player.mjs";
export { GameRoom } from "./room.mjs";
import {
  assetServiceDid,
  assetCollection,
  assetPlanKey,
  releaseCollections,
  checkSplitFiles,
  cidOfDigest,
  catalog,
  collection,
  gameURL,
  manifestKey,
  maxManifest,
  pathOK,
  validRecordCid,
} from "./manifest.mjs";

const mime = {
  html: "text/html; charset=utf-8",
  htm: "text/html; charset=utf-8",
  js: "text/javascript",
  mjs: "text/javascript",
  css: "text/css",
  json: "application/json",
  wasm: "application/wasm",
  png: "image/png",
  jpg: "image/jpeg",
  jpeg: "image/jpeg",
  webp: "image/webp",
  gif: "image/gif",
  svg: "image/svg+xml",
  ico: "image/x-icon",
  avif: "image/avif",
  woff: "font/woff",
  woff2: "font/woff2",
  mp3: "audio/mpeg",
  ogg: "audio/ogg",
  wav: "audio/wav",
  mp4: "video/mp4",
  webm: "video/webm",
  txt: "text/plain; charset=utf-8",
  md: "text/plain; charset=utf-8",
  glb: "model/gltf-binary",
  gltf: "model/gltf+json",
  webmanifest: "application/manifest+json",
};
const unavailable = (code) =>
  new Response(null, {
    status: code,
    headers: { "Cache-Control": "no-store" },
  });
function rpc(transport, pds, method, parameters) {
  const u = new URL("/xrpc/" + method, pds);
  u.search = new URLSearchParams(parameters).toString();
  return transport(u, {
    redirect: "manual",
    signal: AbortSignal.timeout(12000),
  });
}
async function record(transport, pds, did, kind, key) {
  const res = await rpc(transport, pds, "com.atproto.repo.getRecord", {
    repo: did,
    collection: kind,
    rkey: key,
  });
  if (res.status === 404) return null;
  if (res.status === 400) {
    const error = JSON.parse(
      new TextDecoder().decode(await boundedBytes(res, 8192)),
    );
    if (error.error === "RecordNotFound") return null;
  }
  if (!res.ok) throw Error("PDS returned " + res.status);
  const result = JSON.parse(
    new TextDecoder().decode(await boundedBytes(res, maxManifest + 16384)),
  );
  if (
    result.uri !== "at://" + did + "/" + kind + "/" + key ||
    !validRecordCid(result.cid) ||
    result.value?.$type !== kind
  )
    throw Error("Unexpected record.");
  return result;
}
export default {
  async fetch(request, env) {
    const transport = env.PUBLIC_FETCH ?? fetch;
    const assetDid = env.ASSET_DID ?? assetServiceDid;
    const u = new URL(request.url);
    if (request.headers.has("Service-Worker")) return unavailable(405);
    const roomAction = /^\/api\/room-worker\/(stream|input|leave)$/.exec(u.pathname);
    if (roomAction) return roomTransport(request, env, roomAction[1]);
    if (u.pathname === "/.well-known/livefire-hosting") {
      return Response.json(
        {
          service: "livefire-game-gateway",
          version: 1,
          services: [
            ...(env.GAME_ROOMS ? ["room-state"] : []),
            ...(workerEnabled(env) ? ["worker"] : []),
            ...(roomWorkerEnabled(env) ? ["room-worker"] : []),
          ],
        },
        {
          headers: {
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
          },
        },
      );
    }
    if (u.pathname === "/api/agent-auth/callback" && request.method === "GET") {
      const target = new URL(
        "/api/agent-auth/callback",
        env.PUBLISHER_ORIGIN ?? publisherOrigin,
      );
      target.search = u.search;
      return fetch(target, { redirect: "error" });
    }
    if (["/player.js", "/player-frame.js"].includes(u.pathname)) {
      const file = await env.PLAYER_ASSETS.fetch(request);
      if (u.pathname === "/player.js") return file;
      const headers = new Headers(file.headers);
      headers.set("Access-Control-Allow-Origin", "*");
      headers.set("Cross-Origin-Resource-Policy", "cross-origin");
      return new Response(file.body, { status: file.status, headers });
    }
    const match =
      /^\/([gb])\/([a-z2-7]{24}|did:web:[a-z0-9.-]{1,253})\/([a-z2-7]{13}|[0-9a-f]{32})\/(.*)$/.exec(
        u.pathname,
      );
    if (!match) return unavailable(404);
    const [, kind, actor, key, rest] = match,
      did = actor.startsWith("did:web:") ? actor : "did:plc:" + actor;
    if (!validDid(did)) return unavailable(404);
    if ((kind === "g") !== (key.length === 13)) return unavailable(404);
    let tail = rest,
      instance = key;
    if (kind === "b" && rest.startsWith("preview/")) {
      const preview = /^preview\/([a-z2-7]{13})\/(.*)$/.exec(rest);
      if (!preview) return unavailable(404);
      instance = preview[1] + "/" + key;
      tail = preview[2];
    }
    const pinned = kind === "g" && /^at\/([0-9a-f]{32})\/(.*)$/.exec(tail);
    if (pinned) tail = pinned[2];
    const readiness =
      tail === "readiness.json" && kind === "b" && instance.includes("/");
    const replay = pinned && /^replay\/([a-f0-9]{64})$/.exec(tail);
    const inventory = tail === "release.json";
    const backend =
      /^worker\/(invoke|jobs|status|cancel|resume|retain|authority|match|create|transition|deliver|binding|profiles|session|logout|login|poll|guest|device|room-join)$/.exec(
        tail,
      );
    const room = /^room\/([a-f0-9]{64})$/.exec(tail);
    const agentRoute = [
      "agent/instructions",
      "agent/oauth-client.json",
    ].includes(tail);
    if (!backend && !room && !["GET", "HEAD"].includes(request.method))
      return unavailable(405);
    let path = "";
    if (
      tail &&
      !backend &&
      !room &&
      !agentRoute &&
      !inventory &&
      !readiness &&
      !replay
    ) {
      if (!tail.startsWith("files/")) return unavailable(404);
      try {
        path = decodeURIComponent(tail.slice(6));
      } catch {
        return unavailable(400);
      }
      if (!pathOK(path)) return unavailable(404);
    }
    let releaseKey = key,
      expectedCid;
    try {
      const scope = [kind, did, instance].join("/");
      const archive = env.GAME_ARCHIVE;
      const retained = pinned ? archive?.get(scope, pinned[1]) : null;
      if (pinned && !retained) return unavailable(404);
      if (replay) {
        const after = Number(u.searchParams.get("after") ?? -1);
        if (!Number.isSafeInteger(after) || after < -1) return unavailable(400);
        const rows = archive.replay(scope, pinned[1], replay[1], after);
        return Response.json(
          { receipts: rows },
          {
            headers: {
              "Access-Control-Allow-Origin": "*",
              "Cache-Control": "no-store",
            },
          },
        );
      }
      const pds = retained ? null : await publisherPds(did, transport);
      if (pinned) releaseKey = pinned[1];
      else if (kind === "g") {
        const listing = await record(transport, pds, did, catalog, key),
          build = listing?.value.build;
        if (!build || !validRecordCid(build.cid)) return unavailable(404);
        const prefix = "at://" + did + "/" + collection + "/";
        if (typeof build.uri !== "string" || !build.uri.startsWith(prefix))
          return unavailable(404);
        const buildKey = build.uri.slice(prefix.length);
        if (!/^[a-f0-9]{32}$/.test(buildKey)) return unavailable(404);
        releaseKey = buildKey;
        expectedCid = build.cid;
      }
      const release =
        retained?.release ??
        (await record(transport, pds, did, collection, releaseKey));
      if (
        !release ||
        (expectedCid && release.cid !== expectedCid) ||
        (await manifestKey(release.value, assetDid)) !== releaseKey
      )
        return unavailable(404);
      const buildBase = retained
        ? gameURL("g", did, key, u.origin) + "at/" + releaseKey + "/"
        : gameURL("b", did, releaseKey, u.origin);
      const wasm = async (modulePath) => {
        const file = release.value.files.find((f) => f.path === modulePath);
        const cid = file.blob.ref.$link;
        let bytes;
        if (retained) bytes = archive.bytes(scope, releaseKey, cid);
        else {
          const res = await rpc(
            transport,
            pds,
            "com.atproto.sync.getBlob",
            { did, cid },
          );
          if (!res.ok) throw Error("Worker blob unavailable.");
          bytes = await boundedBytes(res, file.blob.size);
        }
        if (
          bytes.length !== file.blob.size ||
          cidOfDigest(await crypto.subtle.digest("SHA-256", bytes)) !== cid
        )
          throw Error("Worker blob verification failed.");
        return bytes;
      };
      if (readiness) {
        if (release.value.worker?.room &&
            !(await validateRoomWorker(env, await wasm(release.value.worker.module))))
          return unavailable(503);
        const policies = Object.values(release.value.worker?.operations ?? {});
        const names = [
          ...new Set(
            policies.flatMap((op) =>
              op.capabilities
                .filter((c) => c.startsWith("provider:"))
                .map((c) => c.slice(9)),
            ),
          ),
        ];
        const rules = policies.some((op) =>
          op.capabilities.some((c) => c.startsWith("match.")),
        );
        let missing = [],
          refereeEnabled = false;
        const collections = releaseCollections(release.value.worker);
        if (names.length || rules || collections.length) {
          if (!workerEnabled(env)) return unavailable(503);
          const response = await fetch(
            new URL("/profiles", env.WORKER_EXECUTOR_URL),
            {
              method: "POST",
              redirect: "error",
              signal: AbortSignal.timeout(5000),
              headers: {
                Authorization: "Bearer " + env.WORKER_EXECUTOR_TOKEN,
                "Content-Type": "application/json",
              },
              body: JSON.stringify({
                scope: "g/" + did + "/" + instance.split("/")[0],
                release: release.cid,
              }),
            },
          );
          if (!response.ok) return unavailable(503);
          const config = JSON.parse(
            new TextDecoder().decode(await boundedBytes(response, 8192)),
          );
          missing = names.filter((n) => !config.enabled.includes(n));
          missing.push(
            ...collections.filter(
              (c) => !(config.collections || []).includes(c),
            ),
          );
          refereeEnabled = !!config.referee;
        }
        return Response.json(
          {
            release: release.cid,
            missing,
            needsReferee: rules && !refereeEnabled,
          },
          {
            headers: {
              "Access-Control-Allow-Origin": "*",
              "Cache-Control": "no-store",
            },
          },
        );
      }
      if (backend) {
        if (!release.value.worker) return unavailable(404);

        return await workerRoute({
          request,
          env,
          route: backend[1],
          release,
          publisher: did,
          pinned: !!pinned,
          archive,
          releaseKey,
          retain:
            archive &&
            (async (targetScope) => {
              const base = gameURL("b", did, releaseKey, u.origin);
              await archive.save(
                targetScope,
                releaseKey,
                release,
                async (path) => {
                  const upstream = await this.fetch(
                    new Request(
                      base +
                        (path
                          ? "files/" +
                            path.split("/").map(encodeURIComponent).join("/")
                          : "release.json"),
                    ),
                    env,
                  );
                  if (!upstream.ok) throw Error("Release is unavailable.");
                  return path
                    ? new Uint8Array(await upstream.arrayBuffer())
                    : upstream.json();
                },
              );
              return (
                gameURL("g", did, targetScope.split("/")[2], u.origin) +
                "at/" +
                releaseKey +
                "/"
              );
            }),
          productionScope:
            kind === "b" && instance.includes("/")
              ? "g/" + did + "/" + instance.split("/")[0]
              : null,
          actionRecord: async (ref) => {
            if (!ref || !validRecordCid(ref.cid) || typeof ref.uri !== "string")
              return null;
            const parts =
              /^at:\/\/([^/]+)\/(sg\.com\.holotype\.game\.action)\/([a-zA-Z0-9._~:-]{1,120})$/.exec(
                ref.uri,
              );
            if (!parts || !validDid(parts[1]) || [".", ".."].includes(parts[3]))
              return null;
            const row = await record(
              transport,
              await publisherPds(parts[1], transport),
              parts[1],
              parts[2],
              parts[3],
            );
            return row?.cid === ref.cid ? { actor: parts[1], row } : null;
          },
          scope,
          membership: async (actorDid, matchKey) => {
            if (
              typeof matchKey !== "string" ||
              !/^[a-zA-Z0-9_-]{1,80}$/.test(matchKey)
            )
              return false;
            const roster = await record(
              transport,
              pds ?? (await publisherPds(did, transport)),
              did,
              "sg.com.holotype.game.participants",
              matchKey,
            );
            const value = roster?.value;
            return (
              value?.scope === scope &&
              value.release === release.cid &&
              Array.isArray(value.members) &&
              value.members.includes(actorDid)
            );
          },
          wasm,
        });
      }
      if (agentRoute) {
        if (!release.value.agent) return unavailable(404);
        return agentResources(
          buildBase,
          release.value.agent,
          tail,
          did,
          request.method,
          env.PUBLISHER_ORIGIN,
        );
      }
      if (room) {
        if (!env.GAME_ROOMS) return unavailable(503);
        const id = env.GAME_ROOMS.idFromName(
          [kind, did, instance, room[1]].join("/"),
        );
        return env.GAME_ROOMS.get(id).fetch(request);
      }
      let files = retained?.files ?? release.value.files,
        storageDid = did,
        storagePds = pds;
      let file = files.find((f) => f.path === path);
      const ref = release.value.assets;
      if (!retained && ref && (inventory || (path && !file))) {
        const servicePds = await publisherPds(assetDid, transport);
        const setKey = ref.uri.split("/").at(-1);
        const set = await record(
          transport,
          servicePds,
          assetDid,
          assetCollection,
          setKey,
        );
        if (!set || set.cid !== ref.cid) return unavailable(404);
        files = checkSplitFiles(release.value, set.value, did);
        const plan = set.value.files.map((f) => ({
          path: f.path,
          cid: f.blob.ref.$link,
          size: f.blob.size,
        }));
        if ((await assetPlanKey(did, plan)) !== setKey) return unavailable(404);
        if (!file) {
          file = set.value.files.find((f) => f.path === path);
          storageDid = assetDid;
          storagePds = servicePds;
        }
      }
      if (inventory)
        return Response.json(
          {
            build: {uri: release.uri, cid: release.cid},
            ...(release.value.assets ? {assets: release.value.assets} : {}),
            entry: release.value.entry,
            services: release.value.services || [],
            ...(release.value.worker ? { worker: release.value.worker } : {}),
            ...(release.value.agent ? { agent: release.value.agent } : {}),
            files: files.map((f) => ({ path: f.path, blob: f.blob })),
            code: release.value.files.map((f) => f.path),
            cid: release.cid,
          },
          {
            headers: {
              "Access-Control-Allow-Origin": "*",
              "Cache-Control": "no-store",
            },
          },
        );
      if (!path) {
        const assets = buildBase + "files/";
        const page = u.searchParams.get("page") || release.value.entry;
        if (
          !/\.html?$/i.test(page) ||
          !release.value.files.some((file) => file.path === page)
        )
          return unavailable(404);
        return gameShell({
          scope,
          entry: new URL(page, assets).href,
          assets,
          agent: release.value.agent
            ? {
                label: release.value.agent.label,
                url: buildBase + "agent/instructions",
              }
            : null,
          worker:
            release.value.worker && workerEnabled(env) ? release.cid : null,
          roomWorker: !!release.value.worker?.room && roomWorkerEnabled(env),
          matchUrl: kind === "g" && (retained || archive?.get(scope, releaseKey)) ? gameURL("g", did, key, u.origin) + "at/" + releaseKey + "/" : null,
          identityOrigin: workerEnabled(env) ? new URL(env.WORKER_IDENTITY_ORIGIN).origin : null,
          allowGuest: release.value.worker && allowsGuest(release.value.worker),
          canRetain:
            !!archive && !pinned && (kind === "g" || instance.includes("/")),
          previewProduction: kind === "b" && instance.includes("/"),
          collections: releaseCollections(release.value.worker),
          hasRules: Object.values(release.value.worker?.operations ?? {}).some(
            (op) => op.capabilities.some((c) => c.startsWith("match.")),
          ),
          requestMethod: request.method,
        });
      }
      if (!file) return unavailable(404);
      const cid = file.blob.ref.$link;
      const headers = {
        "Content-Type":
          mime[file.path.toLowerCase().split(".").pop()] ||
          "application/octet-stream",
        "Content-Length": String(file.blob.size),
        "Cache-Control": "no-store",
        "X-Content-Type-Options": "nosniff",
        "Cross-Origin-Opener-Policy": "same-origin",
        "Cross-Origin-Embedder-Policy": "require-corp",
        "Referrer-Policy": "no-referrer",
        "Access-Control-Allow-Origin": "*",
        "Cross-Origin-Resource-Policy": "cross-origin",
        "Content-Security-Policy":
          "sandbox allow-scripts allow-pointer-lock; frame-ancestors 'none'; object-src 'none'; form-action 'none'; base-uri 'none'",
        "Origin-Agent-Cluster": "?1",
      };
      if (request.method === "HEAD") return new Response(null, { headers });
      if (retained) {
        const bytes = archive.bytes(scope, releaseKey, cid);
        if (
          !bytes ||
          cidOfDigest(await crypto.subtle.digest("SHA-256", bytes)) !== cid
        )
          return unavailable(502);
        return new Response(bytes, { headers });
      }
      const blob = await rpc(
        transport,
        storagePds,
        "com.atproto.sync.getBlob",
        {
          did: storageDid,
          cid,
        },
      );
      if (!blob.ok) return unavailable(blob.status === 404 ? 404 : 502);
      const bytes = await boundedBytes(blob, file.blob.size);
      if (
        bytes.length !== file.blob.size ||
        cidOfDigest(await crypto.subtle.digest("SHA-256", bytes)) !== cid
      )
        return unavailable(502);
      return new Response(bytes, { headers });
    } catch (error) {
      console.error("Game release unavailable", error.message);
      return unavailable(502);
    }
  },
};
