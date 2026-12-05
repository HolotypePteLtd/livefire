import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:livefire/livefire.dart' show Es256KeyPair;
import 'package:livefire_server/livefire_server.dart';
import 'package:test/test.dart';

import 'atproto_world.dart';
import 'ident_test.dart' show FakePds;

/// Credential custody (docs/identity.md → "Credential custody"):
/// - the cipher itself (format, AAD binding, tampering, key handling,
///   fail-closed environment reads),
/// - the identity ladder storing ONLY encrypted passwords,
/// - the rotation operation end to end against a fake PDS (old
///   password dies, stored row re-encrypts), including the concurrent
///   same-DID race,
/// - the internal admin panel route.
Future<void> main() async {
  group('CredentialCipher', () {
    test('round-trips; ciphertext is versioned and randomized', () {
      final cipher = CredentialCipher.testKey();
      final a = cipher.encrypt('did:plc:a', 'hunter2-long-password');
      final b = cipher.encrypt('did:plc:a', 'hunter2-long-password');
      expect(a, startsWith('v1.'));
      expect(a, isNot(equals('hunter2-long-password')));
      expect(a, isNot(equals(b))); // fresh nonce per record
      expect(cipher.decrypt('did:plc:a', a), 'hunter2-long-password');
      expect(CredentialCipher.isEncrypted(a), isTrue);
      expect(CredentialCipher.isEncrypted('plaintext-row'), isFalse);
    });

    test('binds the ciphertext to the DID (AAD)', () {
      final cipher = CredentialCipher.testKey();
      final stored = cipher.encrypt('did:plc:a', 'pw');
      expect(() => cipher.decrypt('did:plc:b', stored),
          throwsA(isA<CredentialCipherException>()));
    });

    test('rejects tampering and wrong keys with clear errors', () {
      final cipher = CredentialCipher.testKey();
      final stored = cipher.encrypt('did:plc:a', 'pw');
      final parts = stored.split('.');
      final flipped = (int.parse(parts[2][0], radix: 36) + 1) % 36;
      final tampered =
          '$flipped${parts[2].substring(1)}'.padRight(parts[2].length, '=');
      expect(() => cipher.decrypt('did:plc:a', '$v${parts[1]}.$tampered'),
          throwsA(isA<CredentialCipherException>()));
      final other = CredentialCipher(Uint8List.fromList(
          List.generate(32, (i) => 255 - i)));
      expect(() => other.decrypt('did:plc:a', stored),
          throwsA(isA<CredentialCipherException>()
              .having((e) => e.message, 'message',
                  contains('LIVEFIRE_CREDENTIALS_KEY'))));
    });

    test('a pre-encryption (plaintext) row fails closed with guidance',
        () {
      final cipher = CredentialCipher.testKey();
      expect(() => cipher.decrypt('did:plc:a', 'old-plaintext-password'),
          throwsA(isA<CredentialCipherException>()
              .having((e) => e.message, 'message',
                  contains('rotate or re-provision'))));
    });

    test('fromEnvironment: missing key fails closed naming the env var',
        () {
      expect(
          () => CredentialCipher.fromEnvironment(environment: {}),
          throwsA(isA<CredentialKeyException>()
              .having((e) => e.message, 'message',
                  allOf(contains('LIVEFIRE_CREDENTIALS_KEY'),
                      contains('fail')))));
      expect(
          () => CredentialCipher.fromEnvironment(
              environment: {'LIVEFIRE_CREDENTIALS_KEY': '  '}),
          throwsA(isA<CredentialKeyException>()));
    });

    test('fromEnvironment: rejects non-base64 and wrong lengths', () {
      expect(
          () => CredentialCipher.fromEnvironment(environment: {
                'LIVEFIRE_CREDENTIALS_KEY': '!!!not-base64!!!'
              }),
          throwsA(isA<CredentialKeyException>()));
      expect(
          () => CredentialCipher.fromEnvironment(environment: {
                'LIVEFIRE_CREDENTIALS_KEY': base64.encode(List.filled(16, 7))
              }),
          throwsA(isA<CredentialKeyException>()
              .having((e) => e.message, 'message', contains('32 bytes'))));
    });

    test('fromEnvironment: accepts base64 and base64url of 32 bytes', () {
      final raw = List.generate(32, (i) => i * 3);
      final a = CredentialCipher.fromEnvironment(environment: {
        'LIVEFIRE_CREDENTIALS_KEY': base64.encode(raw)
      });
      final b = CredentialCipher.fromEnvironment(environment: {
        'LIVEFIRE_CREDENTIALS_KEY':
            base64Url.encode(raw).replaceAll('=', '')
      });
      final stored = a.encrypt('did:plc:x', 'pw');
      expect(b.decrypt('did:plc:x', stored), 'pw');
    });
  });

  group('identity ladder stores only encrypted credentials', () {
    late CustodyNode node;

    setUp(() async {
      node = await CustodyNode.start();
      addTearDown(node.stop);
    });

    test('device-account row is v1 ciphertext that decrypts correctly',
        () async {
      final did = await node.createDeviceAccount();
      final stored = await node.platform.guestCredentialFor(did);
      expect(stored, isNotNull);
      expect(CredentialCipher.isEncrypted(stored!.password), isTrue,
          reason: 'the raw stored row must not contain the password');
      expect(stored.password, isNot(contains('generated')));
      final plain = node.cipher.decrypt(did, stored.password);
      expect(node.pds.passwordsByHandle[stored.handle], plain);
    });
  });

  group('GuestCredentialRotator', () {
    late CustodyNode node;

    setUp(() async {
      node = await CustodyNode.start();
      addTearDown(node.stop);
    });

    test('rotates: old password dies, stored row re-encrypts', () async {
      final did = await node.createDeviceAccount();
      final before = await node.platform.guestCredentialFor(did);
      final oldPlain = node.cipher.decrypt(did, before!.password);
      final handle = before.handle;

      final result = await node.rotator!.rotate(did);
      expect(result.ok, isTrue);
      expect(result.did, did);

      final after = await node.platform.guestCredentialFor(did);
      expect(after!.password, isNot(before.password));
      final newPlain = node.cipher.decrypt(did, after.password);
      expect(newPlain, isNot(oldPlain));
      // The PDS moved to the new password; the old one is dead.
      expect(node.pds.passwordsByHandle[handle], newPlain);
      final session = await node.repoWriter.createSession(
          handle: handle, password: newPlain);
      expect(session.did, did);
      expect(
        () => node.repoWriter.createSession(handle: handle, password: oldPlain),
        throwsA(isA<GuestRepoException>()),
      );
    });

    test('unknown DID answers not_found', () async {
      final result = await node.rotator!.rotate('did:plc:nobody');
      expect(result.ok, isFalse);
      expect(result.code, 'not_found');
    });

    test('a plaintext pre-encryption row answers credential_locked',
        () async {
      final did = await node.createDeviceAccount();
      node.store.upsertGuestCredential(StoredGuestCredential(
        did: did,
        handle: 'anon-old.test',
        password: 'legacy-plaintext',
        createdAt: DateTime.now().toUtc(),
      ));
      final result = await node.rotator!.rotate(did);
      expect(result.ok, isFalse);
      expect(result.code, 'credential_locked');
      expect(result.reason, contains('rotate or re-provision'));
    });

    test('a PDS outage answers pds_unavailable', () async {
      final did = await node.createDeviceAccount();
      await node.pds.stop();
      final result = await node.rotator!.rotate(did);
      expect(result.ok, isFalse);
      expect(result.code, 'pds_unavailable');
    });

    test('concurrent rotations of one DID serialize and converge',
        () async {
      final did = await node.createDeviceAccount();
      final results =
          await Future.wait([for (var i = 0; i < 8; i++) node.rotator!.rotate(did)]);
      expect(results, everyElement(
          predicate<GuestCredentialRotation>((r) => r.ok)));

      // Convergence: the finally stored password is exactly the PDS's
      // current one (no interleaved last-write corruption).
      final stored = await node.platform.guestCredentialFor(did);
      final plain = node.cipher.decrypt(did, stored!.password);
      expect(node.pds.passwordsByHandle[stored.handle], plain);
      final session = await node.repoWriter.createSession(
          handle: stored.handle, password: plain);
      expect(session.did, did);
      // And the PDS saw a strict sequence of updates (8 of them).
      final updates = node.pds.calls
          .where((c) => c.containsKey('newPassword'))
          .length;
      expect(updates, 8);
    });
  });

  group('panel route POST /panel/api/ident/rotate-credential', () {
    test('requires an admin session; rotates with one', () async {
      final node = await CustodyNode.start(withPanel: true);
      addTearDown(node.stop);

      final did = await node.createDeviceAccount();

      // No session -> 401.
      var response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': did});
      expect(response.statusCode, 401);

      // Non-admin ps_ -> 403.
      final outsider = node.tokens
          .mintPanelSession('did:plc:outsider', now: DateTime.now().toUtc());
      response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': did},
          bearer: outsider);
      expect(response.statusCode, 403);

      // Admin -> 200 + the credential actually rotated.
      final admin = node.tokens
          .mintPanelSession('did:plc:admin', now: DateTime.now().toUtc());
      final before = await node.platform.guestCredentialFor(did);
      response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': did},
          bearer: admin);
      expect(response.statusCode, 200);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['status'], 'ok');
      final after = await node.platform.guestCredentialFor(did);
      expect(after!.password, isNot(before!.password));

      // Unknown DID -> 404; bad input -> 400.
      response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': 'did:plc:zzz'},
          bearer: admin);
      expect(response.statusCode, 404);
      response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': 'not-a-did'},
          bearer: admin);
      expect(response.statusCode, 400);
    });

    test('404 when the node runs without identity', () async {
      final node = await CustodyNode.start(withPanel: true, identity: false);
      addTearDown(node.stop);
      final admin = node.tokens
          .mintPanelSession('did:plc:admin', now: DateTime.now().toUtc());
      final response = await node.post(
          '/panel/api/ident/rotate-credential', {'did': 'did:plc:x'},
          bearer: admin);
      expect(response.statusCode, 404);
    });
  });
}

