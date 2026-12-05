import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:livefire_server/livefire_server.dart';
import 'package:test/test.dart';

import 'ident_test.dart' show FakePds;
import 'supabase_stub.dart';

/// One fixed test operator key for the whole file (custody tests
/// construct their own ciphers when they need different keys).
final cipher = CredentialCipher.testKey();

/// One node under test: the full world stack — listener + ident +
/// world — in the requested persistence mode, against a fake stock
/// PDS that models invite-minted account creation AND guest repo
/// writes (sessions, blobs, records).
class WorldNode {
  WorldNode._(this.listener, this.platform, this.tokens);

  final RoomsListener listener;
  final PlatformStore platform;
  final JoinTokens tokens;

  Uri get base => Uri.parse('http://127.0.0.1:${listener.port}');

  static Future<WorldNode> start(
    FakePds pds, {
    required bool postgres,
    bool flakyIndexOnce = false,
    DateTime Function()? clock,
  }) async {
    final store = NodeStore.open(':memory:');
    final tokens = JoinTokens('world-test-secret!!'.codeUnits);
    final PlatformStore platform;
    if (postgres) {
      final supabase = FakeSupabase('svc-key-1');
      await supabase.start();
      platform = await SupabasePlatformStore.connect(
        supabase.origin,
        'svc-key-1',
        bootstrapKeys: const {},
        seedAdminDids: const [],
      );
      addTearDown(supabase.stop);
    } else {
      platform = SqlitePlatformStore(store, adminDids: const []);
    }
    // SQLite-only failure injection: the platform's index write throws
    // once (the PDS write has already succeeded by then) — the
    // partial-failure path the operation key reconciles.
    if (flakyIndexOnce && !postgres) {
      return _flakyNode(pds, store, platform, tokens);
    }
    final supervisor = RoomSupervisor(factories: [
      RelayAuthorityFactory(
        creatorVerify: (roomKey, token) => tokens.verify(token,
            roomKey: roomKey, now: DateTime.now().toUtc()),
      ),
    ]);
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
      cipher: cipher,
      throttle: IpThrottle(maxPerWindow: 10000),
    );
    final world = WorldApi(
      clock: clock ?? DateTime.now,
      platform: platform,
      tokens: tokens,
      store: store,
      supervisor: supervisor,
      repoWriter: GuestRepoWriter(pdsUrl: Uri.parse(pds.origin)),
      publicBaseUrl: 'http://127.0.0.1:9',
      cipher: cipher,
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
      world: world,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    return WorldNode._(listener, platform, tokens);
  }

  Future<void> stop() async {
    await listener.close();
    await listener.supervisor.close();
    listener.store.close();
    await platform.close();
  }

  /// A node whose platform store drops the FIRST index write (claim
  /// and object each fail once) after the PDS commit succeeded.
  static Future<WorldNode> _flakyNode(
    FakePds pds,
    NodeStore store,
    PlatformStore inner,
    JoinTokens tokens,
  ) async {
    final platform = _FlakyOncePlatform(store, adminDids: const []);
    final supervisor = RoomSupervisor(factories: [
      RelayAuthorityFactory(
        creatorVerify: (roomKey, token) => tokens.verify(token,
            roomKey: roomKey, now: DateTime.now().toUtc()),
      ),
    ]);
    final world = WorldApi(
      platform: platform,
      tokens: tokens,
      store: store,
      supervisor: supervisor,
      repoWriter: GuestRepoWriter(pdsUrl: Uri.parse(pds.origin)),
      publicBaseUrl: 'http://127.0.0.1:9',
      cipher: cipher,
    );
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
      cipher: cipher,
      throttle: IpThrottle(maxPerWindow: 10000),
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
      world: world,
    );
    await listener.start(port: 0, address: '127.0.0.1');
    final node = WorldNode._(listener, platform, tokens);
    return node;
  }
}

/// Forwards to the SQLite store; the first claimWorldPlot and
/// addWorldObject each throw once (simulating an index outage AFTER
/// the PDS write already committed).
class _FlakyOncePlatform extends SqlitePlatformStore {
  _FlakyOncePlatform(super.store, {required super.adminDids});

