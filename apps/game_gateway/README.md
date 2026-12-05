# Self-host the Game Gateway

Run the same publisher and verified game delivery path on your own domains. The Game Gateway uses Node 24 or later, SQLite, and a hosted PDS. A single host can run it alongside the Livefire Node, publishing page, and Worker Runtime.

| Setting | Purpose |
| --- | --- |
| `GAME_ORIGIN` | Public HTTPS origin dedicated to the player and uploaded games |
| `PUBLISHER_ORIGIN` | Separate HTTPS origin for the trusted publisher |
| `ASSET_NODE_ORIGIN`, `ASSET_PDS_ORIGIN` | Trusted node and PDS of the asset account managed by the Livefire Server Admin |
| `ASSET_DID`, `ASSET_SIGNING_KEY` | Asset account DID and private recovery JWK. Supply the key only to the host. |
| `GAME_DATA` | Path to the persistent gateway SQLite database |
| `PORT`, `LISTEN_HOST` | Listening address, default `127.0.0.1:8081` |

1. Provision an asset account on your hosted PDS with `apps/site/scripts/provision-asset-account.mjs`. Set `ASSET_HANDLE`, `ASSET_NODE_ORIGIN` and `ASSET_PDS_ORIGIN` to your own values before running that script. It creates a private recovery key file and prints the DID. This changes the configured PDS.
2. From the repository root, run `dart apps/game_gateway/tool/build.dart` before starting `node apps/game_gateway/selfhost.mjs`. The Docker image compiles the Dart gateway rules and browser player. Persist the database directory. Direct the dedicated game origin to this listener through your HTTPS reverse proxy. Keep the public ingress separate from the private executor token and port.
3. Build the publisher with `python3 apps/publisher/tool/build.py`. Set the same public origin variables and asset DID in the build environment. Serve its output at `/publish/` on the publisher origin and proxy `/api/asset-uploads` and its subpaths to the game host. The publisher uses your node's games directory and AT Protocol OAuth. It can run with optional managed sign-in providers disabled. The metadata served at `/publish/oauth-client.json` must exactly match the public publisher origin.
4. For privileged workers, configure the gateway's identity and executor settings and the executor’s persistent volume and provider profiles according to the [Worker Runtime guide](../worker_runtime/README.md). The executor and node connections require trusted HTTPS origins. For release-specific agent handoffs, also serve the publisher's agent guide and callback service on the publisher origin.
5. Sign in to the publisher, select a built folder and open its preview. The publisher writes code to its author's PDS. The host accepts an asset upload only with a valid release grant and only serves bytes that match the pinned asset set and blob CIDs. It resolves public PDS addresses over HTTPS and requires public IPv4 connectivity. The local SQLite room implementation uses versioned writes. The gateway needs no Cloudflare account or cache.

The publisher's retention control creates an independent verified copy in the local gateway database. Back up that database with SQLite's backup API. The release archive allows 1 GiB of static file storage by default. The retained URL is scoped to the game and immutable build key. A deleted listing stops new matches. Closed matches keep 30 days of replay availability after the last match in the release closes. An interrupted ruling holds the release pending redelivery. The Livefire Server Admin can remove a retained release with `node apps/game_gateway/build/takedown.mjs DATABASE SCOPE BUILD_KEY`. This deletes the hosted archive and its replay rows without modifying any PDS. Restore missing data using database and PDS backups.

The release, asset plan, and CID rules come from the shared Dart publishing
SDK. The gateway loads the generated JavaScript module at startup. To build for
Cloudflare, run Wrangler from `apps/game_gateway` with the example
configuration. The custom build compiles the rules and both browser player scripts. The Pages
`build:pages` command also compiles the rules for the directory and asset upload API.

From the repository root, run the gateway and site fixtures with:

```sh
dart apps/game_gateway/tool/build.dart
node --test apps/game_gateway/*.test.mjs apps/site/lib/*.test.mjs
```
