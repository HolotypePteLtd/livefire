# Livefire

**Authoritative multiplayer rooms, realtime chat, and server-side physics — self-hosted on a single port. And a games hub where the network is the catalog.**

Livefire is a transport-agnostic room engine with a fixed-step authoritative simulation loop, baseline/delta state replication, automatic reconnects, built-in chat and moderation, and optional AT Protocol (Bluesky) identity. Speak it from **Dart**, **TypeScript**, or **any language** over the open JSON/binary WebSocket protocol. **Publish your game; players own their data:** a published game is a record in the developer's own repository, players' progress and results are records in theirs, and the hub (`/hub/`) lists what the network holds with live player counts.

> **Package naming note:** The product is **Livefire** (renamed from Openfire; the TS SDK keeps a deprecated `Openfire` alias). The Dart packages were restructured into **`livefire`** (player SDK), **`livefire_server`** (embedder SDK) and **`livefire_node`** (runnable Livefire Node). The old names (`protocol`, `client`, `server_sdk`, `rooms_atproto`, `rooms_node`) remain as deprecated re-export shims until the announced breaking retirement, so existing imports keep compiling while they are re-pointed.

---

## How it fits together

```text
  Game Backend (your server)                  Players (Browser / Desktop / Mobile)
  ──────────────────────────                  ────────────────────────────────────
             │                                                 │
             │ 1. POST /v1/rooms                               │ 2. WebSocket
             │    Bearer <API key>                             │    wss://host/play/<roomKey>?token=<jt_…>
             ▼                                                 ▼
  ┌──────────────────────────────────────────────────────────────────────────────┐
  │                         Livefire Node (one port)                             │
  │                                                                              │
  │   /v1/*         Control plane   ──► create rooms, mint join tokens, drain    │
  │   /play/<key>   Data plane      ──► RoomHub (fixed-step sim, deltas, chat)   │
  │   /auth/*       AT Protocol     ──► Bluesky OAuth → DID-bound join tokens    │
  │   /ident/*      Guest ladder    ──► device accounts + recovery keys          │
  │   /v1/games, /hub/  Games hub    ──► directory of catalog records, feed       │
  │   /panel        Developer UI    ──► manage API keys, admins, audit log       │
  └──────────────────────────────────────────────────────────────────────────────┘
```

---


Use the [Livefire CLI](apps/cli/README.md) to validate a build, preview it, publish from your own repository, or inspect a configured Livefire installation.

## Choose your room type

| Room type | Who decides truth? | Best for | Cost |
| :--- | :--- | :--- | :--- |
| **Relay** (`relay`) | **Players** (server enforces quotas & ownership) | Casual games, lobbies, presence, turn-based state | Nearly free |
| **Physics** (`physics`) | **Embedded server** with a physics backend | Competitive action and movement | Moderate CPU |
| **Custom** (`RoomAuthority`) | **Your Dart code** | Custom game rules, custom binary codecs | Depends on sim |

