import rules from "./build/release_rules.mjs";
import { assetServiceDid, gatewayOrigin } from "./hosting-config.mjs";

export { assetServiceDid, gatewayOrigin };
export const { collection, catalog, assetCollection, grantCollection } =
  rules.collections;
export const { maxManifest, maxBuild, maxFile } = rules.limits;

export const validDid = (did) =>
  typeof did === "string" && rules.validDid(did);
export const validRecordCid = (cid) =>
  typeof cid === "string" && rules.validRecordCid(cid);
export const validBlobCid = (cid) =>
  typeof cid === "string" && rules.validBlobCid(cid);
export const pathOK = (path) =>
  typeof path === "string" && rules.validPath(path);
export const validOperationName = (name) =>
  typeof name === "string" && rules.validOperationName(name);

export const workerDescriptor = (worker) =>
  JSON.parse(rules.workerDescriptor(JSON.stringify(worker)));
export const releaseCollections = (worker) =>
  worker == null
    ? []
    : JSON.parse(rules.releaseCollections(JSON.stringify(worker)));
export const checkSplitFiles = (manifest, set, owner) =>
  JSON.parse(
    rules.checkSplitFiles(JSON.stringify(manifest), JSON.stringify(set), owner),
  );

export const assetPlan = (plan) =>
  JSON.parse(rules.assetPlan(JSON.stringify(plan)));
export const assetPlanKey = async (owner, plan) =>
  rules.assetPlanKey(owner, JSON.stringify(plan));
export async function manifestKey(record, assetDid = assetServiceDid) {
  return rules.manifestKey(JSON.stringify(record), assetDid);
}

export const gameURL = (kind, did, key, origin = gatewayOrigin) =>
  rules.gameUrl(origin, kind, did, key);

// The runtime hashes blob bytes with Web Crypto. Dart encodes the digest as a CID.
export const cidOfDigest = (digest) => rules.cidOfDigest(new Uint8Array(digest));
export const fileCid = async (bytes) =>
  cidOfDigest(await crypto.subtle.digest("SHA-256", bytes));

export async function sha256Hex(value) {
  const bytes = typeof value === "string" ? new TextEncoder().encode(value) : value;
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return Array.from(new Uint8Array(digest), (byte) =>
    byte.toString(16).padStart(2, "0"),
  ).join("");
}
