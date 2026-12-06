# Livefire npm SDK

Use `livefire-sdk` in JavaScript or TypeScript to join rooms, receive
snapshots, send commands and chat, and resume a connection. The
`livefire-sdk/admin` entry point manages rooms and issues join tokens from
a trusted backend. Keep the room administration key on that backend.

The implementation uses the room, identity, snapshot, and control-plane
clients in [`packages/livefire`](../../packages/livefire). The
[Dart JavaScript bindings](lib/api.dart) expose that functionality to
JavaScript. The build compiles the bindings to ESM with `dart compile js`
and generates the TypeScript declarations from their Dart signatures.

## Build and install

From this directory, run:

```sh
dart pub get
npm run build
npm pack
```

Install the resulting `livefire-sdk-0.1.0.tgz` in your application with
`npm install /path/to/livefire-sdk-0.1.0.tgz`. The package runs in modern
browsers and Node.js 22 or newer. Application builds consume JavaScript
and the declaration files directly.

Use the [room walkthrough](../../README.md) for an example of issuing a
token on your backend and joining the room in a client.

## Verify changes

Run `npm run typecheck` and `npm test` after building. The test suite
connects to local Dart room servers and a local PDS fixture. Run
`npm run test:browser` with Chrome installed and dependencies installed
in [`tool/integration`](../../tool/integration). Type checking uses the
compiler installed by `npm ci` in [`apps/site`](../../apps/site).
