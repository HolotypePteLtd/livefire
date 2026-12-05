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
let cached;
export async function assetToken(env, refresh = false) {
  const account = [
    env.ASSET_DID,
    env.ASSET_PDS_ORIGIN ?? assetPds,
    env.ASSET_NODE_ORIGIN ?? assetNode,
  ].join(" ");
  if (!refresh && cached?.account === account && cached.until > Date.now())
    return cached.token;
  for (let retry = 0; retry < 3; retry++) {
    const challenge = await identityCall(
      "/ident/nonce?did=" + encodeURIComponent(env.ASSET_DID),
      undefined,
      env.ASSET_NODE_ORIGIN,
    );
    if (!challenge.ok || !challenge.body.nonce) break;
    const nonce = challenge.body.nonce;
    const result = await identityCall(
      "/ident/recover",
      {
        did: env.ASSET_DID,
        nonce,
        assertion: await signRecovery(
          JSON.parse(env.ASSET_SIGNING_KEY),
          env.ASSET_DID,
          nonce,
        ),
      },
      env.ASSET_NODE_ORIGIN,
    );
    if (
      result.ok &&
      result.body.did === env.ASSET_DID &&
      result.body.pdsUrl?.replace(/\/$/, "") ===
        (env.ASSET_PDS_ORIGIN ?? assetPds) &&
      result.body.accessJwt
    ) {
      cached = {
        account,
        token: result.body.accessJwt,
        until: Date.now() + 120000,
      };
      return cached.token;
    }
    if (result.body.error?.code !== "invalid_nonce") break;
  }
  throw Error("Asset account is temporarily unavailable.");
}