  int failClaims = 1;
  int failObjects = 1;

  @override
  Future<WorldMutationResult> claimWorldPlot({
    required String did,
    required int plotI,
    required int plotJ,
    required Map<String, dynamic> payload,
    String? operationKey,
  }) async {
    if (failClaims > 0) {
      failClaims--;
      throw StateError('index unavailable');
    }
    return super.claimWorldPlot(
      did: did,
      plotI: plotI,
      plotJ: plotJ,
      payload: payload,
      operationKey: operationKey,
    );
  }

  @override
  Future<WorldMutationResult> addWorldObject({
    required String did,
    required int plotI,
    required int plotJ,
    required int triCount,
    required Map<String, dynamic> payload,
    String? operationKey,
  }) async {
    if (failObjects > 0) {
      failObjects--;
      throw StateError('index unavailable');
    }
    return super.addWorldObject(
      did: did,
      plotI: plotI,
      plotJ: plotJ,
      triCount: triCount,
      payload: payload,
      operationKey: operationKey,
    );
  }
}

/// A tiny one-triangle mesh, plot-local mm.
List<int> get meshBytes => WorldMesh.encode(
      const [
        WorldMeshVertex(x: 0, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
        WorldMeshVertex(x: 500, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
        WorldMeshVertex(x: 0, y: 0, z: 500, nx: 0, ny: 10000, nz: 0),
      ],
      [0, 1, 2],
    );

Future<void> main() async {
  final client = http.Client();

  Future<Map<String, dynamic>> call(
    WorldNode node,
    String method,
    String path, {
    Map<String, dynamic>? body,
    String? session,
  }) async {
    // The path may carry a query (?after=...), so parse the whole
    // string: Uri.replace(path:) would escape the '?' into the path.
    final response = await (method == 'GET'
        ? client.get(
            Uri.parse('${node.base}$path'),
            headers: {
              if (session != null) 'Authorization': 'Bearer $session',
            },
          )
        : client.post(
            node.base.replace(path: path),
            headers: {
              'Content-Type': 'application/json',
              if (session != null) 'Authorization': 'Bearer $session',
            },
            body: jsonEncode(body ?? {}),
          ));
    return {
      'status': response.statusCode,
      'body': response.body.isEmpty
          ? <String, dynamic>{}
          : jsonDecode(response.body) as Map<String, dynamic>,
    };
  }

  /// Signs in a fresh device account; returns (did, gs_ session).
  Future<(String, String, Map<String, dynamic>)> signIn(WorldNode node) async {
    final keys = await NodeClientKeys.generate();
    final pub = keys.publicJwks()['keys'].first as Map<String, dynamic>;
    final created = await call(node, 'POST', '/ident/device-account',
        body: {'rotationPubJwk': pub});
    expect(created['status'], 200, reason: jsonEncode(created));
    final body = created['body'] as Map<String, dynamic>;
    return (body['did'] as String, body['session'] as String, body);
  }

  for (final mode in ['sqlite', 'postgres']) {
    group('world routes ($mode mode)', () {
      test('atlas upload grants, PDS replacement and peer events', () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        var now = DateTime.now().toUtc();
        final node = await WorldNode.start(pds, postgres: mode == 'postgres', clock: () => now);
        addTearDown(node.stop);
        final (did, owner, _) = await signIn(node);
        final (_, peer, _) = await signIn(node);
        final plot = {'plotI': 2, 'plotJ': 2};
        await call(node, 'POST', '/v1/world/claim', body: plot, session: owner);
        Future<Map<String, dynamic>> begin(String session) => call(node, 'POST',
            '/v1/world/atlas/begin', session: session,
            body: {...plot, 'regions': {'roof': [0, 0, 0.5, 1]}});
        Future<String> grant() async {
          final response = await begin(owner);
          expect(response['status'], 200, reason: response.toString());
          return response['body']['uploadToken'] as String;
        }
        Future<http.Response> upload(String token, List<int> png) =>
            client.post(node.base.resolve('/v1/world/atlas/upload'),
                headers: {'Authorization': 'Bearer $token', 'Content-Type': 'image/png'},
                body: png);
        expect((await begin(peer))['status'], 403);
        final pixels = img.Image(width: 2, height: 2, numChannels: 4);
        expect((await upload(await grant(), img.encodePng(pixels))).statusCode, 400);
        final expired = await grant();
        now = now.add(const Duration(minutes: 5));
        expect((await upload(expired, img.encodePng(pixels))).statusCode, 401);
        expect((await upload(await grant(), List<int>.filled(1024*1024+1,0))).statusCode, 413);
        expect(pds.blobs, isEmpty);
        final obsolete = await grant();
        final token = await grant();
        pixels.clear(img.ColorRgba8(50, 170, 20, 255));
        final png = img.encodePng(pixels);
        expect((await upload(obsolete, png)).statusCode, 401);
        final first = await upload(token, png);
        expect(first.statusCode, 200, reason: first.body);
        expect((await upload(token, png)).statusCode, 401);
        pixels.setPixelRgba(0, 1, 20, 40, 240, 255);
        final second = await upload(await grant(), img.encodePng(pixels));
        expect(second.statusCode, 200, reason: second.body);
        final a = jsonDecode(first.body), b = jsonDecode(second.body);
        expect(b['recordUri'], a['recordUri']);
        expect(b['cid'], isNot(a['cid']));
        final record = pds.records.singleWhere((r) => r.collection == 'com.holotype.world.plotAtlas');
        expect(record.did, did);
        expect(record.rkey, 'plot-2_2');
        expect(record.record['image'], {
          r'$type': 'blob', 'ref': {r'$link': b['cid']},
          'mimeType': 'image/png', 'size': pds.blobs.last.bytes.length});
        expect(record.record['regions'], {'roof': [0, 0, 32768, 65535]});
        final replay = await call(node, 'GET', '/v1/world/events?after=0', session: peer);
        final events = replay['body']['events'] as List;
        expect(events.map((e) => e['type']), ['claim', 'atlas', 'atlas']);
        expect(events.last, containsPair('did', did));
        final info = await node.platform.worldPlotAt(2,2);
        expect(info!.objectCount, 0);
        expect(info.triCount, 0);
      });

      test('full lifecycle: device account -> claim -> object -> fold',
          () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);

        // No session: 401 on every guarded route.
        expect((await call(node, 'POST', '/v1/world/claim',
                body: {'plotI': 2, 'plotJ': 2}))['status'],
            401);
        expect(
            (await call(
                    node, 'GET', '/v1/world/events?after=0&limit=10'))['status'],
            401);

        // ---- claim ------------------------------------------------------
        final claim = await call(node, 'POST', '/v1/world/claim',
            body: {'plotI': 2, 'plotJ': 2}, session: session);
        expect(claim['status'], 201, reason: jsonEncode(claim));
        final claimBody = claim['body'] as Map<String, dynamic>;
        expect(claimBody['recordUri'],
            startsWith('at://$did/com.holotype.world.plot/'));
        expect(claimBody['seq'], greaterThan(0));

        // The plot record was committed to the player's repo, integers
        // only, via a session on the STORED credentials.
        expect(pds.records, hasLength(1));
        final record = pds.records.single;
        expect(record.did, did);
        expect(record.collection, 'com.holotype.world.plot');
        expect(record.record['plotI'], 2);
        expect(record.record['plotJ'], 2);
        expect(record.record['did'], did);
        expect(record.record['claimedAt'], isA<String>());

        // ---- object -----------------------------------------------------
        final object = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'triCount': 1,
              'x': 2300,
              'y': 0,
              'z': 2300,
              'yawDeg': 45,
              'meshBase64': base64Encode(meshBytes),
            },
            session: session);
        expect(object['status'], 201, reason: jsonEncode(object));
        final objectBody = object['body'] as Map<String, dynamic>;
        expect(objectBody['blobCid'], startsWith('bafk'));

        // Blob + record both landed in the repo, as the guest.
        expect(pds.blobs.single.did, did);
        expect(pds.blobs.single.bytes, meshBytes);
        final objectRecord = pds.records.last;
        expect(objectRecord.collection, 'com.holotype.world.object');
        expect(objectRecord.record['blobCid'], objectBody['blobCid']);
        expect(objectRecord.record[r'$type'], objectRecord.collection);
        expect(objectRecord.record['mesh'], {
          r'$type': 'blob',
          'ref': {r'$link': objectBody['blobCid']},
          'mimeType': 'application/octet-stream',
          'size': meshBytes.length,
        });
        expect(objectRecord.record['triCount'], 1);
        expect(objectRecord.record['yawDeg'], 45);
        expect(objectRecord.record.containsKey('x'), isTrue);

        // ---- assignment map (public, no auth) ----------------------------
        final plots = await call(node, 'GET', '/v1/world/plots');
        expect(plots['status'], 200);
        final plotList =
            ((plots['body'] as Map)['plots'] as List).cast<Map>();
        expect(plotList.single['plotI'], 2);
        expect(plotList.single['did'], did);
        expect(plotList.single['objectCount'], 1);

        // ---- fold ---------------------------------------------------------
        final events = await call(
            node, 'GET', '/v1/world/events?after=0&limit=10',
            session: session);
        expect(events['status'], 200);
        final list =
            ((events['body'] as Map)['events'] as List).cast<Map>();
        expect(list.map((e) => e['type']).toList(), ['claim', 'object']);
        expect(list.first['recordUri'], claimBody['recordUri']);
        expect(list.last['blobCid'], objectBody['blobCid']);
        expect(list.last['seq'], greaterThan(list.first['seq']));
        final lastSeq = (events['body'] as Map)['lastSeq'];
        expect(lastSeq, list.last['seq']);

        // after=lastSeq is empty; limit windows page.
        final tail = await call(
            node, 'GET', '/v1/world/events?after=$lastSeq',
            session: session);
        expect(((tail['body'] as Map)['events'] as List), isEmpty);
        final page = await call(
            node, 'GET', '/v1/world/events?after=0&limit=1',
            session: session);
        expect(((page['body'] as Map)['events'] as List), hasLength(1));
      });

      test('guards: square, taken, one-plot, ownership, mesh, rate',
          () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);
        final (otherDid, otherSession, _) = await signIn(node);
        // The validation-failure attempts below consume build budget
        // (the throttle runs before decoding now), so they run as a
        // third player to keep the rate loop's budget clean.
        final (_, probeSession, _) = await signIn(node);

        // Square-overlapping plots do not exist.
        for (final (i, j) in [(1, 1), (0, 1), (1, 0), (-1, -1)]) {
          final bad = await call(node, 'POST', '/v1/world/claim',
              body: {'plotI': i, 'plotJ': j}, session: session);
          expect(bad['status'], 400,
              reason: 'plot ($i,$j) must not exist');
          expect((bad['body'] as Map)['error']['code'], 'plot_not_exists');
        }
        // Non-integer fields.
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 2.5, 'plotJ': 2},
                    session: session))['status'],
            400);

        // Claim -> second account on the same plot -> 409; the owner
        // cannot claim a second -> 409.
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 3, 'plotJ': 3},
                    session: session))['status'],
            201);
        final taken = await call(node, 'POST', '/v1/world/claim',
            body: {'plotI': 3, 'plotJ': 3}, session: otherSession);
        expect(taken['status'], 409);
        expect((taken['body'] as Map)['error']['code'], 'plot_taken');
        final second = await call(node, 'POST', '/v1/world/claim',
            body: {'plotI': 4, 'plotJ': 4}, session: session);
        expect(second['status'], 409);
        expect((second['body'] as Map)['error']['code'], 'already_own_plot');

        // Object guards: unknown plot, someone else's plot, bad mesh,
        // tri mismatch.
        expect(
            (await call(node, 'POST', '/v1/world/object',
                    body: {
                      'plotI': 9,
                      'plotJ': 9,
                      'triCount': 1,
                      'x': 10700,
                      'y': 0,
                      'z': 10700,
                      'yawDeg': 0,
                      'meshBase64': base64Encode(meshBytes),
                    },
                    session: probeSession))['status'],
            404);
        final notOwner = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 1,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
            },
            session: otherSession);
        expect(notOwner['status'], 403);
        expect((notOwner['body'] as Map)['error']['code'], 'not_owner');

        final badMagic = base64Encode([0x4F, 0x46, 0x4D, 0x30, 0, 0, 0, 0, 0, 0, 0, 0]);
        final badMesh = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 1,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': badMagic,
            },
            session: probeSession);
        expect(badMesh['status'], 400);
        expect((badMesh['body'] as Map)['error']['code'], 'mesh_invalid');

        final triMismatch = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 7, // the mesh has 1
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
            },
            session: probeSession);
        expect(triMismatch['status'], 400);
        expect((triMismatch['body'] as Map)['error']['code'],
            'tri_count_mismatch');
        expect(pds.records.where((r) => r.collection.endsWith('.object')),
            isEmpty,
            reason: 'nothing was committed or indexed');

        // Blob size cap: > 2 MiB of mesh -> 413 without touching the PDS.
        final huge = WorldMesh.encode(
          List.generate(
            180000,
            (i) => WorldMeshVertex(
                x: i % 30000, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
          ),
          List.generate(180, (i) => [0, 1, 2]).expand((t) => t).toList(),
        );
        expect(huge.length, greaterThan(WorldLayout.maxMeshBytes));
        final tooBig = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 60,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': base64Encode(huge),
            },
            session: probeSession);
        expect(tooBig['status'], 413);
        expect(pds.blobs, isEmpty);

        // Build rate: 30/minute per DID. 30 objects fit under the caps
        // (200 objects, 100k tris) — the 31st is refused.
        var rateOk = 0;
        for (var i = 0; i < 30; i++) {
          final placed = await call(node, 'POST', '/v1/world/object',
              body: {
                'plotI': 3,
                'plotJ': 3,
                'triCount': 1,
                'x': 3500,
                'y': 0,
                'z': 3500,
                'yawDeg': 0,
                'meshBase64': base64Encode(meshBytes),
              },
              session: session);
          expect(placed['status'], 201, reason: 'object $i');
          rateOk++;
        }
        expect(rateOk, 30);
        final limited = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 1,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
            },
            session: session);
        expect(limited['status'], 429);
        expect((limited['body'] as Map)['error']['code'], 'build_rate_limited');

        // The other player is unaffected (per-DID window).
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 5, 'plotJ': 5},
                    session: otherSession))['status'],
            201);
        expect(otherDid, isNot(did));
      });

      test('blob upload: modern ref-link shape (default) and legacy cid',
          () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        // ---- modern (default): the fixture answers the reference PDS
        // 0.4.x shape — cid ONLY inside blob.ref's $link — so any cid
        // the client sees proves the modern parse.
        final (did, session, _) = await signIn(node);
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 2, 'plotJ': 2},
                    session: session))['status'],
            201);
        final modern = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'triCount': 1,
              'x': 2300,
              'y': 0,
              'z': 2300,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
            },
            session: session);
        expect(modern['status'], 201, reason: jsonEncode(modern));
        final modernCid =
            (modern['body'] as Map)['blobCid'] as String;
        expect(modernCid, 'bafk1-${meshBytes.length}');
        // The committed record references exactly that cid.
        expect(
          pds.records.last.record['blobCid'],
          modernCid,
        );

        // ---- legacy: flip the fixture to the top-level-cid shape and
        // place a second object from a second account.
        pds.blobLegacyShape = true;
        final (did2, session2, _) = await signIn(node);
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 3, 'plotJ': 3},
                    session: session2))['status'],
            201);
        final legacy = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 1,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
            },
            session: session2);
        expect(legacy['status'], 201, reason: jsonEncode(legacy));
        final legacyCid = (legacy['body'] as Map)['blobCid'] as String;
        expect(legacyCid, 'bafk2-${meshBytes.length}');
        expect(pds.records.last.record['blobCid'], legacyCid);
        expect(did2, isNot(did));
      });

      test('operation ids: duplicate submits replay; retries reconcile',
          () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);

        // ---- claim: first submit commits -------------------------------
        const claimOp = 'op-claim-aaaaaaaaaa';
        final first = await call(node, 'POST', '/v1/world/claim',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'operationId': claimOp,
            },
            session: session);
        expect(first['status'], 201, reason: jsonEncode(first));
        final firstSeq = (first['body'] as Map)['seq'];

        // The record carries the operation id as its deterministic rkey.
        expect(pds.records.single.rkey, claimOp);
        expect(
          pds.records.single.record['recordUri'],
          isNull,
        ); // sanity: record fields are the raw payload

        // ---- duplicate submit: replays the ORIGINAL outcome -------------
        final again = await call(node, 'POST', '/v1/world/claim',
            body: {
              'plotI': 6, // different plot in the body: irrelevant
              'plotJ': 6,
              'operationId': claimOp,
            },
            session: session);
        expect(again['status'], 200, reason: jsonEncode(again));
        final againBody = again['body'] as Map;
        expect(againBody['deduplicated'], isTrue);
        expect(againBody['seq'], firstSeq);
        expect(againBody['plotI'], 2, reason: 'the ORIGINAL outcome');
        // One record, one event — no duplicates.
        expect(pds.records, hasLength(1));
        final events = await call(
            node, 'GET', '/v1/world/events?after=0&limit=10',
            session: session);
        expect(((events['body'] as Map)['events'] as List), hasLength(1));

        // ---- object: same behavior -------------------------------------
        final placed = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'triCount': 1,
              'x': 2300,
              'y': 0,
              'z': 2300,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
              'operationId': 'op-object-bbbbbb',
            },
            session: session);
        expect(placed['status'], 201, reason: jsonEncode(placed));
        final objectSeq = (placed['body'] as Map)['seq'];

        final objectAgain = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'triCount': 1,
              'x': 2300,
              'y': 0,
              'z': 2300,
              'yawDeg': 0,
              'meshBase64': base64Encode(meshBytes),
              'operationId': 'op-object-bbbbbb',
            },
            session: session);
        expect(objectAgain['status'], 200);
        expect((objectAgain['body'] as Map)['deduplicated'], isTrue);
        expect((objectAgain['body'] as Map)['seq'], objectSeq);

        // Counters moved exactly once.
        final plots = await call(node, 'GET', '/v1/world/plots');
        final plotRow =
            ((plots['body'] as Map)['plots'] as List).cast<Map>().single;
        expect(plotRow['objectCount'], 1);
        expect(plotRow['triCount'], 1);

        // Bad operation ids are rejected up front.
        final badOp = await call(node, 'POST', '/v1/world/claim',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'operationId': 'bad id!',
            },
            session: session);
        expect(badOp['status'], 400);
      });

      test('partial failure: PDS success + index failure reconciles',
          () async {
        // SQLite mode injects the index failure; the reconciliation
        // contract is store-level (proved over RPC and SQL too).
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(
          pds,
          postgres: false,
          flakyIndexOnce: true,
        );
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);
        const claimOp = 'op-claim-partial1';

        // Attempt 1: the PDS record commits, the index write dies.
        final failed = await call(node, 'POST', '/v1/world/claim',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'operationId': claimOp,
            },
            session: session);
        expect(failed['status'], 500, reason: jsonEncode(failed));
        // The record exists in the repo (PDS write preceded the index).
        expect(pds.records, hasLength(1));
        expect(pds.records.single.rkey, claimOp);
        // ...but nothing is indexed.
        expect(await node.platform.listWorldPlots(), isEmpty);

        // Retry with the SAME operation id: the deterministic rkey
        // re-writes the same record (no duplicate) and the index
        // commit succeeds.
        final retried = await call(node, 'POST', '/v1/world/claim',
            body: {
              'plotI': 2,
              'plotJ': 2,
              'operationId': claimOp,
            },
            session: session);
        expect(retried['status'], 201, reason: jsonEncode(retried));
        expect(pds.records, hasLength(1),
            reason: 'the retry re-wrote the SAME record by rkey');
        expect(pds.recordWrites, hasLength(2),
            reason: 'two PDS writes, one record');
        final plots = await node.platform.listWorldPlots();
        expect(plots.single.did, did);

        // The same reconciliation for objects.
        const objectOp = 'op-object-partial1';
        Future<Map<String, dynamic>> place() => call(
              node,
              'POST',
              '/v1/world/object',
              body: {
                'plotI': 2,
                'plotJ': 2,
                'triCount': 1,
                'x': 2300,
                'y': 0,
                'z': 2300,
                'yawDeg': 0,
                'meshBase64': base64Encode(meshBytes),
                'operationId': objectOp,
              },
              session: session,
            );
        expect((await place())['status'], 500); // blob + record, no index
        expect(pds.blobs, hasLength(1));
        final retriedObject = await place();
        expect(retriedObject['status'], 201, reason: jsonEncode(retriedObject));
        expect(pds.blobs, hasLength(2),
            reason: 'blobs are content-addressed re-uploads; harmless');
        expect(pds.records.where((r) => r.rkey == objectOp), hasLength(1));
        final plotRow = (await node.platform.listWorldPlots()).single;
        expect(plotRow.objectCount, 1);
        expect(plotRow.triCount, 1);
      });

      test('hardening: body cap before buffering, throttle before decode, '
          'transformed bounds', () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 2, 'plotJ': 2},
                    session: session))['status'],
            201);

        // ---- content-length is checked BEFORE the body is buffered ----
        // A raw socket declares an absurd Content-Length and sends NO
        // body: the route must answer 413 from the headers alone —
        // if it buffered first, this would hang waiting for the body.
        final socket = await Socket.connect('127.0.0.1', node.listener.port);
        socket.write('POST /v1/world/object HTTP/1.1\r\n'
            'Host: 127.0.0.1\r\n'
            'Authorization: Bearer $session\r\n'
            'Content-Type: application/json\r\n'
            'Content-Length: 99999999\r\n'
            '\r\n');
        final statusLine = await socket
            .map(utf8.decode)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 5));
        socket.destroy();
        expect(statusLine, contains(' 413 '),
            reason: 'the oversized declared body was refused up front: '
                '\$statusLine');

        // An actually-oversized body (real bytes) is refused before it
        // is buffered and never touches the PDS. The server drops the
        // connection rather than draining the input, so the client sees
        // either the 413 or a broken pipe mid-upload — both prove the
        // body was never accepted.
        final hugeBody = 'x' * (WorldApi.maxBodyBytes + 1024);
        Object? uploadError;
        var bigStatus = 0;
        try {
          final big = await call(node, 'POST', '/v1/world/object',
              body: {
                'plotI': 2,
                'plotJ': 2,
                'triCount': 1,
                'x': 2300,
                'y': 0,
                'z': 2300,
                'yawDeg': 0,
                'meshBase64': hugeBody,
              },
              session: session);
          bigStatus = big['status'] as int;
          if (bigStatus == 413) {
            expect((big['body'] as Map)['error']['code'], 'body_too_large');
          }
        } catch (error) {
          uploadError = error; // broken pipe mid-upload: also a refusal
        }
        expect(bigStatus == 413 || uploadError != null, isTrue);
        expect(pds.blobs, isEmpty);

        // ---- the throttle runs BEFORE mesh decoding ---------------------
        // 30 attempts with garbage meshes burn the budget; the 31st is
        // 429 even though every payload was invalid (never decoded).
        final (_, spam, _) = await signIn(node);
        for (var i = 0; i < 30; i++) {
          final bad = await call(node, 'POST', '/v1/world/object',
              body: {
                'plotI': 3,
                'plotJ': 3,
                'triCount': 1,
                'x': 3500,
                'y': 0,
                'z': 3500,
                'yawDeg': 0,
                'meshBase64': 'not-base64-at-all!!',
              },
              session: spam);
          expect(bad['status'], anyOf(400, 404),
              reason: 'invalid payloads fail validation');
        }
        final throttled = await call(node, 'POST', '/v1/world/object',
            body: {
              'plotI': 3,
              'plotJ': 3,
              'triCount': 1,
              'x': 3500,
              'y': 0,
              'z': 3500,
              'yawDeg': 0,
              'meshBase64': 'zzzz',
            },
            session: spam);
        expect(throttled['status'], 429);

        // ---- transformed mesh bounds vs WorldLayout.inPlot -------------
        // A mesh whose footprint (with rotation) leaves the plot ground
        // is rejected even though its origin is inside.
        final (_, builder, _) = await signIn(node);
        expect(
            (await call(node, 'POST', '/v1/world/claim',
                    body: {'plotI': 3, 'plotJ': 3},
                    session: builder))['status'],
            201);
        // Plot (3,3) ground: x,z in [3000,4000]. A 60 cm arm at the
        // west edge, yaw 0: inside; yaw 90 rotates it north — still
        // inside; at the CORNER (3000,3000) rotated -45 degrees it
        // swings off the west edge.
        final arm = WorldMesh.encode(
          [
            const WorldMeshVertex(x: 0, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
            const WorldMeshVertex(x: 600, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
            const WorldMeshVertex(x: 0, y: 0, z: 60, nx: 0, ny: 10000, nz: 0),
          ],
          [0, 1, 2],
        );
        Future<Map<String, dynamic>> place(int x, int z, int yaw) =>
            call(node, 'POST', '/v1/world/object',
                body: {
                  'plotI': 3,
                  'plotJ': 3,
                  'triCount': 1,
                  'x': x,
                  'y': 0,
                  'z': z,
                  'yawDeg': yaw,
                  'meshBase64': base64Encode(arm),
                },
                session: builder);

        final inside = await place(3050, 3050, 0);
        expect(inside['status'], 201, reason: jsonEncode(inside));

        // Origin inside the plot, but the rotated arm crosses the west
        // edge (x < 3000): rejected.
        final outside = await place(3020, 3500, 180);
        expect(outside['status'], 400);
        expect((outside['body'] as Map)['error']['code'], 'mesh_out_of_plot');
        expect(pds.records.where((r) => r.rkey.startsWith('3lworld') == false),
            isNotEmpty);

        // A placement whose ORIGIN is off the plot ground (path strip)
        // is rejected too.
        final offPlot = await place(2900, 3500, 0);
        expect(offPlot['status'], 400);
        expect((offPlot['body'] as Map)['error']['code'], 'mesh_out_of_plot');
        expect(did, isNotEmpty);
      });

      test('room: create-or-return, deterministic key, did-bound token',
          () async {
        final pds = FakePds();
        await pds.start();
        addTearDown(pds.stop);
        final node = await WorldNode.start(pds, postgres: mode == 'postgres');
        addTearDown(node.stop);

        final (did, session, _) = await signIn(node);
        final room = await call(node, 'POST', '/v1/world/room',
            session: session);
        expect(room['status'], 200, reason: jsonEncode(room));
        final body = room['body'] as Map<String, dynamic>;
        final today = DateTime.now().toUtc();
        expect(
            body['roomKey'],
            'world-'
            '${today.year}${today.month.toString().padLeft(2, '0')}'
            '${today.day.toString().padLeft(2, '0')}');
        expect(body['roomId'], startsWith('rm_'));
        expect(body['url'], startsWith('ws://127.0.0.1:9/play/world-'));
        final joinToken = body['joinToken'] as String;
        expect(joinToken, startsWith('jt_'));
        // The token carries the caller's DID (identity binding in the
        // room hub) and opens exactly that room.
        final check = node.tokens.verify(
          joinToken,
          roomKey: body['roomKey'] as String,
          now: DateTime.now().toUtc(),
        );
        expect(check.ok, isTrue);
        expect(check.payload!.did, did);

        // Second call returns the SAME room (no duplicate).
        final again = await call(node, 'POST', '/v1/world/room',
            session: session);
        expect(
            (again['body'] as Map)['roomId'], body['roomId']);
        expect((again['body'] as Map)['roomKey'], body['roomKey']);

        // The room is a real supervised relay room with chat + pose.
        final supervised =
            node.listener.supervisor.room(body['roomKey'] as String);
        expect(supervised, isNotNull);
        expect(supervised!.capacity, 64);
      });
    });
  }
}
