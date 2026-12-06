# Publishing a Livefire worker

A release folder contains an HTML entry point, your browser files, one compiled WebAssembly module and a `livefire.json` manifest. Upload that folder in the publisher. The Wasm and static files are public. A player can start a fresh instance of an operation permitted by its caller policy. The host keeps its credentials, private state and job queue.

## Smallest release

```json
{
  "format": 1,
  "entry": "index.html",
  "services": ["worker"],
  "worker": {
    "module": "backend/worker.wasm",
    "abi": 1,
    "operations": {
      "echo": {"callers": ["player"], "capabilities": []}
    }
  }
}
```

This complete WebAssembly text module returns the invocation envelope. Compile it to the declared path with a WAT compiler or your toolchain's core Wasm target.

```wat
(module
  (memory (export "memory") 1)
  (func (export "alloc") (param i32) (result i32) i32.const 0)
  (func (export "invoke") (param i32 i32) (result i64)
    local.get 1 i64.extend_i32_u))
```

Build the local Rust host with Cargo and run the validator and preview from the SDK checkout. Both use the same Wasmtime host as production. Pass `--rules` to validate a referee build against the integer profile.

```sh
cargo build --locked --manifest-path apps/worker_runtime/wasm_host/Cargo.toml
cd apps/worker_runtime
dart pub get
export WORKER_WASM_HOST="$PWD/wasm_host/target/debug/livefire-wasm-host"
dart run bin/worker_tool.dart validate /path/to/backend/worker.wasm
dart run bin/worker_tool.dart preview /path/to/backend/worker.wasm echo --input '{"number":7}'
```

The trusted player injects `window.livefire` into your browser game. `livefire.scope` is the game and environment identifier. `livefire.release` is the repository record CID. Store the request ID before sending an operation you may need to retry.

```js
const requestId = crypto.randomUUID();
const result = await livefire.invoke("echo", {number: 7}, {requestId});
```

## Realtime room workers

Use a room worker for a simulation that advances while players are connected.
Publish the browser build and a core Wasm module with the same `alloc` and
`invoke` exports as other workers. A room module uses zero host imports.

```json
{
  "format": 1,
  "entry": "index.html",
  "services": ["worker", "room-worker"],
  "worker": {
    "module": "physics.wasm",
    "abi": 1,
    "operations": {},
    "room": {"callers": ["player", "guest"], "tickHz": 20, "capacity": 4}
  }
}
```

A room policy accepts verified `player`, hosted `guest`, `publisher`, and
explicit DIDs. Use the trusted **Player account** panel to sign in. Share a
room invitation from `livefire.newRoom()` with the players who should join.
Both the invitation and an allowed identity are required. Room scope includes
the pinned build, so a different release or preview has its own simulation.

```js
const room = await livefire.joinWorkerRoom(invitation, {
  onSnapshot({ tick, state }) {
    render(tick, state);
  },
  onClose(error) {
    showDisconnected(error?.message);
  },
});
await room.send({ move: "right" });
room.close();
```

The runtime calls `room.join`, `room.input`, `room.leave`, and `room.tick`
on the same instance. The JSON envelope includes `operation`, verified
`actor`, host-assigned `player`, `tick`, `tickHz`, and `input`. Actor
and player are null for a tick. The game applies its rules to inputs and
returns the public JSON snapshot from a tick. Return `null` for other
events. Reuse your Wasm input buffer so it fits for the lifetime of the
room. A tick advances simulation by `1 / tickHz` seconds. The host skips
elapsed clock slots during a stall and delivers the latest snapshot to each
player. The browser exposes the player's ID as `room.player`.

Room policies support 1–30 ticks per second and 1–8 players. Players can
send up to 30 inputs per second and have one input awaiting acknowledgement.
Each input is at most 7,000 UTF-8 bytes. Each invocation has 500,000 Wasmtime
fuel. The worker and snapshot use the same 512 KiB module, 8 MiB memory,
and 64 KiB message bounds as the one-shot ABI. The runtime releases room
memory after 15 seconds without players. A host restart also releases
active simulations. The release files stay in the publisher's repository.

## Invocation and private capabilities

Export linear memory, `alloc(byteLength: i32) -> i32` and `invoke(pointer: i32, byteLength: i32) -> i64`. The host places a UTF-8 JSON envelope containing `operation`, `actor` and `input` in guest memory. Return a packed integer containing the output offset in its high 32 bits and its UTF-8 JSON byte length in its low 32 bits. Anonymous calls have a null actor. The runtime limits a module to 512 KiB, memory to 8 MiB, each step to two million fuel, and each message to 64 KiB. Catch exceptions from the browser API to display the error message and HTTP status.

A general worker may import `livefire.call(namePtr, nameLen, argPtr, argLen, outPtr, capacity) -> i32`. All six parameters are i32. Supply UTF-8 for the name and JSON for the argument. The host writes a JSON reply and returns its byte length. Each step can make one host call. Return a checkpoint to continue a multi-step job in a fresh instance.

