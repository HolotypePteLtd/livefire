import { assetServiceDid, gatewayOrigin } from "./hosting-config.mjs";
export { assetServiceDid, gatewayOrigin };
import { validDid, plcDid } from "./identity.mjs";
export const collection = "sg.com.holotype.game.build";
export const catalog = "sg.com.holotype.game.catalog";
export const maxFiles = 256;
export const maxFile = 16 * 1024 * 1024;
export const maxBuild = 64 * 1024 * 1024;
export const maxManifest = 80 * 1024;
export const blobCid = /^bafkrei[a-z2-7]{52}$/;
export const recordCid = /^bafyre[i][a-z2-7]{52}$/;
export const pathOK = (path) =>
  typeof path === "string" &&
  path.length <= 220 &&
  path
    .split("/")
    .every(
      (segment) =>
        /^[a-zA-Z0-9_~-][a-zA-Z0-9_~. -]*$/.test(segment) &&
        !segment.endsWith(".") &&
        !segment.endsWith(" "),
    );
export function buildServices(services = []) {
  if (
    !Array.isArray(services) ||
    services.some((s) => !["room-state", "worker", "room-worker"].includes(s)) ||
    new Set(services).size !== services.length
  )
    throw Error("Unsupported game services.");
  return [...services].sort();
}
// Everything needed to discover and authorize this action is pinned by the release.
export function agentAction(action) {
  if (
    !action ||
    typeof action !== "object" ||
    Array.isArray(action) ||
    Object.keys(action).some(
      (k) => !["label", "instructions", "collection", "blobTypes"].includes(k),
    ) ||
    typeof action.label !== "string" ||
    !action.label.trim() ||
    action.label.length > 64 ||
    !pathOK(action.instructions) ||
    !/\.(md|txt)$/i.test(action.instructions) ||
    typeof action.collection !== "string" ||
    action.collection.length > 317 ||
    !/^(?:[a-z][a-z0-9-]{0,61}[a-z0-9]?[.]){2,}[a-zA-Z][a-zA-Z0-9]{0,62}$/.test(
      action.collection,
    ) ||
    /^(com\.atproto|app\.bsky|sg\.com\.holotype\.game)\./.test(
      action.collection,
    ) ||
    !Array.isArray(action.blobTypes) ||
    action.blobTypes.length > 12 ||
    action.blobTypes.some(
      (t) =>
        typeof t !== "string" ||
        t.length > 80 ||
        !/^[a-z0-9][a-z0-9.+-]*\/[a-z0-9][a-z0-9.+-]*$/.test(t),
    ) ||
    new Set(action.blobTypes).size !== action.blobTypes.length
  )
    throw Error("Invalid agent action in livefire.json.");
  return {
    label: action.label.trim(),
    instructions: action.instructions,
    collection: action.collection,
    blobTypes: [...action.blobTypes].sort(),
  };
}
export const maxWorker = 512 * 1024;
export const operationName = /^[a-z][a-zA-Z0-9_]{0,47}$/;
export function writeCollection(cap) {
  if (typeof cap !== "string" || !cap.startsWith("repo.create:")) return null;
  const n = cap.slice(12);
  return n.length <= 240 &&
    /^(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}$/.test(n) &&
    !/^(?:com\.atproto|app\.bsky|sg\.com\.holotype\.game)\./.test(n)
    ? n
    : null;
}
export function releaseCollections(worker) {
  return [
    ...new Set(
      Object.values(worker?.operations ?? {}).flatMap((op) =>
        op.capabilities.map(writeCollection).filter(Boolean),
      ),
    ),
  ].sort();
}
export function workerDescriptor(value) {
  const fail = () => {
    throw Error("Invalid worker descriptor or operation policy.");
  };
  if (
    !value ||
    value.abi !== 1 ||
    !pathOK(value.module) ||
    !value.module.endsWith(".wasm") ||
    (Object.hasOwn(value, "rules") &&
      (!pathOK(value.rules) || !value.rules.endsWith(".wasm"))) ||
    Object.keys(value).some(
      (k) => !["abi", "module", "rules", "operations", "room"].includes(k),
    ) ||
    !value.operations ||
    typeof value.operations !== "object" ||
    Array.isArray(value.operations)
  )
    fail();
  const names = Object.keys(value.operations).sort();
  if ((!names.length && !Object.hasOwn(value, "room")) || names.length > 32) fail();
  const operations = Object.create(null);
  for (const name of names) {
    const policy = value.operations[name];
    if (
      !operationName.test(name) ||
      Object.hasOwn(Object.prototype, name) ||
      !policy ||
      Object.keys(policy).some(
        (k) => !["callers", "capabilities"].includes(k),
      ) ||
      !Array.isArray(policy.callers) ||
      !policy.callers.length ||
      policy.callers.length > 32 ||
      policy.callers.some(
        (c) =>
          !["public", "player", "publisher", "participant", "guest"].includes(
            c,
          ) && !validDid(c),
      ) ||
      !Array.isArray(policy.capabilities) ||
      policy.capabilities.length > 8 ||
      policy.capabilities.some(
        (c) =>
          typeof c !== "string" ||
          (![
            "state.read",
            "state.write",
            "match.create",
            "match.transition",
          ].includes(c) &&
            !writeCollection(c) &&
            !/^provider:[a-z][a-z0-9_]{0,39}$/.test(c)),
      ) ||
      new Set(policy.callers).size !== policy.callers.length ||
      new Set(policy.capabilities).size !== policy.capabilities.length
    )
      fail();
    if (
      policy.capabilities.some((c) => c.startsWith("match.")) &&
      (policy.capabilities.length !== 1 || policy.callers.includes("public"))
    )
      fail();
    operations[name] = {
      callers: [...policy.callers].sort(),
      capabilities: [...policy.capabilities].sort(),
    };
  }
  if (
    value.rules &&
    !Object.values(operations).some((op) =>
      op.capabilities.some((c) => c.startsWith("match.")),
    )
  )
    fail();
  let room;
  if (Object.hasOwn(value, "room")) {
    const policy = value.room;
    if (!policy || Object.keys(policy).length !== 3 ||
        !Array.isArray(policy.callers) || !policy.callers.length ||
        policy.callers.length > 32 ||
        new Set(policy.callers).size !== policy.callers.length ||
        policy.callers.some((caller) =>
          !["player", "publisher", "guest"].includes(caller) && !validDid(caller),
        ) ||
        !Number.isInteger(policy.tickHz) || policy.tickHz < 1 || policy.tickHz > 30 ||
        !Number.isInteger(policy.capacity) || policy.capacity < 1 || policy.capacity > 8)
      fail();
    room = { callers: [...policy.callers].sort(), tickHz: policy.tickHz, capacity: policy.capacity };
  }
  return {
    module: value.module,
    ...(value.rules ? { rules: value.rules } : {}),
    abi: 1,
    operations,
    ...(room ? { room } : {}),
  };
}
const encoder = new TextEncoder();
export function checkManifest(record, assetDid = assetServiceDid) {
  if (
    record?.$type !== collection ||
    !pathOK(record.entry) ||
    !/\.html?$/i.test(record.entry) ||
    !Array.isArray(record.files) ||
    !record.files.length ||
    record.files.length > maxFiles ||
    encoder.encode(JSON.stringify(record)).length > maxManifest
  )
    throw Error("Invalid build manifest.");
  buildServices(record.services);
  checkFiles(record.files);
  if (
    (record.services || []).includes("worker") !==
    Object.hasOwn(record, "worker")
  )
    throw Error("Declare both the worker service and its descriptor.");
  if ((record.services || []).includes("room-worker") && !record.worker)
    throw Error("Invalid room worker service.");
  if (Object.hasOwn(record, "worker")) {
    const worker = workerDescriptor(record.worker);
    if ((record.services || []).includes("room-worker") !== !!worker.room)
      throw Error("Invalid room worker service.");

    for (const path of [worker.module, worker.rules].filter(Boolean)) {
      const file = record.files.find((f) => f.path === path);
      if (!file || file.blob.size < 8 || file.blob.size > maxWorker)
        throw Error("Include the declared Wasm worker (up to 512 KiB).");
    }
  }
  if (record.agent) {
    const a = agentAction(record.agent);
    if (
      !record.files.some(
        (f) =>
          f.path === a.instructions && f.blob.size > 0 && f.blob.size <= 65536,
      )
    )
      throw Error("The agent guide must be a release file of 1–65536 bytes.");
  }
  if (!record.files.some((file) => file.path === record.entry))
    throw Error("Missing game entry.");
  if (
    record.assets &&
    (!assetReference(record.assets, assetDid) ||
      record.files.some((file) => !isCode(file.path, record.agent)))
  )
    throw Error("Invalid split game build.");
}
export const assetCollection = "sg.com.holotype.game.assetSet";
export const grantCollection = "sg.com.holotype.game.assetGrant";

