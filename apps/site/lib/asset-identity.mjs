import { nodeOrigin as assetNode, pdsOrigin as assetPds } from "../../game_gateway/hosting-config.mjs";
export { assetNode, assetPds };
const enc = new TextEncoder();
function base64url(bytes) {
  return btoa(String.fromCharCode(...new Uint8Array(bytes)))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(/=+$/, "");
}
export async function signRecovery(jwk, did, nonce) {
  const part = (obj) => base64url(enc.encode(JSON.stringify(obj)));
  const key = await crypto.subtle.importKey(
    "jwk",
    jwk,
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  const body =
    part({ alg: "ES256" }) +
    "." +
    part({ iss: did, sub: did, nonce, iat: Math.floor(Date.now() / 1000) });
  return (
    body +
    "." +
    base64url(
      await crypto.subtle.sign(
        { name: "ECDSA", hash: "SHA-256" },
        key,
        enc.encode(body),
      ),
    )
  );
}
export async function identityCall(path, data, node = assetNode) {
  const response = await fetch(node + path, {
    redirect: "manual",
    signal: AbortSignal.timeout(15000),
    ...(data
      ? {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify(data),
        }
      : {}),
  });
  const body = await response.json();
  return { ok: response.ok, body };
}