| Capability | Host call and result |
| --- | --- |
| `provider:generator` | Call `generator` with the provider operation's JSON input. The host contacts a destination approved by the Livefire Server Admin and returns its configured result field. The publisher's credential pays for the call. |
| `repo.create:com.example.item` | Call this exact capability name with a public record whose `$type` matches the approved collection. The game account owns it. Livefire derives a stable record key from the job and step, and returns the URI and CID. Each release requires publisher approval. |
| `state.read` | Call `state.read` with `{"key":"draft"}`. Returns `{version,value}`. A missing key has version zero. |
| `state.write` | Call `state.write` with `{key,version,value}`. A successful write returns the new version. A stale version yields HTTP 409. |

State is private to the authenticated actor, game and environment. Each actor can hold 128 keys of up to 16 KiB each. Configure a preview provider key in the trusted player panel. Switch its environment selector to Production to approve that same release for the listing. The publisher checks missing bindings on promotion. An empty key revokes the binding. Explicit rotation can update previously approved bindings in the same production game.

## Durable work

```js
const {jobId} = await livefire.startJob("generate", input, {requestId});
const progress = await livefire.jobStatus(jobId);
await livefire.cancelJob(jobId);
```

A signed-in caller receives a job ID after SQLite accepts the input, permission names and exact module. Keep that ID across reloads. Each step receives `job: {step, checkpoint}` alongside its original input. Return `{"$livefire":"checkpoint","state":...}` to release the instance and enqueue the next step. Return `{"$livefire":"pause","state":...}` to wait for the owner to call `livefire.resumeJob(jobId, progress.step)`. Repeating that resume cannot advance a later pause. Any other JSON value completes the job. Checkpoints are capped at 16 KiB. Jobs have a 24-hour delivery window and up to 128 steps. Status reports completed and unconfirmed host calls. Cancellation prevents future steps. A dispatched call can still complete. An uncertain outcome requires provider reconciliation. The Livefire Server Admin backs up SQLite and the separately stored encryption key.

## Public matches

A public match has a stable referee DID. Declare a creation operation with just `match.create` and transition operations with just `match.transition`. Use player, guest, participant, publisher or explicit DID caller policies. A delivered service action requires an explicit DID grant on its operation. Enable the public referee from the trusted publisher panel. Players and services can verify its rulings in that account's repository.

A game that already uses Livefire device accounts can discover the configured node at `livefire.guestIdentityOrigin` and call `await livefire.connectGuest(session)` with its own short-lived node guest session. The gateway verifies the session with that node and returns `{did}`. The player panel reflects the connected identity. Switching away from a different signed-in account requires signing out in that panel. Keep the device key and repository access token within the identity implementation.

The action author writes one `sg.com.holotype.game.action` record using their own repository authorization. Request explicit permission for a public write. The required fields are `scope`, `release`, `kind`, `operation`, `requestId` and `payload`. Payload is a UTF-8 JSON string. Creation may include a game-defined `resource` key for an exclusive shared resource. Transitions supply the 64-character match key and the previous match record CID. Submit the strong reference returned by the PDS.

```js
const receipt = await livefire.createMatch({uri: created.uri, cid: created.cid});
const matchKey = receipt.value.match.split("/").at(-1);
const current = await livefire.readMatch(matchKey);
// After the author approves a transition targeting current.cid
const moveReceipt = await livefire.submitAction(actionRef);
```

When a game also uses private host capabilities, set `worker.rules` to a separate deterministic Wasm path. Private operations execute `worker.module`, and public rulings execute `worker.rules`.

Rules receive `input: {kind, resource, state, payload}` and the verified actor. Return `{state, events, status}` or `{reject: "reason"}`. Status is active, paused or closed. The host commits the match and receipt atomically with a repository revision check. Re-delivery of an accepted action returns the same receipt. Independent service delivery uses POST `worker/deliver` relative to the release play URL with JSON `{release,action:{uri,cid}}`.

Rule modules must use the integer-only core Wasm profile, with no host imports, floating point, ambient clock or randomness. Canonical public JSON uses Unicode scalar key ordering, UTF-8 with no ASCII escaping, compact separators, finite JS-safe integers, booleans, strings, arrays, objects and null. For example, the input object with keys `z` and `a` serializes as `{"a":0,"z":"é"}`. The SHA-256 of canonical state is in each receipt, alongside its public checkpoint and events.

On a self-hosted gateway the publisher can retain a verified production release before the first match. Its versioned play URL survives updates, unpublishing and removal of the original PDS files. A retained match uses that URL for transitions. Its public receipts are available at `replay/<matchKey>?after=<sequence>` relative to that URL, 20 at a time. Active and paused matches keep the release. Once all matches close, the release remains available for 30 days. The Livefire Server Admin can remove the hosted copy. Public records and copies held by other parties have their own lifetimes.
