/// The Livefire room engine: everything a custom authority, worker
/// host or power client needs — the room hub (fixed-step simulation,
/// join/resume handshake, acks, rate limits, baseline/delta snapshots),
/// the [RoomAuthority] game contract, snapshot and wire codecs,
/// connection capability interfaces, transports (the in-memory pair,
/// plus the BroadcastChannel listener/connect pair for same-origin
/// JavaScript contexts) and room social, plus the shared-world layout
/// and OFM1 mesh codec (moving to `world_core` with the world
/// extraction).
///
/// No `dart:io`, Flutter, renderer or game dependency — compiles for
/// browsers (JS and Wasm). Import `package:livefire/livefire.dart` for
/// the resumable room client and the player facade.
library;

export 'src/chat.dart';
export 'src/social_client.dart';
export 'src/social_host.dart';

export 'src/connection.dart';
export 'src/room_authority.dart';
export 'src/room_hub.dart';
export 'src/memory_transport.dart';
export 'src/broadcast_channel.dart';
export 'src/snapshot_codec.dart';
export 'src/wire_codec.dart';
export 'src/world_layout.dart';
export 'src/world_mesh.dart';
export 'src/world_atlas.dart';
