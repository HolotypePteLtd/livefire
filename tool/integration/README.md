# Livefire integration checks

The Dart checks load the compiled site and gateway modules. The browser checks
use Playwright and local fixtures for providers and PDS accounts.

From the repository root, build the modules and run the server suite with Dart
3.12 and Node.js 24 or newer.

```sh
dart apps/game_gateway/tool/build.dart
dart apps/site/tool/build.dart
dart tool/integration/run.dart server
```

Install Chrome and the Playwright dependency for the browser checks. Build the
publisher and serve `apps/publisher/build/web` at `http://127.0.0.1:8899`.

```sh
npm ci --prefix tool/integration
dart apps/publisher/tool/build.dart
dart tool/integration/run.dart publisher-ui http://127.0.0.1:8899
dart tool/integration/run.dart publisher-oauth http://127.0.0.1:8899
```

The OAuth check can also exercise the self-hosted gateway with
`LIVEFIRE_TEST_OPERATOR=1`. Set `LIVEFIRE_TEST_SITE_DIST` to the corresponding
site build to exercise the self-hosted directory in the same check.

To exercise the production Wasmtime worker and the realtime room transport, build the native host. The room check also accepts the absolute path to a compiled physics room module.

```sh
cargo build --locked --manifest-path apps/worker_runtime/wasm_host/Cargo.toml
dart tool/integration/run.dart worker-player
dart tool/integration/run.dart room-player
```

Set `WORKER_WASM_HOST` to the executable if Cargo wrote it to a different target directory.