export const assetPrefix =
  "at://" + assetServiceDid + "/" + assetCollection + "/";
export const isCode = (path, agent) =>
  path === agent?.instructions || /\.(?:html?|[cm]?js|css|wasm)$/i.test(path);
export function assetReference(ref, did = assetServiceDid) {
  const prefix = "at://" + did + "/" + assetCollection + "/";
  return (
    typeof ref?.uri === "string" &&
    ref.uri.startsWith(prefix) &&
    /^[a-f0-9]{64}$/.test(ref.uri.slice(prefix.length)) &&
    recordCid.test(ref.cid)
  );
}
function checkFiles(files) {
  if (!Array.isArray(files) || !files.length || files.length > maxFiles)
    throw Error("Invalid file count.");
  const paths = new Set();
  let total = 0;
  for (const { path, blob } of files) {
    if (
      !pathOK(path) ||
      paths.has(path) ||
      blob?.$type !== "blob" ||
      !blobCid.test(blob.ref?.$link) ||
      !Number.isSafeInteger(blob.size) ||
      blob.size < 0 ||
      blob.size > maxFile ||
      typeof blob.mimeType !== "string" ||
      blob.mimeType.length > 128
    )
      throw Error("Invalid release file.");
    paths.add(path);
    total += blob.size;
  }
  if (total > maxBuild) throw Error("Build exceeds the release size limit.");
}
export function checkSplitFiles(manifest, set, owner) {
  if (
    set?.$type !== assetCollection ||
    set.publisher !== owner ||
    !Array.isArray(set.files) ||
    !set.files.length ||
    set.files.some((f) => isCode(f.path, manifest.agent))
  )
    throw Error("Invalid asset set for this publisher.");
  const files = [...manifest.files, ...set.files];
  checkFiles(files);
  return files;
}
export async function sha256Hex(value) {
  const digest = await crypto.subtle.digest(
    "SHA-256",
    typeof value === "string" ? encoder.encode(value) : value,
  );
  return Array.from(new Uint8Array(digest), (b) =>
    b.toString(16).padStart(2, "0"),
  ).join("");
}
export function assetPlan(files) {
  if (!Array.isArray(files) || !files.length || files.length > maxFiles)
    throw Error("Invalid asset count.");
  let total = 0;
  const paths = new Set();
  const sizes = new Map();
  const sorted = files
    .map(({ path, cid, size }) => {
      if (
        !pathOK(path) ||
        isCode(path) ||
        paths.has(path) ||
        (sizes.has(cid) && sizes.get(cid) !== size) ||
        !blobCid.test(cid) ||
        !Number.isSafeInteger(size) ||
        size < 0 ||
        size > maxFile
      )
        throw Error("Invalid asset path, size or CID.");
      paths.add(path);
      sizes.set(cid, size);
      total += size;
      return { path, cid, size };
    })
    .sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
  if (total > maxBuild) throw Error("Assets exceed the release size limit.");
  return sorted;
}
export const assetPlanKey = (owner, plan) =>
  sha256Hex(JSON.stringify([owner, assetPlan(plan)]));
