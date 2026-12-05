/// The Livefire embedder SDK: native authoritative room hosting and
/// everything a dedicated server needs, independent of any game
/// simulation. Re-exports the livefire engine, and adds the dedicated
/// room server + its server-socket connection adapter, the multi-room
/// listener with its admission gates, the supervisor, relay and
/// movement (physics) template authorities, the control-plane API and
/// its Dart client, SQLite/Postgres platform persistence, guest
/// identity and credential custody, PDS repo I/O, the shared-world
/// demo backend and the developer panel.
///
/// `MatchEventPublisher` lives behind its own entry point,
/// `package:livefire_server/match_events.dart` (repo-write publishing
/// is an embedder decision, review §2).
library;

export 'package:livefire/engine.dart';

export 'src/atproto/atproto_provider.dart';
export 'src/atproto/atproto_resolver.dart';
export 'src/atproto/client_keys.dart';
export 'src/atproto/confidential_client.dart';
export 'src/atproto/discovery_client.dart';
export 'src/atproto/profiles.dart';
export 'src/authority_factory.dart';
export 'src/control_plane_api.dart';
export 'src/control_plane_client.dart';
export 'src/ident/credential_cipher.dart';
export 'src/ident/credential_rotation.dart';
export 'src/ident/guest_identity.dart';
export 'src/ident/guest_repo.dart';
export 'src/ident/guest_tokens.dart';
export 'src/hub/dag_cbor.dart';
export 'src/hub/firehose.dart';
export 'src/hub/hub_api.dart';
export 'src/join_tokens.dart';
export 'src/listener_gates.dart';
export 'src/node_store.dart';
export 'src/panel/panel_api.dart';
export 'src/platform_store.dart';
export 'src/rooms_listener.dart';
export 'src/supabase_store.dart';
export 'src/world/world_api.dart';
export 'src/movement_authority.dart';
export 'src/movement_config.dart';
export 'src/physics_backend.dart';
export 'src/relay_authority.dart';
export 'src/relay_config.dart';
export 'src/room_server.dart';
export 'src/room_supervisor.dart';
export 'src/server_socket_connection.dart';
