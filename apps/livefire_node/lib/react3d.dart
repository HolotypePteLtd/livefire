/// reactphysics3d_dart binding for physics room templates.
///
/// Exports [React3dPhysicsBackend], the reference [PhysicsBackend] for
/// livefire_server's `MovementTemplateAuthority`, re-exported from the
/// node package where the adapter now lives (review §3). Engine code
/// only — config parsing, validation and movement game logic all live
/// in livefire_server, which stays engine-free.
library;

export 'package:livefire_server/livefire_server.dart'
    show MovementRoomConfig, PhysicsBackend, BackendPose, BackendSpawn, MovementIntent;

export 'src/react3d_backend.dart';
