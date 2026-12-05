/// The Livefire player SDK — one import for a game client.
///
/// Re-exports the full engine barrel ([Engine]'s authority, hub,
/// transports and codecs, for player-hosted and worker authorities)
/// plus the resumable [RoomClient], the playback clock, the
/// conditional WebSocket adapters, and the player facade: the
/// [Livefire] entry object, typed [RoomInvite]s, the concrete JSON
/// room client and the guest identity ladder ([LivefireIdentity] with
/// platform keystore adapters). A universal (native + web) dependency
/// graph with no `dart:io` in the browser/Wasm build.
library;

export 'engine.dart';

export 'src/playback_clock.dart';
export 'src/room_client.dart';
export 'src/websocket.dart';

export 'src/facade/livefire_facade.dart';
export 'src/identity/es256.dart' show Es256KeyPair;
