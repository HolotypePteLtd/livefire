# Hosting Livefire Wasm workers

The Worker Runtime executes Wasm modules from uploaded game releases. Build the Dockerfile in this directory, give the container a persistent volume mounted at `/data` writable by UID 10001, and serve its port 8080 behind HTTPS. Use a container memory limit of 512 MiB and a CPU limit appropriate to the machine. Each Gunicorn process handles one execution at a time. Wasmtime caps guest fuel, memory, table size and imports. The process timeout also covers compilation and outbound calls.

The [Livefire Server Admin](../site/src/content/docs/docs/glossary.md#people-and-permissions) sets the following configuration on the Worker Runtime.

| Setting | Value |
| --- | --- |
| `WORKER_EXECUTOR_TOKEN` | Random gateway-to-executor secret of at least 32 characters |
| `WORKER_OPERATOR_TOKEN` | Optional, distinct secret of at least 32 characters for the private read-only CLI diagnostics |
| `WORKER_ENCRYPTION_KEY` | A Fernet key, generated once with `Fernet.generate_key()`. Back it up separately from the volume. |
| `WORKER_PROFILES` | Path to a mounted JSON file listing the HTTPS provider operations approved by the Livefire Server Admin. Use an empty JSON object for compute-only workers. |
| `WORKER_GAME_HOURLY`, `WORKER_ACTOR_HOURLY` | Optional maximum new invocations per game scope and per actor per hour. Defaults are 600 and 100. Anonymous calls share a budget. |

Each provider profile names a fixed HTTPS POST endpoint and the JSON field returned to the worker. For example, `{"images":{"url":"https://provider.example/render","resultField":"assetId"}}`. Approve endpoints whose selected field is safe to expose to a game. The host adds a bearer credential and an idempotency key. It rejects redirects and error bodies. Each execution step can issue one host call.

On the **game gateway**, set `WORKER_EXECUTOR_URL`, the matching `WORKER_EXECUTOR_TOKEN`, `WORKER_IDENTITY_ORIGIN` (the trusted Livefire node with the player OAuth routes), and an independent random `WORKER_SESSION_KEY` of at least 32 characters. Set secrets using the hosting platform's secret controls. Serve both origins over HTTPS. The gateway advertises worker support only when configured. The public publisher checks that advertisement before upload.

To run the integration check, install the pinned Python requirements, install Chrome and run `npm ci --prefix tool/integration` from the repository root. Run `dart tool/integration/run.dart worker-player` from the root. Set `RUNTIME_PYTHON` to the virtual environment's Python. The test starts its own loopback executor and HTTPS provider, uses fixture identities, and closes them after the browser test. Unit checks run with `python -m unittest -v`.

The publisher signs into the trusted **Player account** panel on their game's preview or stable play link. **Worker credentials** binds a name to a provider profile and encrypts the supplied API key for this exact game, release and environment. Save an empty key to revoke the binding. Reapprove bindings when publishing a new build and when moving from preview to production. Private API keys belong only in this panel. Uploaded files and manifests are public.

The container starts the private HTTP executor and a supervised queue consumer. Each step uses fresh Wasm memory. SQLite stores accepted jobs, encrypted inputs, private state, effect receipts and pinned modules. A checkpoint returns the instance to the host while the next step remains eligible for delivery. The browser and host interfaces are documented in the [worker guide](../../docs/worker-abi.md).

Provider profiles can set `units` to an integer charge reservation and `idempotent` to true only for endpoints that actually honor stable idempotency keys across retries. The Livefire Server Admin sets `WORKER_PROVIDER_UNITS_HOURLY` and defines the units. The default is 600 per game scope. An unconfirmed dispatch retains the reservation. After verifying a provider result, the Livefire Server Admin can use `python tool.py confirm-effect JOB_ID response.json` to journal it and resume without another charge. `python tool.py metrics` reports job states and charged units.

For public matches, configure `WORKER_AUTHORITY_NODE` and `WORKER_AUTHORITY_PDS` as the trusted HTTPS origins of your node and hosted PDS. Enabling a referee persists an encrypted P-256 recovery key before requesting its DID. Keep this key material and PDS backups. The shared executor accepts only the two referee collections and pins the rules to each match. The integer-profile validator ships in the image. For local testing, build `rules-profile` with Cargo and set `WORKER_RULES_VALIDATOR` to the resulting executable.

Use `python tool.py backup /data/workers.sqlite3 /backup/workers.sqlite3` for a consistent online SQLite snapshot. Store the encryption key separately. To restore, stop the service and use `python tool.py restore /backup/workers.sqlite3 /new-volume/workers.sqlite3` with a fresh destination. Restore the matching key and provider profiles. The same SQLite tool backs up the gateway database. The hosted PDS requires an independent repository, blob and signing-key backup.


## Host realtime room workers

The Worker Runtime serves the realtime executor on port 8081. The Livefire
Server Admin sets `WORKER_ROOM_URL` on the Game Gateway to the HTTPS address
that routes to that port. Use one room executor replica
per gateway and the same executor token as port 8080. The 8081 process owns
live Wasm state and streams snapshots to the gateway without buffering.
Pass the streaming responses through the reverse proxy. The [sample installation](../site/src/content/docs/docs/sample-installation.md#publish-a-game-that-has-a-room-worker) shows the routes and settings together. The hosted publishing
check compiles the verified room module on this executor.

The initial limits are eight live or recently idle rooms per executor, three
rooms per publisher and 24 concurrent player tickets across the executor.
Tickets belong to an authorized join and expire with its player session.
Active simulation state stays in memory and is released 15 seconds after
the room empties. [Developer ABI](../../docs/worker-abi.md#realtime-room-workers)

### Verify ReactPhysics3D in a published room

The isolated fixture in `tests/physics_room.cpp` uses ReactPhysics3D to
simulate a box falling onto a floor. Build it with Emscripten and a compatible
WebAssembly archive of ReactPhysics3D. Use a size-optimized build so the
module fits the 512 KiB limit.

```sh
em++ -Oz -DNDEBUG -fno-exceptions -fno-rtti \
  -I"$RP3D_SOURCE/include" tests/physics_room.cpp "$RP3D_WASM_ARCHIVE" \
  --no-entry -sSTANDALONE_WASM -sFILESYSTEM=0 -sINITIAL_MEMORY=8388608 \
  -sSTACK_SIZE=131072 -sEXPORTED_FUNCTIONS=_alloc,_invoke \
  -Wl,--strip-all,--wrap=__wasi_fd_close,--wrap=__wasi_environ_sizes_get,--wrap=__wasi_environ_get \
  -o /tmp/livefire-physics-room.wasm
cd ../..
dart apps/game_gateway/tool/build.dart
dart tool/integration/run.dart room-player /tmp/livefire-physics-room.wasm
```

The integration test uses Chrome, Playwright, the pinned runtime
requirements, and a local HTTPS gateway. Two fixture players join the same
room, send input, and compare snapshots. Run it without a Wasm path to
exercise the same flow with a small Wasm counter.
