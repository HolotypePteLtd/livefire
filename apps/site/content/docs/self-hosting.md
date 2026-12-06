---
title: Self-host Livefire
description: A guide for Livefire Server Admins deploying a node or running their own game hosting services.
---

Use this guide if you're the [Livefire Server Admin](/docs/glossary/#people-and-permissions) deploying your own Livefire services. If you want Livefire to host your game, start with the [hosted publishing guide](/docs/games-hub/).

## Run a Livefire Node

Follow the [deployment walkthrough](/docs/multiplayer-server/#4-put-the-server-on-the-internet) to bring the node online. The shipped `docker-compose.yml` runs the node behind Caddy and serves these docs from the same origin. Caddy requests the TLS certificate and proxies WebSocket connections.

For publishing and game hosting, use the [complete Compose example](https://github.com/HolotypePteLtd/livefire/tree/master/deploy/self-host). The [sample installation](/docs/sample-installation/) explains how the services connect.

What comes up with `docker compose up -d`:

| Service | Role |
| --- | --- |
| `rooms-node` | the server binary (`apps/livefire_node`): `/v1/*` HTTP API + `/play/<roomKey>` WebSockets on one port, SQLite in the `rooms-data` volume |
| `site` | one-shot init container that builds this site and publishes `dist/` into the shared `rooms-site` volume |
| `caddy` | TLS (HTTP/2 + HTTP/3), proxies `/v1/*` and `/play/*` to the server, serves everything else (docs, `llms.txt`, `/spec/*`) from the site volume |

The build stage compiles the Dart node with `dart build cli`. The runtime
uses `debian:bookworm-slim` with `libsqlite3` and runs as an unprivileged
user. The stock node serves relay rooms. Published games can use
[Wasm room workers](/docs/detailed-guide/#declare-hosted-services).

Bluesky sign-in needs one extra file mounted — see
[Player accounts](/docs/accounts/). The same block powers the
[developer panel](/docs/panel/): add your DID to `adminDids` and
`https://<DOMAIN>/panel` becomes your key dashboard.

## Server config reference (`node.json`)

| Field | Type | Default / rule | Meaning |
| --- | --- | --- | --- |
| `publicBaseUrl` | string | — | Origin used to build room URLs (`wss://…/play/<key>`); must match the public domain behind Caddy |
| `nodeSecret` | string | 16+ chars | HMAC key for join/creator tokens; generate 32+ random characters |
| `apiKeys` | object | — | Service keys (name → secret) — **bootstrap ADMIN keys** (`Authorization: Bearer <key>`), hashed at boot |
| `dataDir` | string | `/var/lib/rooms` | SQLite directory (persist it — join-token consumption and room pins survive restarts) |
| `listen.port` | int | 8787, 1024–65535 | Server listen port (plain HTTP; TLS is the proxy's job) |
| `listen.address` | string | `0.0.0.0` | Bind address |
| `allowedOrigins` | string[] | — | Origin allowlist enforced before the WebSocket upgrade |
| `adminDids` | string[] | `[]` | DIDs allowed into the [developer panel](/docs/panel/) at `/panel` (sign in with Bluesky). Empty disables the panel; config `apiKeys` are bootstrap ADMIN keys, read-only there |
| `limits.maxRooms` | int | 256 | Concurrent rooms; beyond → `quota_exceeded` |
| `limits.maxReservedCapacity` | int | 4096 | Sum of room capacities; beyond → `quota_exceeded` |
| `limits.idleTtlSeconds` | int | 300 | Idle rooms stop ticking but keep room + state in memory |
| `limits.connectionsPerIpPerMinute` | int | 60 | Pre-upgrade per-IP throttle |
| `joinTokenTtlSeconds` | int | 900 (60–86400) | Issued join-token lifetime |
| `physics` | bool | `true` | Allows the physics template when an embedded node supplies a backend. |
| `auth` | object | `["guest"]` | Sign-in providers — see [Player accounts](/docs/accounts/) and the [Identity reference](/docs/identity/) |

Config is fail-fast: unknown or out-of-range fields abort startup.

## TLS via Caddy

`deploy/Caddyfile`:

```txt
{$DOMAIN} {
	encode zstd gzip
	handle /v1/* {
		reverse_proxy rooms-node:8787
	}
	handle /play/* {
		reverse_proxy rooms-node:8787
	}
	handle {
		root * /srv/site
		try_files {path} {path}/
		file_server
	}
}
```

- Set `DOMAIN` (and optionally `ACME_EMAIL`) in the compose environment;
  certificates are issued and renewed automatically.
- HTTP/3 is enabled (`443/udp` is published).
- The server's routes are explicit; everything else is the static site, so
  `https://your-domain/` is the docs, `https://your-domain/v1/…` the API,
  `https://your-domain/llms.txt` the agent index.

## Deployment checklist (e.g. Hetzner)

1. A server with Docker and ports 80/443 (TCP + UDP 443) open.
2. DNS A/AAAA record for your domain → server IP (must resolve before
   Let's Encrypt will issue).
3. `.env` with `DOMAIN` and `ACME_EMAIL`.
4. `node.json` from `deploy/node.example.json` — new `nodeSecret`, real
   `apiKeys`, your game origins in `allowedOrigins`, `publicBaseUrl` =
   `https://<DOMAIN>`.
5. `docker compose up -d --build`; check `docker compose ps` and
   `docker compose logs caddy`.
6. Smoke test: `curl -s https://<DOMAIN>/v1/rooms` → `401` (Caddy + server +
   auth all working); `https://<DOMAIN>/llms.txt` → this site.
7. Backups: the `rooms-data` volume (SQLite). Room **state** is memory-only
   by design; rooms are lazily recreated from their pinned config on the
   next join after a restart.

## Coolify and Traefik

Coolify can run the node on its own domain behind Traefik. Configure the
domain for the node’s container port 8787 and use that HTTPS origin as
`publicBaseUrl` in `node.json`. Keep the node config and SQLite volume on
the host. Use the [Coolify Compose example](https://github.com/HolotypePteLtd/livefire/tree/master/deploy/coolify)
for the node or the [complete installation](https://github.com/HolotypePteLtd/livefire/tree/master/deploy/self-host)
for game publishing and hosting.

## Running without Docker

```sh
cd apps/livefire_node
cp ../../deploy/node.example.json /tmp/node.json   # then edit secrets
dart run bin/node.dart --config /tmp/node.json
```

The server handles SIGINT/SIGTERM by draining (rooms closed, peers get 1001).
See the [HTTP API reference](/docs/api/) for the endpoint contract and its
implementation notes.

## Docs elsewhere, server here (split origins)

This compose file serves the docs from the same origin as the server
(`https://<DOMAIN>/`), which is the single-origin convenience path. The
site is plain static output, so it can equally be deployed to Cloudflare
Pages (docs there, server here — see `apps/site/README.md` for the wrangler and
git-integrated paths). That is two origins and nothing breaks:

- the site's internal links are same-origin paths (`/docs/…`,
  `/llms.txt`, `/spec/…`) — they resolve under whichever domain serves
  them;
- the API's base URL is not hardcoded anywhere in the site: the
  API reference documents `https://<your-server-domain>/v1/…`, and each
  server deployment advertises its own origin via `publicBaseUrl` in
  `node.json` (it builds the room URLs clients connect to).

---
*Generated from `docker-compose.yml`, `deploy/Caddyfile` and
`deploy/node.example.json` in the repository.*
