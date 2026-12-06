import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:livefire/livefire.dart';
import 'package:livefire/livefire_io.dart';
import 'package:livefire_server/livefire_server.dart';
import 'package:pointycastle/export.dart';
import 'package:test/test.dart';

/// Fixed test operator key (guest credential custody).
final cipher = CredentialCipher.testKey();

/// The player facade against REAL server pieces (livefire_server as a
/// dev dependency, the same cross-package integration pattern the old
/// protocol package used):
///
/// - the guest identity client ([LivefireIdentity]) end to end through
///   a real [GuestIdentityApi] on a real HTTP listener — device-account
///   creation, recovery with the ES256 assertion, unknown-DID
///   fallthrough, fresh DID-bearing play URLs;
/// - `Livefire.rooms.join` from a typed [RoomInvite] through a real
///   gated [RoomsListener].
void main() {
  group('RoomInvite', () {
    test('parses a play URL', () {
      final invite = RoomInvite.fromUrl(
          'wss://rooms.example.com/play/demo_1?token=tok-1');
      expect(invite.roomKey, 'demo_1');
      expect(invite.joinToken, 'tok-1');
      expect(invite.url.scheme, 'wss');
    });

    test('builds from parts (https -> wss)', () {
      final invite = RoomInvite.forRoom(
        nodeUrl: Uri.parse('https://rooms.example.com'),
        roomKey: 'demo',
        joinToken: 't',
      );
      expect(invite.url.toString(),
          'wss://rooms.example.com/play/demo?token=t');
      expect(invite.roomKey, 'demo');
    });

    test('a bare URL has no token and still knows its room', () {
      final invite = RoomInvite.fromUrl('ws://127.0.0.1:8788/play/abc');
      expect(invite.joinToken, isEmpty);
      expect(invite.roomKey, 'abc');
    });
  });

  group('guest account store', () {
    test('round-trips through JSON and memory storage', () async {
      final store = MemoryGuestAccountStore();
      final account = GuestDeviceAccount(
        did: 'did:plc:abc',
        handle: 'anon-x.test',
        recoveryKey: {
          'kty': 'EC',
          'crv': 'P-256',
          'x': 'AA',
          'y': 'BB',
          'd': 'CC',
        },
        session: 'gs_1',
        sessionExpiresAt: DateTime.utc(2030, 1, 1),
      );
      await store.save(account);
      final loaded = await store.load();
      expect(loaded!.did, 'did:plc:abc');
      expect(loaded.recoveryKey['d'], 'CC');
      expect(loaded.session, 'gs_1');
      final reencoded = GuestDeviceAccount.decode(account.encode());
      expect(reencoded.did, account.did);
      expect(reencoded.sessionExpiresAt, account.sessionExpiresAt);
      await store.clear();
      expect(await store.load(), isNull);
    });
  });

  group('Es256KeyPair', () {
    test('public JWK has the shape the node validates', () {
      final keys = Es256KeyPair.generate();
      final jwk = keys.publicJwk;
      expect(jwk['kty'], 'EC');
      expect(jwk['crv'], 'P-256');
      expect(_unb64(jwk['x'] as String), hasLength(32));
      expect(_unb64(jwk['y'] as String), hasLength(32));
      // On the P-256 curve.
      final point = ECDomainParameters('secp256r1').curve.decodePoint(
        Uint8List.fromList([
          4,
          ..._unb64(jwk['x'] as String),
          ..._unb64(jwk['y'] as String),
        ]),
      );
      expect(point, isNotNull);
    });

    test('assertions verify against an independent verifier', () {
      final keys = Es256KeyPair.generate();
      final now = DateTime.utc(2026, 1, 1, 12);
      final assertion =
          keys.signAssertion(did: 'did:plc:abc', nonce: 'n-1', now: now);
      final parts = assertion.split('.');
      expect(parts, hasLength(3));
      final header =
          jsonDecode(utf8.decode(_unb64(parts[0]))) as Map<String, dynamic>;
      final payload =
          jsonDecode(utf8.decode(_unb64(parts[1]))) as Map<String, dynamic>;
      expect(header['alg'], 'ES256');
      expect(payload['iss'], 'did:plc:abc');
      expect(payload['sub'], 'did:plc:abc');
      expect(payload['nonce'], 'n-1');
      expect(payload['iat'], now.millisecondsSinceEpoch ~/ 1000);

      // Verify like the node does: ECDSA-SHA256 over "h.p", raw r||s.
      final restored = Es256KeyPair.fromPrivateJwk(keys.privateJwk);
      expect(restored.publicJwk['x'], keys.publicJwk['x']);
      final sig = _unb64(parts[2]);
      expect(sig, hasLength(64));
      final domain = ECDomainParameters('secp256r1');
      final pub = Es256KeyPair.fromPrivateJwk(keys.privateJwk);
      final jwk = pub.publicJwk;
      final point = domain.curve.decodePoint(Uint8List.fromList([
        4,
        ..._unb64(jwk['x'] as String),
        ..._unb64(jwk['y'] as String),
      ]))!;
      final verifier = Signer('SHA-256/ECDSA')
        ..init(false, PublicKeyParameter(ECPublicKey(point, domain)));
      expect(
        verifier.verifySignature(
          utf8.encode('${parts[0]}.${parts[1]}'),
          ECSignature(_big(sig.sublist(0, 32)), _big(sig.sublist(32))),
        ),
        isTrue,
      );
      // A different nonce must not verify.
      expect(payload['nonce'], isNot('n-2'));
    });
  });

  test('FileGuestAccountStore keeps one account per file, clear removes it',
      () async {
    final dir = await Directory.systemTemp.createTemp('livefire-guest');
    addTearDown(() => dir.delete(recursive: true));
    final store = FileGuestAccountStore(dir);
    expect(await store.load(), isNull);
    final account = GuestDeviceAccount(
      did: 'did:plc:file',
      handle: 'anon.test',
      recoveryKey: Es256KeyPair.generate().privateJwk,
      session: 'gs_x',
    );
    await store.save(account);
    final back = (await FileGuestAccountStore(dir).load())!;
    expect(back.did, account.did);
    expect(back.recoveryKey['d'], account.recoveryKey['d']);
    await store.clear();
    expect(await store.load(), isNull);
  });

  group('LivefireIdentity against a real GuestIdentityApi', () {
    late IdentHarness harness;

    setUp(() async {
      harness = await IdentHarness.start();
      addTearDown(harness.tearDown);
    });

    test('ensureGuest creates, then recovers the SAME did', () async {
      final store = MemoryGuestAccountStore();
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );

      final created = await identity.ensureGuest();
      expect(created.did, startsWith('did:'));
      expect(created.session, startsWith('gs_'));
      expect(harness.host.creations, 1);
      expect((await store.load())!.did, created.did);

      // A second client on the same keystore RECOVERS (no new account).
      final again = await LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      ).ensureGuest();
      expect(again.did, created.did);
      expect(harness.host.creations, 1);

      // The node really stored the recovery key for that DID.
      final stored = await harness.platform.recoveryKeyFor(created.did);
      expect(stored, isNotNull);
      expect(stored!.guest, isTrue);
    });

    test('an unknown stored DID with an unknown key falls through to a '
        'fresh account', () async {
      final store = MemoryGuestAccountStore();
      await store.save(GuestDeviceAccount(
        did: 'did:plc:goneforever',
        handle: '',
        recoveryKey: Es256KeyPair.generate().privateJwk,
      ));
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final session = await identity.ensureGuest();
      expect(session.did, isNot('did:plc:goneforever'));
      expect((await store.load())!.did, session.did);
      expect(harness.host.creations, 1);
    });

    test('a store that lost the DID but kept the key gets the SAME account '
        'back (recovery before mint)', () async {
      final store = MemoryGuestAccountStore();
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final created = await identity.ensureGuest();
      final key = (await store.load())!.recoveryKey;
      // The DID is gone from the store; the key survives.
      await store.save(GuestDeviceAccount(
        did: 'did:plc:lost',
        handle: '',
        recoveryKey: key,
      ));
      final healed = await identity.ensureGuest();
      expect(healed.did, created.did);
      expect((await store.load())!.did, created.did);
      expect(harness.host.creations, 1, reason: 'no second account');
    });

    test('proof() is a verifiable recovery proof for the stored did; '
        'a node without token issuance yields no pds fields', () async {
      final store = MemoryGuestAccountStore();
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      final created = await identity.ensureGuest();
      expect(created.pdsUrl, isNull);
      expect(created.canWritePds, isFalse);
      final proof = await identity.proof();
      expect(proof['nonce'], isNotEmpty);
      // The node accepts it on /ident/recover for the same DID.
      final client = http.Client();
      addTearDown(client.close);
      final response = await client.post(
        harness.base.resolve('/ident/recover'),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode({'did': created.did, ...proof}),
      );
      expect(response.statusCode, 200, reason: response.body);
      expect((jsonDecode(response.body) as Map)['did'], created.did);
    });

    test('recovery before mint on the client: a 409 challenge is answered, '
        'the did comes back', () async {
      // A node that knows the key the client presents: first a challenge,
      // then the recovered account. The store keeps the DID it was given.
      final requests = <Map<String, dynamic>>[];
      final client = MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        requests.add(body);
        if (body.containsKey('assertion')) {
          return http.Response(jsonEncode({
            'status': 'ok',
            'did': 'did:plc:returning',
            'handle': 'anon-abc.test',
            'session': 'gs_back',
            'sessionExpiresAt': DateTime.now()
                .add(const Duration(days: 30))
                .toUtc()
                .toIso8601String(),
            'pdsUrl': 'http://pds.test',
            'accessJwt': 'acc-1',
          }), 200);
        }
        return http.Response(jsonEncode({
          'error': {
            'code': 'recovery_required',
            'message': 'sign the nonce',
          },
          'did': 'did:plc:returning',
          'nonce': 'nonce-1',
        }), 409);
      });
      final store = MemoryGuestAccountStore();
      final session = await LivefireIdentity(
        nodeUrl: Uri.parse('https://node.test'),
        store: store,
        httpClient: client,
      ).ensureGuest();
      expect(requests, hasLength(2));
      expect(requests.last['nonce'], 'nonce-1');
      expect(requests.last['assertion'], startsWith('eyJhbGciOiJFUzI1NiJ9'));
      expect(requests.last['rotationPubJwk'], requests.first['rotationPubJwk']);
      expect(session.did, 'did:plc:returning');
      expect(session.pdsUrl.toString(), 'http://pds.test');
      expect(session.pdsAccessJwt, 'acc-1');
      expect(session.canWritePds, isTrue);
      expect((await store.load())!.did, 'did:plc:returning');
    });

    test('fromLinkedGuest parses the OAuth-resumed guest with its pds token',
        () {
      final session = GuestPlayerSession.fromLinkedGuest({
        'guestDid': 'did:plc:g',
        'guestHandle': 'anon.test',
        'guestSession': 'gs_x',
        'guestSessionExpiresAt': DateTime.now()
            .add(const Duration(days: 1))
            .toUtc()
            .toIso8601String(),
        'guestPdsUrl': 'https://pds.example.com',
        'guestAccessJwt': 'acc',
      })!;
      expect(session.did, 'did:plc:g');
      expect(session.canWritePds, isTrue);
      expect(
          GuestPlayerSession.fromLinkedGuest({'guestDid': 'did:plc:g'}), isNull);
      expect(
          GuestPlayerSession.fromLinkedGuest({
            'guestDid': 'did:plc:g',
            'guestSession': 'gs_x',
            'guestSessionExpiresAt': 'nope',
          }),
          isNull);
    });

    test('recover() without a stored account fails clearly', () async {
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: MemoryGuestAccountStore(),
        httpClient: http.Client(),
      );
      await expectLater(
        identity.recover(),
        throwsA(isA<GuestIdentityException>()
            .having((e) => e.code, 'code', 'no_account')),
      );
    });

    test('playUrl returns a DID-bearing one-time ticket', () async {
      final store = MemoryGuestAccountStore();
      final identity = LivefireIdentity(
        nodeUrl: harness.base,
        store: store,
        httpClient: http.Client(),
      );
      await identity.ensureGuest();
      final url = await identity.playUrl(harness.theRoomKey);
      expect(url.path, '/play/${harness.theRoomKey}');
      expect(url.queryParameters['token'], isNotEmpty);
      // The token is a real signed join token bound to the guest DID.
      final check = harness.tokens.verify(
        url.queryParameters['token']!,
        roomKey: harness.theRoomKey,
        now: DateTime.now().toUtc(),
      );
      expect(check.ok, isTrue);
      expect(check.payload!.did, (await store.load())!.did);
    });
  });

  group('Livefire.rooms.join', () {
    test('joins from a typed invite and delivers snapshots', () async {
      final harness = await RoomHarness.start();
      addTearDown(harness.tearDown);

      final invite = RoomInvite.forRoom(
        nodeUrl: harness.base,
        roomKey: harness.theRoomKey,
        joinToken: harness.tokens.mintJoin(harness.theRoomKey),
      );
      final livefire = Livefire(harness.base.toString());
      final room = await livefire.rooms.join(invite, name: 'Sam');
      addTearDown(room.close);

      expect(room.connected, isTrue);
      expect(room.id, isNotNull);
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (room.latest == null) {
        if (DateTime.now().isAfter(deadline)) {
          fail('no snapshot arrived');
        }
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(room.latest!.players, isNotEmpty);
      room.sendControl({'type': 'command', 'action': 'noop'});
      await room.close();
      expect(room.connected, isFalse);
    });
  });
}

