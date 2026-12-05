// The games hub on the node: the firehose decoder, the directory index over
// commits, its HTTP surface, and rooms tagged with a game.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:livefire_server/livefire_server.dart';
import 'package:multiformats/multiformats.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

typedef Json = Map<String, dynamic>;

/// The relay template's config (control_plane_api.md → relay).
Json relayJson({int capacity = 8}) => {
  'version': 1,
  'template': 'relay',
  'capacity': capacity,
  'maxRows': 64,
  'totalBytes': 32768,
  'playerKeys': {
    'pose': {'maxBytes': 256, 'publishesPerSecond': 10},
  },
  'roomKeys': {
    'phase': {'maxBytes': 64, 'publishesPerSecond': 1},
  },
};

// ---- firehose frames -------------------------------------------------------

/// A `#commit` frame as a PDS sends it: header map, message, blocks.
Uint8List commitFrame({
  required int seq,
  required String repo,
  required List<Json> ops,
  Map<String, Json> blocks = const {},
  String time = '2026-12-03T10:00:00.000Z',
}) {
  // A CAR v1 file: varint-prefixed header, then varint(cid + block) entries.
  final blockBytes = BytesBuilder();
  final commitCid = _recordCid({'roots': 'placeholder'});
  final carHeader = dagCborEncode({
    'roots': [
      {r'$link': commitCid},
    ],
    'version': 1,
  });
  blockBytes.add(_varint(carHeader.length));
  blockBytes.add(carHeader);
  for (final entry in blocks.entries) {
    // Raw CID bytes (the multibase prefix CID.bytes carries is not used).
    final all = CID.parse(entry.key).bytes;
    final cidBytes = all.first == 0 ? all.sublist(1) : all;
    final body = dagCborEncode(entry.value);
    blockBytes.add(_varint(cidBytes.length + body.length));
    blockBytes.add(cidBytes);
    blockBytes.add(body);
  }
  final message = dagCborEncode({
    'ops': ops,
    'seq': seq,
    'repo': repo,
    'time': time,
    'blobs': <String>[],
    'blocks': blockBytes.takeBytes(),
    'prev': null,
    'commit': 'bafyreicommit',
  });
  final header = dagCborEncode({'t': '#commit', 'op': 1});
  return Uint8List.fromList([...header, ...message]);
}

List<int> _varint(int value) {
  final out = <int>[];
  var rest = value;
  while (true) {
    final byte = rest & 0x7f;
    rest >>= 7;
    if (rest == 0) {
      out.add(byte);
      return out;
    }
    out.add(byte | 0x80);
  }
}

String _recordCid(Json value) =>
    CID.createFromBytes(dagCborEncode(value), Multicodec.dagCbor).toString();

Json listing(String name, {List<String> tags = const []}) => {
  r'$type': catalogCollection,
  'name': name,
  'tagline': '$name, in two minutes.',
  'playUrl': 'https://play.example/${name.toLowerCase()}',
  if (tags.isNotEmpty) 'tags': tags,
  'updatedAt': '2026-12-03T09:00:00.000Z',
};

class RecordingSink implements FirehoseSink {
  final commits = <FirehoseCommit>[];
  int? saved;
  @override
  Future<void> onCommit(FirehoseCommit commit) async => commits.add(commit);
  @override
  int? cursor() => saved;
  @override
  Future<void> saveCursor(int seq) async => saved = seq;
}