Livefire Node serves relay rooms. A published game can run its physics in a [Wasm room worker](docs/worker-abi.md#realtime-room-workers). An embedded Dart server can supply a [native physics backend](packages/physics_react3d).

The Dart room engine includes **chat**, **roster**, **pings**, **lock/kick/ban moderation**, **15 s reconnect grace**, and **baseline/delta replication** out of the box.

---

## Quickstart

### Option A — Use the TypeScript SDK (hosted or self-hosted node)

```ts
import { Livefire } from 'livefire-sdk';

// 1. Backend: create a room and mint a one-time join token
const api = Livefire.admin(process.env.LIVEFIRE_API_KEY!);
const room = await api.createRoom({ template: 'relay', capacity: 16 });
const { joinToken } = await api.mintToken(room);

// 2. Client: join, chat, and subscribe to authoritative state
const game = await Livefire.join({ url: room.url, joinToken, name: 'Alice' });
game.chat.send('hello!');
game.onState((state) => render(state));
```

### Option B — Write a custom Dart `RoomAuthority`

Run the complete example in [`examples/counter`](examples/counter):

```sh
cd examples/counter && dart run
```

**1. Implement your rules (`RoomAuthority`)** — networking never imports your game types:

```dart
class CounterAuthority implements RoomAuthority {
  final counters = <String, int>{};
  @override int capacity = 8, tick = 0;
  @override double elapsed = 0;

  @override void update(double dt) { elapsed += dt; tick++; }
  @override Object? validateJoin(Map<String, dynamic> msg) => null;
  @override void addPlayer(String id, String name, Object? data) => counters[id] = 0;
  @override void removePlayer(String id) => counters.remove(id);
  @override Map<String, dynamic> welcome(String id) => {'sequence': 0};
  @override void command(String id, Map<String, dynamic> msg) {
    if (msg['type'] == 'increment') counters[id] = counters[id]! + 1;
  }
  @override Map<String, dynamic> snapshot() => {
    'type': 'snapshot', 'epoch': 0, 'tick': tick, 'time': elapsed,
    'players': {for (final e in counters.entries) e.key: {'count': e.value}},
  };
  @override void resume(String id, Object? data) {}
  @override void disconnect(String id) {}
  @override void dispose() {}
}
```

**2. Host it** — either on a WebSocket server (`RoomServer`) or in-process (`RoomHub` + `MemoryTransportPair`):

```dart
import 'package:livefire_server/livefire_server.dart';

final server = RoomServer(
  CounterAuthority(),
  protocolVersion: 1,
  simulationHz: 60,
  snapshotHz: 15,
  roomKey: 'demo-room',
);
await server.start(port: 8790);
```

**3. Connect a typed Dart client:**

```dart
import 'package:livefire/livefire.dart';

class CounterClient extends RoomClient<RoomSnapshot> {
  CounterClient(Uri uri, String name)
      : super(uri: uri, name: name, protocolVersion: 1);
  @override
  RoomSnapshot decodeSnapshot(Map<String, dynamic> data) => RoomSnapshot(data);
}

final alice = CounterClient(server.localUri, 'Alice');
await alice.connect();
alice.social.sendChat('hello');
alice.sendControl({'type': 'increment'});
await alice.close();
```

---

## Games hub

Publish a game with one SDK call and it is listed on every node that watches
the firehose — as a record in **your** repository (`sg.com.holotype.game.
catalog`), not in Livefire:

```dart
final me = await LivefireIdentity(nodeUrl: node).ensureGuest(); // no account needed
await HubPublisher().publish(
  HubCredentials(did: me.did, pdsUrl: me.pdsUrl!, accessToken: me.pdsAccessJwt!),
  GameListing(name: 'Rocket League of Zombies', tagline: 'Two-minute matches.',
              playUrl: Uri.parse('https://play.example/rocket'),
              icon: HubImage(iconPng), players: (min: 2, max: 4),
              updatedAt: DateTime.now()));
```

Tag the rooms a game opens with its catalog record (`POST /v1/rooms` with
`game: "at://…"`) and the hub shows **N playing now**; publish results in
the
cross-game `sg.com.holotype.game.activity` envelope and they join one feed.
`GET /v1/games` is the directory, `GET /v1/activity` the feed, `/hub/` the
page; `"hub": {}` in `node.json` turns it on. Spec: [docs/games_hub.md](docs/games_hub.md).

---

## Repository layout

Runnable apps live in `apps/`. Reusable Dart libraries live in `packages/`.

| Package / Directory | Role |
| :--- | :--- |
| [`packages/livefire`](packages/livefire) | **Player SDK** — core room engine (`RoomHub`, `RoomAuthority`, codecs, in-memory & BroadcastChannel transports), the resumable `RoomClient` with native & web WebSocket adapters, the `Livefire` facade (typed invites, guest identity with keystore adapters). Pure Dart, web JS + Wasm clean; desktop OAuth behind `package:livefire/atproto.dart`. |
| [`packages/livefire_hosting`](packages/livefire_hosting) | Shared Dart HTTP, database and asset-upload code for the gateway and publishing site. |
| [`packages/livefire_publishing`](packages/livefire_publishing) | **Publishing SDK** with catalog records, directory reads, release validation, uploads, and promotion on Dart VM, web JS, and web Wasm. |
| [`packages/livefire_server`](packages/livefire_server) | **Embedder SDK** — dedicated server (`RoomServer`), multi-room `RoomSupervisor`, `RoomsListener`, `/v1` HTTP API, `/panel`, `/ident`, AT Protocol provider, `RelayAuthority`, `MovementTemplateAuthority`, SQLite & Supabase stores, guest credential custody (encryption at rest + rotation), identity linking, the games hub (firehose consumer, directory index, `/hub/`). `MatchEventPublisher` behind `package:livefire_server/match_events.dart`. |
| [`apps/livefire_node`](apps/livefire_node) | **Livefire Node** with room management, identity, and WebSockets. |
| [`packages/physics_react3d`](packages/physics_react3d) | Optional native ReactPhysics3D backend for embedded Dart servers. |
| `packages/{protocol,client,server_sdk,node,atproto_identity}` | Deprecated one-line re-export shims for the packages above. |
| [`sdk/typescript`](sdk/typescript) | Dart-built npm SDK (`livefire-sdk`) with generated TypeScript declarations. |
| [`docs/`](docs) | Protocol, HTTP API, room templates, and identity specifications. |
| [`apps/site/`](apps/site) | Public game directory and documentation. |
| [`apps/publisher/`](apps/publisher) | Browser publisher served at `/publish/`. |
| [`apps/cli/`](apps/cli) | Dart CLI for publishing and installation diagnostics. |
| [`apps/game_gateway/`](apps/game_gateway) | Serves published games and connects them to hosted services. |
| [`apps/worker_runtime/`](apps/worker_runtime) | Runs uploaded Wasm workers and room simulations. |
| [`deploy/`](deploy) | PDS, reverse proxy and Coolify configuration. |

---

## Self-host Livefire

Use the [complete self-hosting example](deploy/self-host/README.md) to run the publishing page, game gateway, node, PDS, and worker runtime together.

## Running a node

### Local

```sh
cd apps/livefire_node
cp ../../deploy/node.example.json /tmp/node.json   # edit secrets
dart run bin/node.dart --config /tmp/node.json
```

### Docker Compose (with automatic HTTPS via Caddy)

```sh
DOMAIN=rooms.example.com docker compose up -d
```

`docker-compose.yml` runs the unprivileged AOT node binary behind Caddy (automatic Let's Encrypt TLS + transparent WebSocket upgrades) and serves the static docs site from the same origin. See [`deploy/Caddyfile`](deploy/Caddyfile) and [`deploy/coolify/`](deploy/coolify) for reverse-proxy routing.

> **Running behind a reverse proxy?** Set `"trustedProxies": ["172.18.0.1"]` (or your proxy IP) in `node.json` so per-IP rate limiting uses `X-Forwarded-For` instead of the proxy's address.
>
> **Enabling the games hub?** Add `"hub": {}` to `node.json` (the firehose is the `ident` block's PDS by default; `firehoseUrl` points at a relay's feed instead). `/hub/`, `/v1/games` and `/v1/activity` appear on the node's port.
>
> **Enabling `ident` (guest accounts/world)?** The node also requires `LIVEFIRE_CREDENTIALS_KEY` (32 bytes of base64, e.g. `openssl rand -base64 32`) in its environment — guest PDS passwords are stored AES-256-GCM encrypted, and the node fails closed without the credentials key (docs/identity.md → "Credential custody").

---

## Documentation

| Guide | What it covers |
| :--- | :--- |
| [Glossary](apps/site/src/content/docs/docs/glossary.md) | Roles, services, publishing, and AT Protocol terminology |
| [Sample installation](apps/site/src/content/docs/docs/sample-installation.md) | Hosted room workers, game API keys, and local walkthroughs |
| [Wire protocol](docs/protocol.md) | Handshake, fixed-step ticks, baseline/delta replication, social frames, close codes |
| [Control-plane HTTP API](docs/control_plane_api.md) | `/v1/rooms` lifecycle, API key scoping, one-time join tokens, error format |
| [Room templates](docs/room_templates.md) | `relay` and `physics` JSON schemas, quotas, input protocol, snapshots |
| [Identity](docs/identity.md) | Guest tokens, AT Protocol OAuth sign-in, DID-bound bans/profiles, guest identity ladder, credential custody, Bluesky↔guest linking |
| [Games hub](docs/games_hub.md) | The catalog record in the developer's repo, the firehose index, `/v1/games`, `/v1/activity`, `/hub/`, "playing now", `HubPublisher` |

---

## Developing & testing

```sh
(cd packages/livefire && dart analyze && dart test)
(cd packages/livefire_server && dart analyze && dart test)
(cd apps/livefire_node && dart analyze && dart test)
(cd sdk/typescript && dart pub get && npm run build && npm test)
(cd packages/livefire && dart compile js tool/web_compile_smoke.dart -o /tmp/livefire.js)
(cd packages/livefire && dart compile wasm tool/web_compile_smoke.dart -o /tmp/livefire.wasm)
(cd packages/livefire_publishing && dart compile js tool/compile_smoke.dart -o /tmp/livefire-hub.js && dart compile wasm tool/compile_smoke.dart -o /tmp/livefire-hub.wasm)
node tool/check-hub.cjs   # the games hub gauntlet (local rig: node.json with ident + hub, apps/publisher built and served)
dart tool/check_dependencies.dart
```