const v = 'v1';

/// One node under test: a real [RoomsListener] with the identity ladder
/// (FakePds), optional panel, and a rotator wired like the stock node.
class CustodyNode {
  CustodyNode._(
    this.listener,
    this.platform,
    this.store,
    this.tokens,
    this.pds,
    this.cipher,
    this.repoWriter,
    this.rotator,
  );

  final RoomsListener listener;
  final PlatformStore platform;
  final NodeStore store;
  final JoinTokens tokens;
  final FakePds pds;
  final CredentialCipher cipher;
  final GuestRepoWriter repoWriter;
  final GuestCredentialRotator? rotator;

  Uri get base => Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<CustodyNode> start({
    bool withPanel = false,
    bool identity = true,
  }) async {
    final pds = FakePds();
    await pds.start();
    final store = NodeStore.open(':memory:');
    final platform = SqlitePlatformStore(store, adminDids: const [
      'did:plc:admin'
    ]);
    final tokens = JoinTokens('custody-test-secret'.codeUnits);
    final supervisor = RoomSupervisor(factories: const [])
      ..startTicker(hz: 10);
    final cipher = CredentialCipher.testKey();
    final repoWriter = GuestRepoWriter(pdsUrl: Uri.parse(pds.origin));
    final rotator = identity
        ? GuestCredentialRotator(
            platform: platform, repoWriter: repoWriter, cipher: cipher)
        : null;
    final ident = identity
        ? GuestIdentityApi(
            platform: platform,
            tokens: tokens,
            store: store,
            supervisor: supervisor,
            guests: HttpGuestAccountHost(
              pdsUrl: Uri.parse(pds.origin),
              serviceKey: pds.adminPassword,
            ),
            publicBaseUrl: 'http://127.0.0.1:9',
            throttle: IpThrottle(maxPerWindow: 10000),
            cipher: cipher,
          )
        : null;
    final world = identity
        ? WorldApi(
            platform: platform,
            tokens: tokens,
            store: store,
            supervisor: supervisor,
            repoWriter: repoWriter,
            publicBaseUrl: 'http://127.0.0.1:9',
            cipher: cipher,
          )
        : null;
    final panel = withPanel
        ? PanelApi(
            store: store,
            platform: platform,
            supervisor: supervisor,
            tokens: tokens,
            atproto: await _provider(tokens),
            credentialRotation: rotator,
          )
        : PanelApi(
            store: store,
            platform: platform,
            supervisor: supervisor,
            tokens: tokens,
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
      throttle: IpThrottle(maxPerWindow: 10000),
      panel: panel,
      ident: ident,
      world: world,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return CustodyNode._(
      listener,
      platform,
      store,
      tokens,
      pds,
      cipher,
      repoWriter,
      rotator,
    );
  }

  static Future<AtprotoAuthProvider> _provider(JoinTokens tokens) async {
    final world = FakeAtprotoWorld();
    await world.start();
    return AtprotoAuthProvider(
      publicBaseUrl: 'http://127.0.0.1:9',
      keys: await NodeClientKeys.generate(),
      tokens: tokens,
      identityResolver: NodeAtprotoResolver(
        entrywayUrl: world.origin,
        plcDirectoryUrl: world.origin,
        httpClient: world.newClient(),
        allowPrivateNetwork: true,
      ),
      httpClientFactory: world.newClient,
      allowPrivateNetwork: true,
    );
  }

  /// Creates a device account over the real route; returns the DID.
  Future<String> createDeviceAccount() async {
    final keys = Es256KeyPair.generate();
    final response = await http.post(
      base.replace(path: '/ident/device-account'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'rotationPubJwk': keys.publicJwk}),
    );
    expect(response.statusCode, 200, reason: response.body);
    return (jsonDecode(response.body) as Map<String, dynamic>)['did']
        as String;
  }

  Future<http.Response> post(
    String path,
    Map<String, dynamic> body, {
    String? bearer,
  }) =>
      http.post(
        base.replace(path: path),
        headers: {
          'Content-Type': 'application/json',
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
        body: jsonEncode(body),
      );

  Future<void> stop() async {
    await listener.close();
    await pds.stop();
    await repoWriter.close();
    store.close();
  }
}
