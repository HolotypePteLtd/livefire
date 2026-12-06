# Livefire site

Landing page + documentation site (Astro + Starlight, static build) with
machine-readable agent endpoints.

## Node versions

The build is verified on **Node 22, 24 and 26** (22.23.5, 24.19.0 and
26.13.1 at the time of verification; Node 26 is the current LTS).
`apps/site/package.json` enforces `engines: >=22 <27` and pins the build-critical
toolchain (`astro`, `@astrojs/starlight`) to exact versions, so a fresh
`npm ci` resolves the same dependency set everywhere. `apps/site/.nvmrc` (24) is
the canonical version for local development, Volta and CI.

Always install with **`npm ci`** (or `npm install` with the committed
`package-lock.json` present) — never `npm update`. If a build fails with a
SyntaxError such as astro-expressive-code's `Failed to load syntax
highlighter ... Invalid or unexpected token`, the dependency tree on that
machine is stale or corrupted (shiki grammar bundles fail to parse when
truncated by an interrupted install or a bad npm cache): remove
`node_modules`, optionally `npm cache clean --force`, then `npm ci` again.
npm on Node 26+ may also print `install-scripts` warnings for nested
esbuild copies (wrangler's); the site build does not depend on those
postinstall scripts.

## Build & verify

```sh
npm ci
npm run build
```

`npm run build` compiles the Dart directory renderer and then builds the static site:

1. `dart tool/static.dart gen` — generates `public/llms.txt` and
   `public/llms-full.txt` **from the same sources the site renders** (the
   Starlight pages plus the repository documents they embed), so they cannot
   drift.
2. `dart tool/static.dart spec` — cross-checks `public/spec/rooms-protocol.json`
   against the implementation: every hub frame documented in the spec must
   literally appear in `packages/livefire/lib/src/room_hub.dart` (plus
   `snapshot_codec.dart`, which produces the `state`/`baseline`/`snapshot`
   frames) and vice versa; authority-delegated frames (`publish`,
   `publishRoom`, `input`) are verified against their implementations in
   `livefire_server`. The build fails on any mismatch.
3. `astro build` — emits static files to `dist/`.

The wire-protocol spec itself is hand-curated from reading the source (see
its `sources` map); the script keeps it honest.

## Layout

| Path | Source |
| --- | --- |
| `/` games (`src/pages/index.astro`) | player directory; the Pages Function renders the public catalog, with a browser fallback for static hosts |
| `/docs/` Overview | distilled |
| `/docs/multiplayer-server/` | README.md quickstart + examples/counter + the former chat / put-my-game-online recipes |
| `/docs/shared-state-rooms/` | docs/room_templates.md (relay), distilled |
| `/docs/physics-rooms/` | docs/room_templates.md (physics), distilled |
| `/docs/accounts/` | docs/identity.md (server config parts), distilled |
| `/docs/where-accounts-live/` | new: where accounts live (Bluesky default / self-hosted Jetstream / PDS / auth), fact-checked against `packages/livefire` (`atproto.dart`) + `apps/livefire_node/lib/src/node_config.dart` |
| `/docs/how-it-works/` | docs/protocol.md, distilled (URL /docs/concepts/ redirects here) |
| `/docs/protocol/` | message table derived from `room_hub.dart` + `docs/protocol.md` embedded via markdown import |
| `/docs/templates/` | `docs/room_templates.md` embedded via markdown import |
| `/docs/api/` | `docs/control_plane_api.md` embedded via markdown import |
| `/docs/panel/` | new: the developer panel (`/panel`) — Bluesky sign-in, adminDids, key lifecycle |
| `/docs/self-hosting/` | `docker-compose.yml`, `deploy/Caddyfile`, `deploy/node.example.json`, plus the full deployment in `deploy/self-host/` |
| `/llms.txt`, `/llms-full.txt` | generated at build time |
| `/spec/rooms-protocol.json` | curated from `packages/livefire` sources, cross-checked at build time |
| `/spec/room-authority.md` | curated from `room_authority.dart` + `room_hub.dart` call sites |

Pages that mirror repository documents embed them with Astro markdown
imports (no copies); pages that distill note their source at the bottom.

## Deploying to Cloudflare Pages (alternative to the compose/Caddy path)

The site is plain static output, so besides the compose/Caddy service
below it can be deployed to Cloudflare Pages — e.g. docs on Cloudflare,
node API on Hetzner. Both paths coexist; nothing about the Astro build or
the compose wiring assumes either one.

- `wrangler.toml` configures the Pages project (`livefire`, output
  `dist/`, **Pages not Workers static assets** — the choice and its
  reasoning are documented in that file's comments). It contains no
  secrets; the token lives in `CLOUDFLARE_API_TOKEN` (plus
  `CLOUDFLARE_ACCOUNT_ID` in CI).
- `wrangler` is pinned as a devDependency, and `npm run deploy:cloudflare`
  builds then deploys in one step.

### Path A — direct upload (wrangler)

```sh
cd apps/site
export CLOUDFLARE_API_TOKEN=<pages:edit token>   # from dash.cloudflare.com → My Profile → API Tokens
npm ci
npm run deploy:cloudflare
# equivalent long form:
#   npm run build:pages && npx wrangler pages deploy
```

The complete [self-hosting example](../../deploy/self-host/README.md) explains
how to run the site and publisher with your own node and gateway. To use
Cloudflare Pages, copy [wrangler.example.toml](wrangler.example.toml) to
`wrangler.toml`, set your project and D1 database binding, then set
`PUBLISHER_ORIGIN`, `GAME_ORIGIN`, `ASSET_NODE_ORIGIN`, `ASSET_PDS_ORIGIN`,
and `ASSET_DID` when running `npm run build:pages`. Use `apps/site` as the
working directory and `dist` as the artifact directory.

## Serving (docker compose)

The site is wired into `docker-compose.yml` as a **one-shot init
container**:

- `site` builds `dist/` in a `node:24-alpine` stage and copies it into the
  shared `rooms-site` volume, then exits (`restart: "no"`).
- `caddy` mounts `rooms-site:/srv/site:ro` and serves it with `file_server`
  for every path that is not `/v1/*` or `/play/*` (those are proxied to
  `rooms-node:8787`), gated by
  `depends_on: site: condition: service_completed_successfully` so Caddy
  never starts before the files exist.

The build context is the **repository root** (not `apps/site/`) because the docs
pages markdown-import `../../docs/*.md` and the build-time spec check reads
`../../packages/...`. Since the root `.dockerignore` excludes `docs/` for the
node image, this Dockerfile uses its own `apps/site/Dockerfile.dockerignore`
(BuildKit per-Dockerfile ignore files).

The GitHub links on the landing page point at
`https://github.com/HolotypePteLtd/livefire` — adjust if the repository
moves.

## Editing

- Docs pages: `src/content/docs/docs/*.md(x)` (the nested `docs/` directory
  is what puts them under `/docs/…`).
- Player directory: `src/pages/index.astro`, `tool/pages.dart`, and `lib/src/directory_cards.dart`. Developer home: `src/pages/developers/index.astro`.
- Agent specs: `public/spec/*` (committed; validated at build time).
- Docs config: `tool/astro_config.dart`.
