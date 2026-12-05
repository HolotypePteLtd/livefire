// Public HTTPS origins only. Edge lookups never forward player credentials or follow redirects.
export const plcDid = /^did:plc:[a-z2-7]{24}$/;
function domain(host) {
  return (
    host.length <= 253 &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$/.test(host) &&
    !/\.(?:local|localhost|internal|arpa|onion|test|invalid)$/.test(host)
  );
}
export function validDid(did) {
  return (
    typeof did === "string" &&
    (plcDid.test(did) || (did.startsWith("did:web:") && domain(did.slice(8))))
  );
}
export async function publicBytes(response, limit) {
  if (Number(response.headers.get("content-length")) > limit)
    throw Error("Response too large.");
  const reader = response.body.getReader(),
    chunks = [];
  let total = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      total += value.length;
      if (total > limit) {
        await reader.cancel();
        throw Error("Response too large.");
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  const result = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    result.set(chunk, offset);
    offset += chunk.length;
  }
  return result;
}
export async function fetchWithoutRedirects(url, init, transport = fetch) {
  const response = await transport(url, { ...init, redirect: "manual" });
  if (response.status >= 300 && response.status < 400) {
    await response.body?.cancel();
    throw Error("Unexpected upstream redirect.");
  }
  return response;
}

export async function publisherPds(did, transport = fetch) {
  if (!validDid(did)) throw Error("Invalid AT Protocol DID.");
  const docUrl = new URL(
    plcDid.test(did)
      ? "https://plc.directory/" + did
      : "https://" + did.slice(8) + "/.well-known/did.json",
  );
  const response = await fetchWithoutRedirects(
    docUrl,
    {
      signal: AbortSignal.timeout(8000),
      cf: {
        cacheTtlByStatus: { "200-299": 60, "400-599": 0 },
        cacheEverything: true,
      },
    },
    transport,
  );
  if (!response.ok) throw Error("Publisher identity unavailable.");
  const doc = JSON.parse(
    new TextDecoder().decode(await publicBytes(response, 65536)),
  );
  if (doc.id !== did) throw Error("Unexpected DID document.");
  const service = doc.service?.find(
    (s) =>
      s?.type === "AtprotoPersonalDataServer" &&
      [did + "#atproto_pds", "#atproto_pds"].includes(s.id),
  );
  const url = new URL(service?.serviceEndpoint);
  if (
    url.protocol !== "https:" ||
    !domain(url.hostname) ||
    url.username ||
    url.password ||
    url.pathname !== "/" ||
    url.search ||
    url.hash
  )
    throw Error("Invalid public PDS endpoint.");
  return url.origin;
}