void main() {
  group('DAG-CBOR', () {
    test('decodes what the SDK encoder writes', () {
      final cid = CID.createFromBytes(utf8.encode('x'), Multicodec.dagCbor);
      final value = <String, dynamic>{
        'text': 'héllo',
        'uint': 123456789012,
        'neg': -42,
        'list': [
          1,
          true,
          null,
          'a',
          [2, 3],
        ],
        'link': {'/': cid.toString()},
        'nested': {r'$type': 'x.y.z', 'n': 0},
      };
      final decoded = dagCborDecode(dagCborEncode(value));
      expect(decoded, {
        'text': 'héllo',
        'uint': 123456789012,
        'neg': -42,
        'list': [
          1,
          true,
          null,
          'a',
          [2, 3],
        ],
        'link': {'/': cid.toString()},
        'nested': {r'$type': 'x.y.z', 'n': 0},
      });
      expect(
        () => dagCborDecode(Uint8List.fromList([0x1f, 0x1f, 0xff])),
        throwsFormatException,
      );
      expect(
        () => dagCborDecode(Uint8List.fromList([0x18])),
        throwsFormatException,
      );
    });
  });

  group('FirehoseConsumer', () {
    test('delivers decoded commits and keeps the cursor', () async {
      final record = listing('Rocket League of Zombies', tags: ['action']);
      final cid = _recordCid(record);
      final frame = commitFrame(
        seq: 7,
        repo: 'did:plc:dev',
        ops: [
          {
            'action': 'create',
            'path': '$catalogCollection/3kzaaaaaaaaaa',
            'cid': {r'$link': cid}, // the wire carries a CID as a tag-42 link
          },
          {'action': 'delete', 'path': '$catalogCollection/3kzbbbbbbbbbb'},
          {'action': 'create', 'path': 'app.bsky.feed.post/3kzother'},
        ],
        blocks: {cid: record},
      );
      final noise = dagCborEncode({
        't': '#identity',
        'op': 1,
        'did': 'did:plc:dev',
        'seq': 6,
        'time': '2026-12-03T10:00:00.000Z',
      });
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final sockets = <WebSocket>[];
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        expect(request.uri.queryParameters['cursor'], '3');
        socket.add(dagCborEncode({'t': '!info', 'op': 1, 'message': 'hello'}));
        socket.add(noise);
        socket.add(frame);
      });
      final sink = RecordingSink()..saved = 3;
      final consumer = FirehoseConsumer(
        endpoint: Uri.parse(
          'http://127.0.0.1:${server.port}/xrpc/com.atproto.sync.subscribeRepos',
        ).replace(scheme: 'ws'),
        sink: sink,
      );
      consumer.start();
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (sink.commits.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await consumer.stop();
      for (final socket in sockets) {
        await socket.close();
      }
      final commit = sink.commits.single;
      expect(commit.seq, 7);
      expect(commit.repo, 'did:plc:dev');
      expect(commit.ops, hasLength(3), reason: 'every op with action and path');
      final create = commit.ops.first;
      expect(create.collection, catalogCollection);
      expect(create.rkey, '3kzaaaaaaaaaa');
      expect(create.record?['name'], 'Rocket League of Zombies');
      expect(commit.ops[1].action, 'delete');
      expect(commit.ops[1].record, isNull);
      expect(commit.ops[2].collection, 'app.bsky.feed.post');
      expect(sink.saved, 7);
      expect(consumer.delivered, 1);
    });
  });

  group('GameDirectory', () {
    late Database db;
    late GameDirectory directory;
    final now = DateTime.utc(2026, 12, 3, 12);
    setUp(() {
      db = sqlite3.openInMemory();
      directory = GameDirectory(db, source: 'http://pds.test', now: () => now);
    });
    tearDown(() => db.dispose());

    Future<void> apply(
      int seq,
      List<Json> ops, {
      Map<String, Json> blocks = const {},
      String repo = 'did:plc:dev',
    }) => directory.onCommit(
      FirehoseCommit(
        seq: seq,
        repo: repo,
        time: now,
        ops: [
          for (final op in ops)
            FirehoseOp(
              action: op['action'],
              path: op['path'],
              cid: op['cid'],
              record: op['record'] ?? blocks[op['cid']],
            ),
        ],
      ),
    );

    test(
      'catalog records are mirrored, tagged, updated in place and tombstoned',
      () async {
        final first = listing(
          'Rocket League of Zombies',
          tags: ['action', '2v2'],
        );
        final firstCid = _recordCid(first);
        await apply(
          1,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': firstCid,
            },
          ],
          blocks: {firstCid: first},
        );
        var page = directory.games();
        expect(page.games.single.name, 'Rocket League of Zombies');
        expect(page.games.single.source, 'http://pds.test');
        expect(page.games.single.toJson()['iconUrl'], isNull);
        expect(directory.game('did:plc:dev', '3kzaaaaaaaaaa')?.cid, firstCid);
        expect(directory.games(tag: '2v2').games, hasLength(1));
        expect(directory.games(tag: 'coop').games, isEmpty);

        // A second game by another developer; pages of one; newest first.
        final second = listing('Harbour Lights Chess', tags: ['chess']);
        final secondCid = _recordCid(second);
        await apply(
          2,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzcccccccccc',
              'cid': secondCid,
            },
          ],
          blocks: {secondCid: second},
          repo: 'did:plc:other',
        );
        page = directory.games(limit: 1);
        expect(page.games.single.name, 'Harbour Lights Chess');
        expect(page.cursor, isNotNull);
        final next = directory.games(limit: 1, cursor: page.cursor);
        expect(next.games.single.name, 'Rocket League of Zombies');
        expect(next.cursor, isNull);

        // An icon blob appears as a URL on the record's PDS.
        final withIcon = {
          ...first,
          'name': 'Rocket League of Zombies',
          'icon': {
            r'$type': 'blob',
            'ref': {r'$link': 'bafkrei${'a' * 52}'},
            'mimeType': 'image/png',
            'size': 1234,
          },
        };
        final withIconCid = _recordCid(withIcon);
        await apply(
          3,
          [
            {
              'action': 'update',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': withIconCid,
            },
          ],
          blocks: {withIconCid: withIcon},
        );
        final updated = directory.game('did:plc:dev', '3kzaaaaaaaaaa')!;
        expect(updated.cid, withIconCid);
        expect(
          updated.toJson()['iconUrl'],
          'http://pds.test/xrpc/com.atproto.sync.getBlob?did=did%3Aplc%3Adev&cid=bafkrei${'a' * 52}',
        );
        expect(
          directory.counts().listed,
          2,
          reason: 'updated in place, not a second row',
        );

        // Deleting the record tombstones it; re-publishing revives it.
        await apply(4, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        expect(directory.game('did:plc:dev', '3kzaaaaaaaaaa'), isNull);
        expect(directory.tombstoned('did:plc:dev', '3kzaaaaaaaaaa'), isTrue);
        expect(directory.games().games.map((g) => g.name), [
          'Harbour Lights Chess',
        ]);
        expect(directory.counts(), (listed: 1, gone: 1, activity: 4));
        await apply(
          5,
          [
            {
              'action': 'create',
              'path': '$catalogCollection/3kzaaaaaaaaaa',
              'cid': firstCid,
            },
          ],
          blocks: {firstCid: first},
        );
        expect(
          directory.game('did:plc:dev', '3kzaaaaaaaaaa')?.name,
          'Rocket League of Zombies',
        );
        expect(directory.tombstoned('did:plc:dev', '3kzaaaaaaaaaa'), isFalse);
        // A second delete of a gone game is a no-op (no second activity row).
        await apply(6, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        await apply(6, [
          {'action': 'delete', 'path': '$catalogCollection/3kzaaaaaaaaaa'},
        ]);
        // (the first of the two seq-6 deletes unpublishes the revived row;
        // the second finds it gone and does nothing)
        expect(directory.counts(), (listed: 1, gone: 1, activity: 6));
      },
    );

    test('activity envelopes appear in the shared feed', () async {
      final gameUri = 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa';
      final event = ActivityEvent(
        gameUri: gameUri,
        gameCid: 'bafyreigame',
        kind: 'result',
        title: 'Ada beat Grace in two',
        detail: '34 moves',
        players: const ['did:plc:ada', 'did:plc:grace'],
        at: DateTime.utc(2026, 12, 3, 11),
      ).toRecord();
      final eventCid = _recordCid(event);
      await apply(
        1,
        [
          {
            'action': 'create',
            'path': '$activityCollection/3kzcevent0001',
            'cid': eventCid,
          },
        ],
        blocks: {eventCid: event},
        repo: 'did:plc:referee',
      );
      final feed = directory.activity();
      expect(feed.items.map((i) => i['kind']), ['activity']);
      expect(feed.items.last['title'], 'Ada beat Grace in two');
      expect(feed.items.last['players'], ['did:plc:ada', 'did:plc:grace']);
    });

    test('a record that does not fit the lexicon is never indexed', () async {
      final bad = {...listing('Broken'), 'playUrl': 'javascript:alert(1)'};
      final cid = _recordCid(bad);
      await apply(
        1,
        [
          {
            'action': 'create',
            'path': '$catalogCollection/3kzaaaaaaaaaa',
            'cid': cid,
          },
        ],
        blocks: {cid: bad},
      );
      expect(directory.games().games, isEmpty);
      expect(directory.counts().activity, 0);
    });

    test('the cursor is kept per source', () async {
      expect(directory.cursor(), isNull);
      await directory.saveCursor(42);
      expect(directory.cursor(), 42);
      expect(GameDirectory(db, source: 'http://other.test').cursor(), isNull);
    });
  });

  group('HubApi', () {
    late Database db;
    late GameDirectory directory;
    late RoomSupervisor supervisor;
    late HubApi api;
    late HttpServer server;
    setUp(() async {
      db = sqlite3.openInMemory();
      directory = GameDirectory(db, source: 'http://pds.test');
      supervisor = RoomSupervisor(factories: [RelayAuthorityFactory()]);
      api = HubApi(
        directory: directory,
        supervisor: supervisor,
        docsUrl: 'https://docs.test/games-hub/',
      );
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (!await api.handle(request)) {
          request.response.statusCode = 404;
          await request.response.close();
        }
      });
    });
    tearDown(() async {
      await server.close(force: true);
      await supervisor.close();
      db.dispose();
    });
    final record = listing('Rocket League of Zombies', tags: ['action']);
    Future<void> publish() async {
      final cid = _recordCid(record);
      await directory.onCommit(
        FirehoseCommit(
          seq: 1,
          repo: 'did:plc:dev',
          time: DateTime.utc(2026, 12, 3),
          ops: [
            FirehoseOp(
              action: 'create',
              path: '$catalogCollection/3kzaaaaaaaaaa',
              cid: cid,
              record: record,
            ),
          ],
        ),
      );
    }

    test('lists, details, tombstones, and serves the page', () async {
      final client = HttpClient();
      addTearDown(client.close);
      Future<(int, String, HttpHeaders)> get(String path) async {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}$path'),
        );
        final response = await request.close();
        return (
          response.statusCode,
          await utf8.decoder.bind(response).join(),
          response.headers,
        );
      }

      var (status, body, headers) = await get('/v1/games');
      expect(status, 200);
      expect(jsonDecode(body), {'items': []});
      expect(headers.value('access-control-allow-origin'), '*');
      await publish();
      supervisor.createRoom(
        template: 'relay',
        config: relayJson(),
        creatorToken: 'ct',
        game: 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa',
      );
      supervisor.createRoom(
        template: 'relay',
        config: relayJson(),
        creatorToken: 'ct',
      );
      (status, body, headers) = await get('/v1/games?tag=action&limit=1');
      final page = jsonDecode(body) as Json;
      expect(status, 200);
      final game = (page['items'] as List).single as Json;
      expect(game['uri'], 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa');
      expect(game['record']['name'], 'Rocket League of Zombies');
      expect(game['playingNow'], 0);
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kzaaaaaaaaaa',
      );
      expect(status, 200);
      expect((jsonDecode(body) as Json)['game']['did'], 'did:plc:dev');
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kynoooooooooo',
      );
      expect(status, 404);
      await directory.onCommit(
        FirehoseCommit(
          seq: 2,
          repo: 'did:plc:dev',
          time: DateTime.utc(2026, 12, 3),
          ops: [
            const FirehoseOp(
              action: 'delete',
              path: '$catalogCollection/3kzaaaaaaaaaa',
              cid: null,
              record: null,
            ),
          ],
        ),
      );
      (status, body, headers) = await get(
        '/v1/games/did:plc:dev/3kzaaaaaaaaaa',
      );
      expect(status, 404);
      expect(
        jsonDecode(body)['error']['message'],
        'This game was unpublished.',
      );
      (status, body, headers) = await get('/v1/activity');
      expect((jsonDecode(body) as Json)['items'].map((i) => i['kind']), [
        'unpublish',
        'publish',
      ]);
      (status, body, headers) = await get('/hub/');
      expect(status, 200);
      expect(body, contains('Publish your game'));
      expect(body, contains('https://docs.test/games-hub/'));
      expect(
        headers.value('content-security-policy'),
        contains("script-src 'self'"),
      );
      expect(body, isNot(contains('<script>')), reason: 'no inline script');
      (status, body, headers) = await get('/hub/app.js');
      expect(status, 200);
      expect(body, contains('/v1/games'));
      (status, body, headers) = await get('/v1/games/did:plc:dev/notatid');
      expect(status, 404);
      (status, body, headers) = await get('/v1/games/one');
      expect(status, 404);
    });
  });

  group('rooms tagged with a game', () {
    test(
      'a room carries its catalog URI; the control plane refuses others',
      () {
        final supervisor = RoomSupervisor(factories: [RelayAuthorityFactory()]);
        addTearDown(supervisor.close);
        final room = supervisor.createRoom(
          template: 'relay',
          config: relayJson(),
          creatorToken: 'ct',
          game: 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa',
        );
        expect(room.game, 'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa');
        expect(
          catalogUriPattern.hasMatch(
            'at://did:plc:dev/$catalogCollection/3kzaaaaaaaaaa',
          ),
          isTrue,
        );
        expect(
          catalogUriPattern.hasMatch('at://did:plc:dev/app.bsky.feed.post/3kz'),
          isFalse,
        );
        expect(catalogUriPattern.hasMatch('https://play.example'), isFalse);
      },
    );
  });
}
