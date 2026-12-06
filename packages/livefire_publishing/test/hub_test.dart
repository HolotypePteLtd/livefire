// The games hub: the catalog record, one-call publish against a loopback
// PDS, and the directory read against a loopback node.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

/// The PDS surface the publisher uses: uploadBlob, getRecord,
/// createRecord/putRecord (swapRecord) and deleteRecord, bearer `good`.
Future<(HttpServer, List<Json>)> _pds() async {
  final records = <String, Json>{};
  final blobs = <String, int>{};
  final log = <Json>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  var uploads = 0, writes = 0;
  server.listen((req) async {
    final res = req.response;
    res.headers.contentType = ContentType.json;
    void out(int status, Object value) {
      res.statusCode = status;
      res.write(jsonEncode(value));
    }

    try {
      final path = req.uri.path, q = req.uri.queryParameters;
      if (req.method == 'GET' && path == '/xrpc/com.atproto.repo.getRecord') {
        final record = records[q['rkey']!];
        if (record == null) return out(400, {'error': 'RecordNotFound'});
        return out(200, {
          'uri': 'at://did:plc:dev/${q['collection']}/${q['rkey']}',
          'cid': record['cid'],
          'value': record['value'],
        });
      }
      if (req.headers.value('authorization') != 'Bearer good') {
        return out(401, {'error': 'InvalidToken'});
      }
      if (path == '/xrpc/com.atproto.repo.uploadBlob') {
        final bytes = await req.fold<List<int>>([], (b, c) => b..addAll(c));
        final cid =
            'bafkrei${String.fromCharCode(98 + (uploads++ % 20))}${'a' * 51}';
        blobs[cid] = bytes.length;
        return out(200, {
          'blob': {
            r'$type': 'blob',
            'ref': {r'$link': cid},
            'mimeType': req.headers.contentType?.mimeType,
            'size': bytes.length,
          },
        });
      }
      final body = jsonDecode(await utf8.decoder.bind(req).join()) as Json;
      log.add(body);
      final key = body['rkey'] as String, existing = records[key];
      if (path == '/xrpc/com.atproto.repo.deleteRecord') {
        records.remove(key);
        res.statusCode = 200; // the reference PDS answers an empty body
        return;
      }
      if (path.endsWith('createRecord') && existing != null) {
        return out(400, {'error': 'RecordAlreadyExists'});
      }
      if (path.endsWith('putRecord') &&
          existing?['cid'] != body['swapRecord']) {
        return out(400, {'error': 'InvalidSwap'});
      }
      records[key] = {
        'value': body['record'] as Json,
        'cid': 'bafyrei${(writes++).toRadixString(16).padLeft(52, 'a')}',
      };
      out(200, {
        'uri': 'at://did:plc:dev/${body['collection']}/$key',
        'cid': records[key]!['cid'],
      });
    } finally {
      await res.close();
    }
  });
  return (server, log);
}

