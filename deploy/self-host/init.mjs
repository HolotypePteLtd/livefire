import { execFileSync } from "node:child_process";
import { createECDH, generateKeyPairSync, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";

const file = (name) => fileURLToPath(new URL(".local/" + name, import.meta.url));
const hex = () => randomBytes(32).toString("hex");
const base64 = () => randomBytes(32).toString("base64");
const dns = /^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*$/;
const [command, domain, email, adminDid] = process.argv.slice(2);
const envFile = file("installation.env");
if (command === "init") {
  if (!dns.test(domain ?? "") || !/^[^\s"'=]+@[^\s"'=]+$/.test(email ?? "") ||
      (adminDid && !/^did:(?:plc:[a-z2-7]{24}|web:[a-zA-Z0-9.-]+)$/.test(adminDid))) {
    throw Error("Usage: node init.mjs init example.org admin@example.org [admin-did]");
  }
  mkdirSync(file(""), { mode: 0o700 });
  const site = "publish." + domain, game = "games." + domain, node = "node." + domain;
  const pds = "pds." + domain;
  const plc = createECDH("secp256k1");
  plc.generateKeys();
  const password = hex();
  const env = {
    SITE_HOST: site, GAME_HOST: game, NODE_HOST: node, PDS_HOST: pds,
    EXECUTOR_HOST: "executor." + domain, ROOM_HOST: "rooms-runtime." + domain,
    ACME_EMAIL: email,
    PDS_JWT_SECRET: hex(), PDS_ADMIN_PASSWORD: password,
    PDS_PLC_ROTATION_KEY: plc.getPrivateKey().toString("hex").padStart(64, "0"),
    LIVEFIRE_CREDENTIALS_KEY: base64(),
    WORKER_EXECUTOR_TOKEN: hex(), WORKER_SESSION_KEY: hex(),
    WORKER_ENCRYPTION_KEY: base64().replaceAll("+", "-").replaceAll("/", "_"),
  };
  const keys = generateKeyPairSync("ec", { namedCurve: "prime256v1" }).privateKey.export({ format: "jwk" });
  writeFileSync(file("oauth-client-jwks.json"), JSON.stringify({ ...keys, kid: hex(), alg: "ES256" }), { flag: "wx", mode: 0o644 });
  writeFileSync(file("node.json"), JSON.stringify({
    publicBaseUrl: "https://" + node,
    nodeSecret: hex(), apiKeys: { bootstrap: hex() },
    adminDids: adminDid ? [adminDid] : [],
    dataDir: "/var/lib/rooms", listen: { address: "0.0.0.0", port: 8787 },
    allowedOrigins: ["https://" + site, "https://" + game],
    auth: { providers: ["guest", "atproto"], atproto: {
      clientName: "Livefire", entrywayUrl: "https://bsky.social",
      plcDirectoryUrl: "https://plc.directory", jwksPath: "/etc/rooms/oauth-client-jwks.json",
    } },
    ident: { pdsUrl: "https://" + pds, serviceKey: password, handleDomain: pds },
    hub: {},
  }, null, 2) + "\n", { flag: "wx", mode: 0o644 });
  writeFileSync(envFile, Object.entries(env).map(([key, value]) => key + "=" + value).join("\n") + "\n", { flag: "wx", mode: 0o600 });
  console.log("Created local configuration for " + domain + ".");
} else if (command === "assets") {
  const env = readFileSync(envFile, "utf8");
  const get = (key) => env.match(new RegExp("^" + key + "=(.+)$", "m"))?.[1];
  if (get("ASSET_DID")) throw Error("The asset account is already configured.");
  const key = file("asset.jwk");
  const did = execFileSync(process.execPath, [
    fileURLToPath(new URL("../../apps/site/scripts/provision-asset-account.mjs", import.meta.url)), key,
  ], { encoding: "utf8", env: {
    ...process.env, ASSET_HANDLE: "livefire-assets." + get("PDS_HOST"),
    ASSET_NODE_ORIGIN: "https://" + get("NODE_HOST"), ASSET_PDS_ORIGIN: "https://" + get("PDS_HOST"),
  } }).trim();
  if (!/^did:plc:[a-z2-7]{24}$/.test(did)) throw Error("The asset account did not return a DID.");
  const keyJson = JSON.stringify(JSON.parse(readFileSync(key, "utf8")));
  writeFileSync(envFile, "ASSET_DID=" + did + "\nASSET_SIGNING_KEY='" + keyJson + "'\n", { flag: "a" });
  console.log("Configured the installation's asset account.");
} else {
  throw Error("Use init or assets.");
}