export async function manifestKey(record, assetDid = assetServiceDid) {
  checkManifest(record, assetDid);
  const files = record.files
    .map(({ path, blob }) => [path, blob.ref.$link, blob.size, blob.mimeType])
    .sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
  const digest = await crypto.subtle.digest(
    "SHA-256",
    encoder.encode(
      JSON.stringify([
        record.entry,
        files,
        ...(record.services?.length ? [buildServices(record.services)] : []),
        ...(record.assets ? [[record.assets.uri, record.assets.cid]] : []),
        ...(record.agent ? [{ agent: agentAction(record.agent) }] : []),
        ...(record.worker ? [{ worker: workerDescriptor(record.worker) }] : []),
      ]),
    ),
  );
  return Array.from(new Uint8Array(digest, 0, 16), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}

export function gameURL(kind, did, key, origin = gatewayOrigin) {
  if (
    !validDid(did) ||
    !(
      (kind === "g" && /^[2-7a-z]{13}$/.test(key)) ||
      (kind === "b" && /^[a-f0-9]{32}$/.test(key))
    )
  )
    throw Error("Unsupported game address.");
  return new URL(
    "/" +
      kind +
      "/" +
      (plcDid.test(did) ? did.slice(8) : did) +
      "/" +
      key +
      "/",
    origin,
  ).href;
}

export function cidOfDigest(digest) {
  const prefix = [1, 0x55, 0x12, 0x20],
    alphabet = "abcdefghijklmnopqrstuvwxyz234567";
  let result = "b",
    bits = 0,
    value = 0;
  for (const byte of [...prefix, ...new Uint8Array(digest)]) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      result += alphabet[(value >>> bits) & 31];
    }
  }
  if (bits) result += alphabet[(value << (5 - bits)) & 31];
  return result;
}

export async function fileCid(bytes) {
  return cidOfDigest(await crypto.subtle.digest("SHA-256", bytes));
}