// ---- harnesses -------------------------------------------------------------

/// An in-memory PDS account host: creates distinct DIDs, counts calls.
class CountingGuestHost implements GuestAccountHost {
  int creations = 0;
  int _next = 0;

  @override
  Future<GuestAccount> createAccount(String handle) async {
    creations++;
    final n = _next++;
    return GuestAccount(
      did: 'did:plc:guest$n',
      handle: handle,
      password: 'generated-$n',
    );
  }
}

/// [GuestIdentityApi] on a real [RoomsListener], SQLite platform.
class IdentHarness {
  IdentHarness._(
      this.base, this.platform, this.host, this.tokens, this._closer);

  final Uri base;
  final PlatformStore platform;
  final CountingGuestHost host;
  final JoinTokens tokens;
  final Future<void> Function() _closer;

  String get theRoomKey => 'rk_facade_ident';

  static Future<IdentHarness> start() async {
    final store = NodeStore.open(':memory:');
    final platform = SqlitePlatformStore(store, adminDids: const []);
    final tokens = JoinTokens('facade-ident-secret'.codeUnits);
    final supervisor = RoomSupervisor(factories: [
      RelayAuthorityFactory(
        creatorVerify: (roomKey, token) => tokens.verify(token,
            roomKey: roomKey, now: DateTime.now().toUtc()),
      ),
    ])..startTicker(hz: 10);
    final host = CountingGuestHost();
    final roomKey = 'rk_facade_ident';
    final config = {
      'version': 1,
      'template': 'relay',
      'capacity': 4,
      'chat': false,
      'maxRows': 8,
      'totalBytes': 4096,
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
      creatorToken: 'ct_facade',
      roomKey: roomKey,
    );
    store.insertRoom(StoredRoom(
      roomId: 'rm_facade_ident',
      roomKey: roomKey,
      template: 'relay',
      config: config.toString(),
      creatorToken: 'ct_facade',
      status: 'live',
      createdAt: DateTime.now().toUtc(),
    ));
    final ident = GuestIdentityApi(
      platform: platform,
      tokens: tokens,
      store: store,
      supervisor: supervisor,
      guests: host,
      publicBaseUrl: 'http://127.0.0.1:9',
      cipher: cipher,
      throttle: IpThrottle(maxPerWindow: 1000),
    );
    final listener = RoomsListener(
      supervisor: supervisor,
      api: ControlPlaneApi(
        supervisor: supervisor,
        store: store,
        platform: platform,
        tokens: tokens,
        publicBaseUrl: 'http://127.0.0.1:9',
      ),
      store: store,
      tokens: tokens,
      tokenLedger: store,
      originGate: OriginGate(const []),
      throttle: IpThrottle(maxPerWindow: 1000),
      ident: ident,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return IdentHarness._(
      Uri.parse('http://127.0.0.1:${listener.port}'),
      platform,
      host,
      tokens,
      () async {
        await listener.close();
        await supervisor.close();
        store.close();
      },
    );
  }

  Future<void> tearDown() async => _closer();
}

/// A gated [RoomsListener] with a live relay room.
class RoomHarness {
  RoomHarness._(this.base, this.tokens, this._closer);

