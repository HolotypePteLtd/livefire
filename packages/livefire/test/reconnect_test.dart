import 'dart:async';

import 'package:livefire/livefire.dart';
import 'package:livefire_server/livefire_server.dart';
import 'package:test/test.dart';

/// Managed-node reconnect with FRESH one-time tickets (architecture
/// review §A "Resume gap"): a node upgrade consumes the `?token=`, so
/// a reconnect that reopens the same URL can be refused before the hub
/// sees the resume frame. The client's [RoomClient.ticketRefresher]
/// seam mints a new ticket per attempt — here exercised end to end
/// against a real gated [RoomsListener].
class _MapClient extends RoomClient<RoomSnapshot> {
  _MapClient({required super.uri, required super.ticketRefresher})
      : super(name: 'Sam', protocolVersion: 1);

  @override
  RoomSnapshot decodeSnapshot(Map<String, dynamic> data) => RoomSnapshot(data);
}

Future<void> main() async {
  test('reconnect acquires a fresh one-time ticket (managed node)', () async {
    final store = NodeStore.open(':memory:');
    addTearDown(store.close);
    final tokens = JoinTokens('reconnect-test-secret'.codeUnits);
    final supervisor = RoomSupervisor(factories: [
      RelayAuthorityFactory(
        creatorVerify: (roomKey, token) => tokens.verify(token,
            roomKey: roomKey, now: DateTime.now().toUtc()),
      ),
    ])..startTicker(hz: 10);
    final listener = RoomsListener(
      supervisor: supervisor,
      api: ControlPlaneApi(
        supervisor: supervisor,
        store: store,
        platform: SqlitePlatformStore(store, adminDids: const []),
        tokens: tokens,
        publicBaseUrl: 'http://127.0.0.1:1',
      ),
      store: store,
      tokens: tokens,
      tokenLedger: store,
      originGate: OriginGate(const []),
      throttle: IpThrottle(maxPerWindow: 1000),
    );
    await listener.start(port: 0, address: '127.0.0.1');
    addTearDown(listener.close);
    addTearDown(supervisor.close);

    const roomKey = 'rk_reconnect';
    final config = {
      'version': 1,
      'template': 'relay',
      'capacity': 8,
      'chat': true,
      'maxRows': 16,
      'totalBytes': 8192,
      'playerKeys': {
        'pose': {'maxBytes': 256, 'publishesPerSecond': 10},
      },
      'roomKeys': {
        'phase': {'maxBytes': 64, 'publishesPerSecond': 1},
      },
    };
    supervisor.createRoom(
      template: 'relay',
      config: config,
      creatorToken: 'ct_test',
      roomKey: roomKey,
    );
    store.insertRoom(StoredRoom(
      roomId: 'rm_reconnect',
      roomKey: roomKey,
      template: 'relay',
      config: config.toString(),
      creatorToken: 'ct_test',
      status: 'live',
      createdAt: DateTime.now().toUtc(),
    ));

    // The consumed-ticket ledger is real: every token works exactly
    // once (the store-backed TokenLedger the node uses).
    var refreshes = 0;
    Uri playUri() => Uri.parse('ws://127.0.0.1:${listener.port}/play/$roomKey'
        '?token=${tokens.mintJoin(roomKey)}');
    final client = _MapClient(
      uri: playUri(),
      ticketRefresher: () async {
        refreshes++;
        return playUri(); // a FRESH one-time ticket each time
      },
    );
    addTearDown(client.close);

    await client.connect();
    expect(client.connected, isTrue);
    final playerId = client.id;
    expect(playerId, isNotNull);

    // Like wifi going away: no leave frame. The one-time ticket is
    // spent, so the reconnect MUST go through the refresher.
    client.dropConnection();

    // The reconnect restores the SAME player id (resume) — after
    // having minted a fresh ticket.
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!(client.connected &&
        client.id == playerId &&
        refreshes >= 1)) {
      if (DateTime.now().isAfter(deadline)) {
        fail('reconnect did not restore $playerId '
            '(connected=${client.connected}, id=${client.id}, '
            'refreshes=$refreshes)');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(refreshes, greaterThanOrEqualTo(1));
  });
}
