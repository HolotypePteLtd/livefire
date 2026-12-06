# Self-host Livefire

This Compose example runs the publishing site, game gateway, Livefire Node,
personal data server (PDS), and worker runtime. It uses SQLite volumes for
Livefire services and Caddy for HTTPS. Use a host you administer with Docker
Compose and Dart 3.12 or later.

## Prepare the domain

For `example.org`, point these DNS names at your host’s public IPv4 address:

- `publish.example.org` for the game directory and publishing page
- `games.example.org` (or ideally a **separate root domain** such as `example-games.net`, passed via `--game-host`) for game play links so untrusted uploaded games are isolated from your primary domain's cookies
- `node.example.org` for player sign-in, identity, and the Room API
- `pds.example.org` and `*.pds.example.org` for the PDS and its account handles
- `executor.example.org` and `rooms-runtime.example.org` for calls from the game gateway to the worker runtime

Allow inbound TCP 80 and 443 for HTTPS and make those origins reachable from
the containers. Caddy uses the PDS certificate check for account subdomains.
The worker listeners require the gateway’s shared token. [PDS domain setup](https://github.com/bluesky-social/pds#configure-dns-for-your-domain)

## Start and provision the installation

From the repository root:

```sh
(cd apps/site && dart pub get)
cd deploy/self-host
dart ../../apps/site/tool/install.dart init example.org admin@example.org --game-host example-games.net
docker compose --env-file .local/installation.env up -d pds node caddy
```

Omit `--game-host` to default the gateway to `games.<domain>`. Add your AT Protocol DID as a fourth positional argument to `init` if you want the node’s
Developer Panel. The script stores the generated keys and node configuration
in the private `.local/` directory. Keep that directory and the persistent
volumes in your backup plan.

After the PDS and node respond over HTTPS, create the installation’s
asset account and start the rest:

```sh
curl -fsS https://pds.example.org/xrpc/_health
curl -sS -o /dev/null -w '%{http_code}\n' https://node.example.org/v1/rooms
dart ../../apps/site/tool/install.dart assets
docker compose --env-file .local/installation.env up -d --build
```

The node’s unauthenticated Room API returns `401` once it is listening.
The asset command sets the publisher’s asset DID and stores its recovery
key locally. The site build uses those public installation settings to
generate its OAuth metadata and publisher assets.

## Publish and play

1. Open `https://publish.example.org/publish/` and sign in with an AT
   Protocol account, such as an existing Bluesky account.
2. Upload a browser build, open the preview, and publish. Look for the
   listing at `https://publish.example.org/`.
3. Open the play link. For a build with a room worker, sign in through
   **Player account** on two browser sessions and use the game’s invitation
   to enter the same room.

Check the gateway capability document at
`https://games.example.org/.well-known/livefire-hosting`. The `room-worker`
service indicates that the gateway has been configured for realtime
workers. Publishing a worker preview also checks the runtime itself.
The [worker guide](../../docs/worker-abi.md#realtime-room-workers) has
the manifest and browser API.

For the CLI, set `defaultContext` to a name in your local
`~/.config/livefire/config.json`. Provide `publisher`, `gateway`, and
`assetDid` under that context. Read the asset DID from the installation
settings without sharing the rest of that file. [CLI configuration](../../apps/cli/README.md)

Cloudflare deployments can use the example Wrangler configs in the site
and gateway apps. Add your own project and database bindings, and supply
the same installation settings. [Site example](../../apps/site/wrangler.example.toml) · [Gateway example](../../apps/game_gateway/wrangler.example.jsonc)