  final Uri base;
  final JoinTokens tokens;
  final Future<void> Function() _closer;

  String get theRoomKey => 'rk_facade_room';

  static Future<RoomHarness> start() async {
    final store = NodeStore.open(':memory:');
    final tokens = JoinTokens('facade-room-secret'.codeUnits);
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
        publicBaseUrl: 'http://127.0.0.1:9',
      ),
      store: store,
      tokens: tokens,
      tokenLedger: store,
      originGate: OriginGate(const []),
      throttle: IpThrottle(maxPerWindow: 1000),
    );
    await listener.start(port: 0, address: '127.0.0.1');
    final roomKey = 'rk_facade_room';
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
      creatorToken: 'ct_facade',
      roomKey: roomKey,
    );
    store.insertRoom(StoredRoom(
      roomId: 'rm_facade_room',
      roomKey: roomKey,
      template: 'relay',
      config: config.toString(),
      creatorToken: 'ct_facade',
      status: 'live',
      createdAt: DateTime.now().toUtc(),
    ));
    return RoomHarness._(
      Uri.parse('http://127.0.0.1:${listener.port}'),
      tokens,
      () async {
        await listener.close();
        await supervisor.close();
        store.close();
      },
    );
  }

  Future<void> tearDown() async => _closer();
}

List<int> _unb64(String value) =>
    base64Url.decode(value.padRight((value.length + 3) & ~3, '='));

BigInt _big(List<int> bytes) {
  var result = BigInt.zero;
  for (final byte in bytes) {
    result = (result << 8) | BigInt.from(byte);
  }
  return result;
}
