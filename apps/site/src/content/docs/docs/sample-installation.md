---
title: A sample self-hosted installation
description: A worked example for Livefire Server Admins wiring up game hosting and the Room API.
---

This example is for people running their own Livefire installation. It shows how a Livefire Server Admin configures game hosting and how a game backend calls the Room API.

If you're publishing to Livefire's hosted service, start with the [publishing guide](/docs/games-hub/). Livefire manages the hosting services described here.

## One installation, two ways to use it

Imagine a studio runs Livefire at these example addresses. Substitute domains you control when deploying the services.

| Address | What it serves |
| --- | --- |
| `https://publish.example.com/publish/` | The publishing page where developers upload and release builds under their AT Protocol accounts. |
| `https://games.example.com` | The Game Gateway. Players open play links here. |
| `https://node.example.com` | The Livefire Node. It provides player sign-in, the room API at `/v1/rooms`, and the Developer Panel at `/panel`. |
| `https://runtime.example.com` | The Worker Runtime's request and job endpoint. The HTTPS proxy routes it to port 8080 in the Worker Runtime container. |
| `https://rooms-runtime.example.com` | The Worker Runtime's realtime executor. The HTTPS proxy routes it to port 8081 in the same container. |

### Publish a game that has a room worker

The **Livefire Server Admin** sets these addresses on the **Game Gateway**.

```dotenv
WORKER_IDENTITY_ORIGIN=https://node.example.com
WORKER_EXECUTOR_URL=https://runtime.example.com
WORKER_ROOM_URL=https://rooms-runtime.example.com
```

`WORKER_ROOM_URL` is the address the Game Gateway calls to start or join a room, relay player inputs, and stream snapshots back. The same setting serves every game on this installation that uses room workers. It is an HTTPS origin, so the gateway adds paths such as `/join` and `/stream` itself. The proxy passes snapshot responses through as a stream.

The gateway and Worker Runtime share a secret named `WORKER_EXECUTOR_TOKEN`. The gateway also gets its own `WORKER_SESSION_KEY` for signing player sessions. The deployment guides cover TLS, storage, and the remaining service settings. [Worker Runtime setup](https://github.com/HolotypePteLtd/livefire/tree/master/apps/worker_runtime#host-realtime-room-workers) · [Game Gateway setup](https://github.com/HolotypePteLtd/livefire/tree/master/apps/game_gateway)

The game developer includes the room worker's Wasm and `livefire.json` in the browser build. The game publisher uploads and previews it through the publishing page. The publishing page writes the release under that account's DID. The Game Gateway verifies and serves the release. An authorized player opens the play link, signs in, and joins an invitation through the game. The Game Gateway asks the realtime executor to run that room. The publisher needs their AT Protocol account, and the player needs an identity allowed by the room policy. [Declare hosted services](/docs/detailed-guide/#declare-hosted-services)

### Connect a game that already has its own backend

A **Panel Admin** signs in at `https://node.example.com/panel` and creates an API key for the game's backend. The backend stores it as a secret and sends it as `Authorization: Bearer …` when calling the node. The key authorizes requests to the Room API. It lives in the backend's environment, outside browser code and release files. [Developer Panel](/docs/panel/)

The game API key lets the backend create a room and issue short-lived, single-use **join tokens**. The backend sends each player the room's WebSocket address and their join token. A join token grants entry to that one room. [Rooms API](/docs/api/)

| Value | Who uses it | What it does |
| --- | --- | --- |
| `WORKER_ROOM_URL` | Game Gateway | Finds the realtime executor that runs uploaded room workers. |
| `WORKER_EXECUTOR_TOKEN` | Game Gateway and Worker Runtime | Authenticates the gateway to the Worker Runtime. |
| Game API key | The game's own backend | Authenticates requests to the Livefire Node's Room API. |
| Join token | One player in an SDK room | Lets the player's client connect to that room once. |

## Try both paths locally

### Make a Room API request with a game API key

From the Livefire SDK checkout, start a test node on loopback port 8787. This example generates a temporary bootstrap key in `node.json` so you can try the API with no Panel sign-in. For a deployed game backend, get its key from a Panel Admin.

```sh
sample_dir="$(mktemp -d)"
export LIVEFIRE_NODE=http://127.0.0.1:8787
export GAME_API_KEY="sk_$(openssl rand -hex 24)"

cat >"$sample_dir/node.json" <<EOF
{
  "publicBaseUrl": "$LIVEFIRE_NODE",
  "nodeSecret": "$(openssl rand -hex 32)",
  "apiKeys": {"local-sample": "$GAME_API_KEY"},
  "dataDir": "$sample_dir/data",
  "listen": {"address": "127.0.0.1", "port": 8787},
  "physics": false
}
EOF

(
  cd apps/livefire_node &&
  dart pub get &&
  exec dart run bin/node.dart --config "$sample_dir/node.json"
) &
sample_node_pid=$!
```

After the node prints that it is listening, act as the game backend and create a room.

```sh
curl --fail-with-body -sS "$LIVEFIRE_NODE/v1/rooms" \
  -H "Authorization: Bearer $GAME_API_KEY" \
  -H 'Content-Type: application/json' \
  -d '{
    "template": "relay",
    "config": {
      "version": 1,
      "template": "relay",
      "capacity": 2,
      "maxRows": 8,
      "totalBytes": 4096,
      "playerKeys": {"ready": {"maxBytes": 16, "publishesPerSecond": 2}},
      "roomKeys": {}
    }
  }'
```

A successful request returns HTTP `201` with a `roomId`, a WebSocket `url`, and the first `joinToken`. Try the request with an invalid bearer key to see the node return `401`. When finished, stop the node with `kill "$sample_node_pid"`. These commands use `GAME_API_KEY` as the example backend's variable name.

### Watch a published room worker run

The SDK has a local integration fixture for the hosted path. It starts a loopback HTTPS Game Gateway, a realtime executor, and two headless Chrome sessions. The fixture supplies an in-memory published release and test identities. Both players join the same room and see matching Wasm snapshots. It uses the same gateway-to-executor calls as a deployed installation.

With Chrome, Node.js, Playwright, and the runtime's pinned Python requirements available, run this from the SDK checkout.

```sh
npm ci --prefix tool/integration
dart apps/game_gateway/tool/build.dart
dart tool/integration/run.dart room-player
```

Set `RUNTIME_PYTHON` to your virtual environment's Python if you installed the runtime requirements there. The fixture uses a small Wasm counter by default. [Fixture and ReactPhysics3D example](https://github.com/HolotypePteLtd/livefire/tree/master/apps/worker_runtime#verify-reactphysics3d-in-a-published-room)
