// Run with a private key file outside the checkout, then install it as a Pages secret.
import { readFile, writeFile, stat } from "node:fs/promises";
import {
  identityCall,
  signRecovery,
} from "../lib/asset-identity.mjs";
const assetHandle = process.env.ASSET_HANDLE;
const assetPds = process.env.ASSET_PDS_ORIGIN;
const node = process.env.ASSET_NODE_ORIGIN;
const filename = process.argv[2];
if (!assetHandle || !assetPds || !node)
  throw Error("Set ASSET_HANDLE, ASSET_PDS_ORIGIN and ASSET_NODE_ORIGIN.");
if (!filename) throw Error("Provide a path to the private service key file.");
let key;
try {
  if ((await stat(filename)).mode & 0o077)
    throw Error("Service key permissions must be 0600.");
  key = JSON.parse(await readFile(filename, "utf8"));
} catch (error) {
  if (error.code !== "ENOENT") throw error;
  const pair = await crypto.subtle.generateKey(
    { name: "ECDSA", namedCurve: "P-256" },
    true,
    ["sign", "verify"],
  );
  key = await crypto.subtle.exportKey("jwk", pair.privateKey);
  await writeFile(filename, JSON.stringify(key), { flag: "wx", mode: 0o600 });
}
const { kty, crv, x, y } = key;
const data = { handle: assetHandle, rotationPubJwk: { kty, crv, x, y } };
let result = await identityCall("/ident/device-account", data, node);
if (result.body.error?.code === "recovery_required") {
  const { did, nonce } = result.body;
  result = await identityCall(
    "/ident/device-account",
    {
      ...data,
      nonce,
      assertion: await signRecovery(key, did, nonce),
    },
    node,
  );
}
if (
  !result.ok ||
  result.body.handle !== assetHandle ||
  result.body.pdsUrl?.replace(/\/$/, "") !== assetPds ||
  !/^did:plc:[a-z2-7]{24}$/.test(result.body.did)
)
  throw Error(
    "Asset account registration failed: " +
      (result.body.error?.code || "unexpected session"),
  );
console.log(result.body.did);
