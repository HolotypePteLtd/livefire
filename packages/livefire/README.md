# livefire — the Livefire player SDK

Transport-agnostic authoritative room engine + the resumable player
client, merged (phase-2 restructure of the old `protocol` and `client`
packages) with the player facade:

- `package:livefire/engine.dart` — the room hub (fixed-step
  simulation, join/resume handshake, resume tokens and grace window,
  acks, rate limits with stall buffering, baseline/delta snapshots
  with loss recovery), the `RoomAuthority` game contract, snapshot and
  wire codecs, connection capability interfaces, the in-memory
  transport pair, the BroadcastChannel pair for same-origin JS
  contexts, and room social. No `dart:io`, Flutter, renderer, physics
  or game dependency — compiles for browsers **and Wasm**
  (`dart compile js|wasm tool/web_compile_smoke.dart`).
- `package:livefire/livefire.dart` — the player barrel: everything
  above plus `RoomClient` (typed per game), the playback clock, the
  conditional WebSocket adapters for native and web, the concrete
  `JsonRoomClient`, typed `RoomInvite`s, and the `Livefire` facade
  with `rooms.join(invite)` and `identity.ensureGuest()` (device
  accounts with client-held ES256 recovery keys, platform keystore
  adapters — `docs/identity.md`).
- `package:livefire/atproto.dart` — optional desktop OAuth/account
  APIs (`AtprotoAccountManager`, `NodeAuthClient`); the `dart:io`
  loopback server is behind a conditional import so the package stays
  web JS/Wasm clean.

No dependency on another Livefire package
(`tool/check_dependencies.dart` at the repo root enforces the
`livefire_node → livefire_server → livefire` direction and the
no-unconditional-`dart:io` rule).
