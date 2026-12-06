import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:livefire/livefire.dart' show Es256KeyPair;
import 'package:livefire_server/livefire_server.dart';
import 'package:test/test.dart';

import 'ident_test.dart' show FakePds;

/// Identity linking (docs/identity.md → "Signing in with Bluesky",
/// linking option 1 — the auth shortcut): a verified bluesky DID ↔
/// guest DID mapping in the platform store, proven either by the
/// device recovery key in-session or by the OAuth identity alone for
/// a new-browser relink; signing in then resumes the guest DID with a
/// minted `gs_` session. Includes the multi-connection SQLite race
/// (the same one-winner contract as claims) and the provider's merge
/// seam.
Future<void> main() async {
  group('NodeStore identity links', () {
    late NodeStore store;

    setUp(() {
      store = NodeStore.open(':memory:');
      addTearDown(store.close);
    });

    test('link, lookup both directions', () {
      final result = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g1', via: 'device_key');
      expect(result.ok, isTrue);
      expect(store.identityLinkFor('did:plc:blue')!.guestDid, 'did:plc:g1');
      expect(store.identityLinkOfGuest('did:plc:g1')!.blueskyDid,
          'did:plc:blue');
      expect(store.identityLinkFor('did:plc:other'), isNull);
    });

    test('re-pointing retires the old row, keeps history', () {
      store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g1', via: 'device_key');
      final again = store.linkIdentity(
          blueskyDid: 'did:plc:blue', guestDid: 'did:plc:g2', via: 'oauth_relink');
      expect(again.ok, isTrue);
      expect(store.identityLinkFor('did:plc:blue')!.guestDid, 'did:plc:g2');
      // The old guest is unlinked but its row (records, history) is
      // never deleted — retired, not removed.
      expect(store.identityLinkOfGuest('did:plc:g1'), isNull);
      expect(store.identityLinkHistoryCount(), 2);
    });

    test('oauth_relink refuses a guest linked elsewhere; device_key may move',
        () {
      store.linkIdentity(
          blueskyDid: 'did:plc:b1', guestDid: 'did:plc:g1', via: 'device_key');
      final refused = store.linkIdentity(
          blueskyDid: 'did:plc:b2', guestDid: 'did:plc:g1', via: 'oauth_relink');
      expect(refused.ok, isFalse);
      expect(refused.code, 'guest_linked_elsewhere');
      // Both sides consented via device proof: the guest may move.
      final moved = store.linkIdentity(
          blueskyDid: 'did:plc:b2', guestDid: 'did:plc:g1', via: 'device_key');
      expect(moved.ok, isTrue);
      expect(store.identityLinkOfGuest('did:plc:g1')!.blueskyDid, 'did:plc:b2');
      expect(store.identityLinkFor('did:plc:b1'), isNull);
    });

    test('invalid via is rejected', () {
      final result = store.linkIdentity(
          blueskyDid: 'a', guestDid: 'b', via: 'telepathy');
      expect(result.ok, isFalse);
      expect(result.code, 'invalid_via');
    });
  });

  group('two connections racing links (one file, isolates)', () {
    test('same bluesky DID, different guests: exactly one active link',
        () async {
      final dir = await Directory.systemTemp.createTemp('link-race-');
      addTearDown(() => dir.delete(recursive: true));
      final dbPath = '${dir.path}/race.db';
      NodeStore.open(dbPath).close(); // create the schema

      final outcomes = await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(() => _raceLink(dbPath, worker)),
      ]);

      final store = NodeStore.open(dbPath);
      addTearDown(store.close);
      // BEGIN IMMEDIATE serializes the retire+insert pairs: both calls
      // may legitimately succeed (a later device-key link re-points the
      // bluesky DID), but there is NEVER more than one active row per
      // side, and the history keeps every row.
      final link = store.identityLinkFor('did:plc:blue')!;
      expect(
          link.guestDid == 'did:plc:g0' || link.guestDid == 'did:plc:g1', isTrue);
      expect(store.identityLinkOfGuest(link.guestDid)!.blueskyDid,
          'did:plc:blue');
      expect(store.identityLinkHistoryCount(), 2);
      expect(store.historyRowsWhereActive(), 1, reason: '$outcomes');
    });

    test('guest raced by two bluesky DIDs: one winner (device_key moves it)',
        () async {
      final dir = await Directory.systemTemp.createTemp('link-race-');
      addTearDown(() => dir.delete(recursive: true));
      final dbPath = '${dir.path}/race.db';
      NodeStore.open(dbPath).close();

      await Future.wait([
        for (var worker = 0; worker < 2; worker++)
          Isolate.run(() => _raceLink(dbPath, worker, raceGuest: true)),
      ]);

      final store = NodeStore.open(dbPath);
      addTearDown(store.close);
      // The shared guest ends up owned by exactly one bluesky DID; the
      // loser's row (whichever committed first) was retired, not lost.
      final link = store.identityLinkOfGuest('did:plc:shared')!;
      expect(
          link.blueskyDid == 'did:plc:blue0' || link.blueskyDid == 'did:plc:blue1',
          isTrue);
      expect(store.identityLinkOfGuest(link.guestDid)!.blueskyDid,
          link.blueskyDid);
      expect(store.identityLinkHistoryCount(), 2);
      expect(store.historyRowsWhereActive(), 1);
    });
  });

  group('/ident/link routes against a real listener', () {
    late LinkNode node;

    setUp(() async {
      node = await LinkNode.start();
      addTearDown(node.stop);
    });

    test('disabled node answers 503', () async {
      final off = await LinkNode.start(linkEnabled: false);
      addTearDown(off.stop);
      final response = await off.post('/ident/link', {'guestDid': 'did:plc:g'});
      expect(response.statusCode, 503);
      expect(response.body, contains('linking_disabled'));
    });

    test('no ps_ session -> 401; invalid ps_ -> 401', () async {
      var response = await node.post('/ident/link', {'guestDid': 'did:plc:g'});
      expect(response.statusCode, 401);
      response = await node.post('/ident/link', {'guestDid': 'did:plc:g'},
          bearer: 'ps_forged');
      expect(response.statusCode, 401);
    });

    test('device-key proof links and resumes the guest', () async {
      final guest = await node.createGuest();
      final bluesky = 'did:plc:blue';

      // 1. A recovery nonce + assertion for the guest DID.
      final nonce = await node.fetchNonce(guest.did);
      final assertion = guest.keys.signAssertion(
          did: guest.did, nonce: nonce, now: DateTime.now().toUtc());

      // 2. Link with a ps_ session for the bluesky DID.
      final ps = node.panelSession(bluesky);
      var response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': nonce,
        'assertion': assertion,
      }, bearer: ps);
      expect(response.statusCode, 200, reason: response.body);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['via'], 'device_key');
      expect(body['blueskyDid'], bluesky);
      expect(body['guestDid'], guest.did);
      // The same response already resumes the guest: a gs_ session.
      expect(body['guestSession'], startsWith('gs_'));
      expect(body['guestDid'], guest.did);
      final check = node.tokens.verifyGuestSession(body['guestSession'] as String,
          now: DateTime.now().toUtc());
      expect(check.ok, isTrue);
      expect(check.session!.did, guest.did);

      // 3. GET shows the link to the signed-in bluesky.
      response = await node.get('/ident/link', bearer: ps);
      expect(response.statusCode, 200);
      final shown = jsonDecode(response.body) as Map<String, dynamic>;
      expect(shown['blueskyDid'], bluesky);
      expect((shown['link'] as Map)['guestDid'], guest.did);

      // 4. resumeLinkedGuest is the same mint the panel flow merges.
      final resumed = await node.ident.resumeLinkedGuest(bluesky);
      expect(resumed!['guestSession'], startsWith('gs_'));
      expect(resumed['guestHandle'], guest.handle);
    });

    test('a wrong nonce is refused and consumes the challenge', () async {
      final guest = await node.createGuest();
      // Like /ident/recover: the nonce is one-shot per attempt, pass or
      // fail — presenting a forged nonce burns the issued one.
      final nonce = await node.fetchNonce(guest.did);
      final signed = guest.keys.signAssertion(
          did: guest.did, nonce: nonce, now: DateTime.now().toUtc());
      var response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': 'forged-nonce',
        'assertion': signed,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 403);
      expect(response.body, contains('invalid_nonce'));

      // The consumed challenge cannot be replayed, even correctly…
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': nonce,
        'assertion': signed,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 403);

      // …but a fresh challenge + assertion links fine.
      final fresh = await node.fetchNonce(guest.did);
      final resigned = guest.keys.signAssertion(
          did: guest.did, nonce: fresh, now: DateTime.now().toUtc());
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': fresh,
        'assertion': resigned,
      }, bearer: node.panelSession('did:plc:blue'));
      expect(response.statusCode, 200, reason: response.body);

      // And that consumed nonce is dead for a replay.
      response = await node.post('/ident/link', {
        'guestDid': guest.did,
        'nonce': fresh,
        'assertion': resigned,
      }, bearer: node.panelSession('did:plc:blue2'));
      expect(response.statusCode, 403);
    });

    test('oauth-only relink: requires an existing link, guards the target',
        () async {
      final g1 = await node.createGuest();
      final g2 = await node.createGuest();
      final blue1 = 'did:plc:blue1';
      final blue2 = 'did:plc:blue2';

      // No link yet: proof required.
      var response = await node
          .post('/ident/link', {'guestDid': g1.did}, bearer: node.panelSession(blue1));
      expect(response.statusCode, 403);
      expect(response.body, contains('proof_required'));

      // Link blue1 -> g1 with the device key.
      await node.linkWithDeviceKey(blue1, g1);

      // An unlinked bluesky cannot relink onto the taken guest either
      // (it has no link row, so the OAuth identity alone proves
      // nothing about a guest switch).
      response = await node
          .post('/ident/link', {'guestDid': g1.did}, bearer: node.panelSession(blue2));
      expect(response.statusCode, 403);
      expect(response.body, contains('proof_required'));

      // A LINKED bluesky relinking onto another bluesky's guest: the
      // store's guard fires.
      await node.linkWithDeviceKey(blue2, g2);
      response = await node
          .post('/ident/link', {'guestDid': g1.did}, bearer: node.panelSession(blue2));
      expect(response.statusCode, 409);
      expect(response.body, contains('guest_linked_elsewhere'));

      // blue1 MAY re-point to a guest that is not linked elsewhere.
      final g3 = await node.createGuest();
      response = await node
          .post('/ident/link', {'guestDid': g3.did}, bearer: node.panelSession(blue1));
      expect(response.statusCode, 200, reason: response.body);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['via'], 'oauth_relink');
      expect(body['guestSession'], startsWith('gs_'));
      expect(body['guestDid'], g3.did);
      // g1 is unlinked now, its row retired (never deleted).
      expect(node.store.identityLinkOfGuest(g1.did), isNull);
    });

    test('validation: guestDid shape, half proof, unknown guest', () async {
      final ps = node.panelSession('did:plc:blue');
      var response =
          await node.post('/ident/link', {'guestDid': 'not-a-did'}, bearer: ps);
      expect(response.statusCode, 400);
      response = await node.post('/ident/link', {
        'guestDid': 'did:plc:g',
        'nonce': 'n',
      }, bearer: ps);
      expect(response.statusCode, 400);
      // Unknown guest DID with a device proof: 404 before nonce use.
      response = await node.post('/ident/link', {
        'guestDid': 'did:plc:unknown',
        'nonce': 'n',
        'assertion': 'x.y.z',
      }, bearer: ps);
      expect(response.statusCode, 404);
    });
  });

  group('AtprotoAuthProvider.panelFlowResult (linking merge seam)', () {
    test('merges guest resume fields; swallows hook failures', () async {
      final tokens = JoinTokens('panel-flow-test'.codeUnits);
      final base = await AtprotoAuthProvider.panelFlowResult(
        tokens: tokens,
        did: 'did:plc:blue',
        handle: 'blue.example.com',
      );
      expect(base['status'], 'ok');
      expect(base['session'], startsWith('ps_'));
      expect(base.containsKey('guestSession'), isFalse);

      final merged = await AtprotoAuthProvider.panelFlowResult(
        tokens: tokens,
        did: 'did:plc:blue',
        guestResume: (did) async => {
          'guestSession': 'gs_linked',
          'guestDid': 'did:plc:guest9',
        },
      );
      expect(merged['guestSession'], 'gs_linked');
      expect(merged['guestDid'], 'did:plc:guest9');
      expect(merged['session'], startsWith('ps_'));

      // A throwing hook must not break the panel sign-in.
      final resilient = await AtprotoAuthProvider.panelFlowResult(
        tokens: tokens,
        did: 'did:plc:blue',
        guestResume: (did) async => throw Exception('index down'),
      );
      expect(resilient['status'], 'ok');
      expect(resilient.containsKey('guestSession'), isFalse);
    });
  });
}

