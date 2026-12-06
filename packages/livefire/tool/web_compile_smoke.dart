import 'dart:async';

import 'package:livefire/livefire.dart';

/// Web compile smoke for the whole player barrel: the engine (hub,
/// authority, transports, codecs) AND the room client with its
/// conditional WebSocket adapters, reached through one import. The
/// browser graph must contain no `dart:io`, server, physics or Flutter
/// dependency, and must compile for web JS **and** Wasm:
///
/// ```sh
/// dart compile js  tool/web_compile_smoke.dart -o /tmp/livefire.js
/// dart compile wasm tool/web_compile_smoke.dart -o /tmp/livefire.wasm
/// ```
class _SmokeAuthority implements RoomAuthority {
  @override
  int capacity = 2, tick = 0;
  @override
  double elapsed = 0;
  @override
  void update(double seconds) {
    elapsed += seconds;
    tick++;
  }

  @override
  Object? validateJoin(Map<String, dynamic> message) => null;
  @override
  void addPlayer(String id, String name, Object? data) {}
  @override
  void resume(String id, Object? data) {}
  @override
  void disconnect(String id) {}
  @override
  void removePlayer(String id) {}
  @override
  Map<String, dynamic> welcome(String id) => {'sequence': 0};
  @override
  void command(String id, Map<String, dynamic> message) {}
  @override
  Map<String, dynamic> snapshot() => {
    'type': 'snapshot',
    'epoch': 0,
    'tick': tick,
    'time': elapsed,
    'players': const {},
  };
  @override
  void dispose() {}
}

/// The concrete JSON room client shape a game uses (decodes snapshots
/// as raw maps); its conditional WebSocket import is what this smoke
/// keeps honest for the browser build.
class _SmokeClient extends RoomClient<RoomSnapshot> {
  _SmokeClient()
    : super(
        uri: Uri.parse('wss://example.invalid'),
        name: 'Browser',
        protocolVersion: 71,
      );
  @override
  RoomSnapshot decodeSnapshot(Map<String, dynamic> data) => RoomSnapshot(data);
}

void main() {
  // 1. The engine end to end over the in-memory transport.
  final hub = RoomHub(_SmokeAuthority(), protocolVersion: 71);
  final pair = MemoryTransportPair();
  unawaited(
    hub.runTransport(pair.b).then((_) => pair.a.close()).catchError((_) {}),
  );
  pair.a.send(
    '{"type":"join","protocol":71,"name":"Smoke"}',
  );

  // 2. The player barrel: client + playback clock + WebSocket pair.
  final client = _SmokeClient();
  final clock = PlaybackClock()..observe(time: 0, receivedAt: 0);
  final played = clock.sample(1);

  // 3. The facade itself (guest identity client + http + conditional
  //    web account store all reach the web graph here).
  final livefire = Livefire('http://127.0.0.1:1');
  Future<void>.delayed(const Duration(milliseconds: 50)).then((_) {
    print('${hub.roomKey} ${client.protocolVersion} $played '
        '${livefire.identity.nodeUrl}');
    return hub.close();
  });
}
