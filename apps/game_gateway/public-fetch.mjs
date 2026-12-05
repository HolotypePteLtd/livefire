// Resolve once and connect to that exact public IPv4 address. TLS still checks
// the original hostname. This read-only transport never carries credentials.
import { resolve4 } from "node:dns/promises";
import { BlockList, isIPv4 } from "node:net";
import { request } from "node:https";
import { Readable } from "node:stream";

const reserved = new BlockList();
for (const [address, bits] of [
  ["0.0.0.0", 8],
  ["10.0.0.0", 8],
  ["100.64.0.0", 10],
  ["127.0.0.0", 8],
  ["169.254.0.0", 16],
  ["172.16.0.0", 12],
  ["192.0.0.0", 24],
  ["192.0.2.0", 24],
  ["192.88.99.0", 24],
  ["192.168.0.0", 16],
  ["198.18.0.0", 15],
  ["198.51.100.0", 24],
  ["203.0.113.0", 24],
  ["224.0.0.0", 4],
  ["240.0.0.0", 4],
])
  reserved.addSubnet(address, bits);
export function publicAddress(ip) {
  return isIPv4(ip) && !reserved.check(ip);
}
export async function publicFetch(target, { signal } = {}) {
  const url = new URL(target);
  if (url.protocol !== "https:" || url.port || url.username || url.password)
    throw Error("Public PDS reads require HTTPS on port 443.");
  const addresses = await resolve4(url.hostname);
  if (!addresses.length || !addresses.every(publicAddress))
    throw Error("Non-public repository address.");
  signal?.throwIfAborted();
  return new Promise((resolve, reject) => {
    const upstream = request(
      {
        hostname: addresses[0],
        servername: url.hostname,
        agent: false,
        signal,
        headers: { host: url.host },
        path: url.pathname + url.search,
      },
      (response) => {
        const status = response.statusCode;
        if (status >= 300 && status < 400) {
          response.destroy();
          reject(Error("Repository redirect refused."));
          return;
        }
        const headers = new Headers();
        for (const [name, value] of Object.entries(response.headers))
          if (value !== undefined) headers.set(name, String(value));
        if ([204, 304].includes(status)) {
          response.resume();
          resolve(new Response(null, { status, headers }));
        } else
          resolve(new Response(Readable.toWeb(response), { status, headers }));
      },
    );
    upstream.on("error", reject);
    upstream.end();
  });
}