// ---- helpers ---------------------------------------------------------------

/// One racing worker: links the shared bluesky DID to this worker's
/// guest (or two bluesky DIDs onto one shared guest).
bool _raceLink(String dbPath, int worker, {bool raceGuest = false}) {
  final store = NodeStore.open(dbPath);
  try {
    return store
        .linkIdentity(
          blueskyDid: raceGuest ? 'did:plc:blue$worker' : 'did:plc:blue',
          guestDid: raceGuest ? 'did:plc:shared' : 'did:plc:g$worker',
          via: 'device_key',
        )
        .ok;
  } finally {
    store.close();
  }
}

/// A node with the identity ladder + linking enabled.
class LinkNode {
  LinkNode._(
      this.listener, this.platform, this.store, this.tokens, this.ident, this.pds);

  final RoomsListener listener;
  final PlatformStore platform;
  final NodeStore store;
  final JoinTokens tokens;
  final GuestIdentityApi ident;
  final FakePds pds;

  Uri get base => Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<LinkNode> start({bool linkEnabled = true}) async {
    final pds = FakePds();
    await pds.start();
    final store = NodeStore.open(':memory:');
    final platform = SqlitePlatformStore(store, adminDids: const []);
    final tokens = JoinTokens('link-test-secret!!'.codeUnits);
    final supervisor = RoomSupervisor(factories: const [])..startTicker(hz: 10);
    final cipher = CredentialCipher.testKey();
    final ident = GuestIdentityApi(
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
      linkEnabled: linkEnabled,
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
      ident: ident,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return LinkNode._(listener, platform, store, tokens, ident, pds);
  }

  /// Creates a guest over the real route, keeping the recovery keypair.
  Future<({String did, String handle, Es256KeyPair keys})> createGuest() async {
    final keys = Es256KeyPair.generate();
    final response = await http.post(
      base.replace(path: '/ident/device-account'),
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'rotationPubJwk': keys.publicJwk}),
    );
    expect(response.statusCode, 200, reason: response.body);
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    return (
      did: body['did'] as String,
      handle: body['handle'] as String,
      keys: keys,
    );
  }

  Future<String> fetchNonce(String did) async {
    final response = await http.get(
      base.replace(path: '/ident/nonce', queryParameters: {'did': did}),
    );
    expect(response.statusCode, 200);
    return (jsonDecode(response.body) as Map<String, dynamic>)['nonce']
        as String;
  }

  /// A real signed ps_ session for [blueskyDid] (we own the node
  /// secret — exactly how the operator mints one in tests).
  String panelSession(String blueskyDid) => tokens.mintPanelSession(
        blueskyDid,
        now: DateTime.now().toUtc(),
      );

  /// The full device-key link dance.
  Future<http.Response> linkWithDeviceKey(
      String blueskyDid, ({String did, String handle, Es256KeyPair keys}) guest) async {
    final nonce = await fetchNonce(guest.did);
    final assertion = guest.keys.signAssertion(
        did: guest.did, nonce: nonce, now: DateTime.now().toUtc());
    return post('/ident/link', {
      'guestDid': guest.did,
      'nonce': nonce,
      'assertion': assertion,
    }, bearer: panelSession(blueskyDid));
  }

  Future<http.Response> post(String path, Map<String, dynamic> body,
          {String? bearer}) =>
      http.post(
        base.replace(path: path),
        headers: {
          'Content-Type': 'application/json',
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
        body: jsonEncode(body),
      );

  Future<http.Response> get(String path, {String? bearer}) => http.get(
        base.replace(path: path),
        headers: {
          if (bearer != null) 'Authorization': 'Bearer $bearer',
        },
      );

  Future<void> stop() async {
    await listener.close();
    await pds.stop();
    store.close();
  }
}
