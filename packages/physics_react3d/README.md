# ReactPhysics3D adapter

Use this package when an embedded Dart server needs native physics rooms.
It implements `PhysicsBackend` from `livefire_server` using ReactPhysics3D.
Add `physics_react3d` to the embedder's dependencies and supply the factory
when starting the embedded node.

```dart
import 'package:livefire_node/livefire_node.dart';
import 'package:physics_react3d/physics_react3d.dart';

Future<NodeProcess> startPhysicsNode(NodeConfig config) =>
    startNode(config, physicsBackendFactory: React3dPhysicsBackend.new);
```

Set `physics` to `false` in that node's configuration to disable the template.
The adapter uses the native library build hook in `reactphysics3d_dart`.

For a game published to Livefire, compile the engine into the game's Wasm
room worker and publish it with the browser build.
[ReactPhysics3D Wasm example](../../apps/worker_runtime/README.md#verify-reactphysics3d-in-a-published-room)