void main() {
  final icon = HubImage(List.filled(64, 7));
  final listing = GameListing(
    name: 'Rocket League of Zombies',
    tagline: 'Two-minute matches.',
    description: 'Build a rocket, raid a graveyard.',
    playUrl: Uri.parse('https://play.example/rocket'),
    spectateUrl: Uri.parse('https://play.example/rocket/watch'),
    icon: icon,
    screenshots: [HubImage(List.filled(32, 1), mimeType: 'image/webp')],
    tags: const ['action', '2v2'],
    players: (min: 2, max: 4),
    version: '1.0.0',
    updatedAt: DateTime.utc(2026, 12, 3, 9),
  );

  test('a listing round-trips through its record', () {
    final record = listing.toRecord(
      icon: icon.descriptor('bafkrei${'a' * 52}'),
      screenshots: [listing.screenshots.first.descriptor('bafkrei${'b' * 52}')],
    );
    expect(record[r'$type'], catalogCollection);
    expect(record['players'], {'min': 2, 'max': 4});
    final read = GameListing.fromRecord(record);
    expect(read.name, listing.name);
    expect(read.iconCid, 'bafkrei${'a' * 52}');
    expect(read.screenshots.single['mimeType'], 'image/webp');
    expect(read.players, (min: 2, max: 4));
    expect(read.playUrl, listing.playUrl);
    expect(read.toRecord(), record);
  });

  test('what does not fit the lexicon is refused', () {
    final bad = listing.toRecord()..['playUrl'] = 'ftp://x';
    expect(() => GameListing.fromRecord(bad), throwsFormatException);
    expect(
      () => GameListing.fromRecord({
        ...listing.toRecord(),
        'tags': List.filled(9, 'x'),
      }),
      throwsFormatException,
    );
    expect(
      () => GameListing.fromRecord({
        ...listing.toRecord(),
        'icon': {
          r'$type': 'blob',
          'ref': {'\$link': 'nope'},
          'mimeType': 'image/png',
          'size': 4,
        },
      }),
      throwsFormatException,
    );
    expect(
      () => GameListing.fromRecord({
        ...listing.toRecord(),
        'players': {'min': 4, 'max': 2},
      }),
      throwsFormatException,
    );
    expect(
      () =>
          GameListing.fromRecord({...listing.toRecord()}..[r'$type'] = 'x.y.z'),
      throwsFormatException,
    );
  });

  test('record keys are sortable TIDs', () {
    final keys = [
      for (final day in [1, 2, 3])
        tid(now: DateTime.utc(2026, 1, day), random: Random(day)),
    ];
    expect(
      keys,
      everyElement(
        matches(RegExp(r'^[234567abcdefghijklmnopqrstuvwxyz]{13}$')),
      ),
    );
    expect(keys, orderedEquals([...keys]..sort()));
    expect(isTid(keys.first), isTrue);
    expect(isTid('self'), isFalse);
    final activity = ActivityEvent(
      gameUri: 'at://did:plc:dev/$catalogCollection/${keys.first}',
      gameCid: 'bafyreicid',
      kind: 'result',
      title: 'Ada beat Grace in two',
      at: DateTime.utc(2026, 12, 3, 10),
      players: const ['did:plc:ada', 'did:plc:grace'],
    ).toRecord();
    expect(activity[r'$type'], activityCollection);
    expect((activity['game'] as Json)['uri'], contains(catalogCollection));
  });

  group('HubPublisher', () {
    late HttpServer pds;
    late HubPublisher publisher;
    late HubCredentials dev;
    late List<Json> log;
    setUp(() async {
      final fixture = await _pds();
      pds = fixture.$1;
      log = fixture.$2;
      publisher = HubPublisher();
      dev = HubCredentials(
        did: 'did:plc:dev',
        pdsUrl: Uri.parse('http://127.0.0.1:${pds.port}'),
        accessToken: 'good',
      );
    });
    tearDown(() async {
      publisher.close();
      await pds.close(force: true);
    });

    test(
      'publish uploads every image and creates the record in one call',
      () async {
        final published = await publisher.publish(dev, listing);
        expect(published.created, isTrue);
        expect(
          published.uri,
          'at://did:plc:dev/$catalogCollection/${published.rkey}',
        );
        expect(isTid(published.rkey), isTrue);
        final write = log.single;
        expect(
          write.containsKey('swapRecord'),
          isFalse,
          reason: 'create-only the first time',
        );
        final record = write['record'] as Json;
        expect((record['icon'] as Json)['mimeType'], 'image/png');
        expect(
          (record['screenshots'] as List).single['mimeType'],
          'image/webp',
        );
        expect(record['name'], listing.name);
        // Re-publishing at the same key replaces it in place.
        final again = await publisher.publish(
          dev,
          GameListing(
            name: 'Renamed',
            playUrl: listing.playUrl,
            updatedAt: listing.updatedAt,
          ),
          rkey: published.rkey,
        );
        expect(again.created, isFalse);
        expect(again.cid, isNot(published.cid));
        expect(log.last['swapRecord'], published.cid);
        // A stale expectation is a conflict; a refused token asks for a new one.
        await expectLater(
          publisher.publish(
            dev,
            listing,
            rkey: published.rkey,
            expectedCid: published.cid,
          ),
          throwsA(isA<HubConflict>()),
        );
        await expectLater(
          publisher.publish(
            HubCredentials(
              did: dev.did,
              pdsUrl: dev.pdsUrl,
              accessToken: 'stale',
            ),
            listing,
            rkey: published.rkey,
          ),
          throwsA(isA<HubAuthRequired>()),
        );
        // Unpublish deletes the record; the next publish creates again.
        await publisher.unpublish(dev, published.rkey);
        final fresh = await publisher.publish(
          dev,
          listing,
          rkey: published.rkey,
        );
        expect(fresh.created, isTrue);
        final event = await publisher.publishActivity(
          dev,
          ActivityEvent(
            gameUri: published.uri,
            gameCid: published.cid,
            kind: 'result',
            title: 'x',
            at: listing.updatedAt,
          ),
        );
        expect(event.uri, startsWith('at://did:plc:dev/$activityCollection/'));
      },
    );
  });

  test('HubDirectory reads what a node lists', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final game = {
      'did': 'did:plc:dev',
      'rkey': '3kzaaaaaaaaaaa',
      'uri': 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaaa',
      'cid': 'bafyreiabc',
      'record': listing.toRecord(),
      'iconUrl': 'http://pds/xrpc/com.atproto.sync.getBlob?did=x&cid=y',
      'playingNow': 3,
      'indexedAt': '2026-12-03T09:00:00.000Z',
    };
    server.listen((req) async {
      req.response.headers.contentType = ContentType.json;
      if (req.uri.path == '/v1/games') {
        req.response.write(
          jsonEncode({
            'items': [if (req.uri.queryParameters['cursor'] == null) game],
            'cursor': req.uri.queryParameters['cursor'] == null ? 'next' : null,
          }),
        );
      } else if (req.uri.pathSegments.join('/') ==
          'v1/games/did:plc:dev/3kzaaaaaaaaaaa') {
        req.response.write(jsonEncode({'game': game}));
      } else if (req.uri.path == '/v1/activity') {
        req.response.write(
          jsonEncode({
            'items': [
              {
                'at': '2026-12-03T09:00:00.000Z',
                'kind': 'publish',
                'title': 'Rocket League of Zombies published',
                'uri': game['uri'],
                'gameDid': 'did:plc:dev',
                'gameName': 'Rocket League of Zombies',
              },
            ],
          }),
        );
      } else {
        req.response.statusCode = 404;
        req.response.write('{"error":{"code":"not_found"}}');
      }
      await req.response.close();
    });
    addTearDown(() => server.close(force: true));
    final directory = HubDirectory(
      Uri.parse('http://127.0.0.1:${server.port}/anything'),
    );
    addTearDown(directory.close);
    final first = await directory.games(tag: 'action');
    expect(first.items.single.name, 'Rocket League of Zombies');
    expect(first.items.single.playingNow, 3);
    expect(first.items.single.tags, ['action', '2v2']);
    expect(first.hasMore, isTrue);
    expect((await directory.games(cursor: first.nextCursor)).items, isEmpty);
    expect(
      (await directory.game(
        'did:plc:dev',
        '3kzaaaaaaaaaaa',
      ))?.iconUrl.toString(),
      contains('getBlob'),
    );
    expect(await directory.game('did:plc:dev', 'goneaaaaaaaaaaa'), isNull);
    final feed = await directory.activity();
    expect(feed.items.single.kind, 'publish');
    expect(feed.items.single.gameName, 'Rocket League of Zombies');
  });
}
