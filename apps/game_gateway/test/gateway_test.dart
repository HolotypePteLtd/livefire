import 'dart:convert';
import 'dart:typed_data';

import 'package:livefire_game_gateway/game_gateway.dart';
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:test/test.dart';

const _publisher = 'did:plc:fixturepublisher22222222';
const _assetDid = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const _rkey = '3kzaaaaaaaaaa';
const _buildCid = 'bafyreibaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _listingCid = 'bafyreicaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

void main() {
  group('game_gateway native server', () {
    test('well-known capability document advertises configured services', () async {
      final db = HostDatabase.memory();
      addTearDown(db.close);
      final rooms = RoomStore(db.raw);
      final env = HostEnv({
        'ASSET_DID': _assetDid,
        'PUBLISHER_ORIGIN': 'https://publish.example.org',
      }, database: db);
      addTearDown(env.close);
      final handler = createGatewayHandler(env, rooms: rooms);
      final res = await handler(
        HostRequest('GET', Uri.parse('https://games.example.net/.well-known/livefire-hosting')),
      );
      expect(res.status, 200);
      final body = jsonDecode(await res.readText()) as Map<String, Object?>;
      expect(body['service'], 'livefire-game-gateway');
      expect(body['services'], contains('room-state'));
    });

    test('shared room state supports CAS versioning and 16 KiB limit', () async {
      final db = HostDatabase.memory();
      addTearDown(db.close);
      final rooms = RoomStore(db.raw);
      final roomId = 'g/$_publisher/$_rkey/${'a' * 64}';

      final initial = await roomRequest(
        HostRequest('GET', Uri.parse('https://games.example.net/room')),
        rooms,
        roomId,
      );
      expect(initial.status, 200);
      expect(jsonDecode(await initial.readText()), {'version': 0, 'state': null});

      final put1 = await roomRequest(
        HostRequest(
          'PUT',
          Uri.parse('https://games.example.net/room'),
          headers: {'content-type': 'application/json'},
          text: jsonEncode({'version': 0, 'state': {'move': 1}}),
        ),
        rooms,
        roomId,
      );
      expect(put1.status, 200);
      expect(jsonDecode(await put1.readText()), {
        'version': 1,
        'state': {'move': 1},
      });

      final stale = await roomRequest(
        HostRequest(
          'PUT',
          Uri.parse('https://games.example.net/room'),
          headers: {'content-type': 'application/json'},
          text: jsonEncode({'version': 0, 'state': {'move': 2}}),
        ),
        rooms,
        roomId,
      );
      expect(stale.status, 409);

      final huge = await roomRequest(
        HostRequest(
          'PUT',
          Uri.parse('https://games.example.net/room'),
          headers: {'content-type': 'application/json'},
          text: jsonEncode({'version': 1, 'state': 'x' * 16384}),
        ),
        rooms,
        roomId,
      );
      expect(huge.status, 413);
    });

    test('serves verified release shell, inventory, and files from PDS', () async {
      final htmlBytes = Uint8List.fromList(utf8.encode('<!doctype html><p>hi</p>'));
      final htmlCid = fileCid(htmlBytes);
      final buildValue = <String, Object?>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'files': [
          {
            'path': 'index.html',
            'blob': {
              r'$type': 'blob',
              'mimeType': 'text/html',
              'size': htmlBytes.length,
              'ref': {r'$link': htmlCid},
            },
          },
        ],
      };
      final releaseKey = manifestKey(buildValue, _assetDid);

      Future<HostResponse> transport(
        HostRequest req, {
        Duration timeout = const Duration(seconds: 15),
        bool streamResponse = false,
      }) async {
        if (req.url.toString() == 'https://plc.directory/$_publisher') {
          return jsonResponse({
            'id': _publisher,
            'service': [
              {
                'id': '#atproto_pds',
                'type': 'AtprotoPersonalDataServer',
                'serviceEndpoint': 'https://pds.example.org',
              },
            ],
          }, 200);
        }
        if (req.url.path == '/xrpc/com.atproto.repo.getRecord') {
          final col = req.url.queryParameters['collection'];
          if (col == catalogCollection) {
            return jsonResponse({
              'uri': 'at://$_publisher/$catalogCollection/$_rkey',
              'cid': _listingCid,
              'value': {
                r'$type': catalogCollection,
                'name': 'Fixture Game',
                'playUrl': 'https://games.example.net/g/${_publisher.substring(8)}/$_rkey/',
                'build': {
                  'uri': 'at://$_publisher/$buildCollection/$releaseKey',
                  'cid': _buildCid,
                },
              },
            }, 200);
          }
          if (col == buildCollection) {
            return jsonResponse({
              'uri': 'at://$_publisher/$buildCollection/$releaseKey',
              'cid': _buildCid,
              'value': buildValue,
            }, 200);
          }
        }
        if (req.url.path == '/xrpc/com.atproto.sync.getBlob' &&
            req.url.queryParameters['cid'] == htmlCid) {
          return HostResponse(200, bytes: htmlBytes);
        }
        return HostResponse(404);
      }

      final db = HostDatabase.memory();
      addTearDown(db.close);
      final archive = ReleaseArchive(db.raw);
      final env = HostEnv(
        {'ASSET_DID': _assetDid, 'PUBLISHER_ORIGIN': 'https://publish.example.org'},
        database: db,
        transport: transport,
      );
      final handler = createGatewayHandler(env, archive: archive);

      final shell = await handler(
        HostRequest(
          'GET',
          Uri.parse('https://games.example.net/g/${_publisher.substring(8)}/$_rkey/'),
        ),
      );
      expect(shell.status, 200);
      final shellHtml = await shell.readText();
      expect(shellHtml, contains('sandbox="allow-scripts allow-pointer-lock allow-downloads"'));
      expect(shellHtml, isNot(contains('allow-same-origin')));

      final file = await handler(
        HostRequest(
          'GET',
          Uri.parse('https://games.example.net/b/${_publisher.substring(8)}/$releaseKey/files/index.html'),
        ),
      );
      expect(file.status, 200);
      expect(await file.readText(), '<!doctype html><p>hi</p>');
    });

    test('DID discovery refuses redirected identities', () async {
      await expectLater(
        () => publisherPds(
          _publisher,
          (req, {timeout = const Duration(seconds: 15), streamResponse = false}) async =>
              HostResponse(302, headers: {'location': 'https://evil.example.com'}),
        ),
        throwsA(isA<StateError>()),
      );
    });

    test('ReleaseArchive retains, replays, and removes releases', () async {
      final db = HostDatabase.memory();
      addTearDown(db.close);
      final archive = ReleaseArchive(db.raw);
      final bytes = Uint8List.fromList(utf8.encode('hello'));
      final cid = fileCid(bytes);
      final manifest = <String, Object?>{
        'cid': _buildCid,
        'files': [
          {
            'path': 'index.html',
            'blob': {
              r'$type': 'blob',
              'size': bytes.length,
              'ref': {r'$link': cid},
            },
          },
        ],
      };
      await archive.save('g/$_publisher/$_rkey', 'a' * 32, {'cid': _buildCid, 'value': manifest}, ([path]) async {
        return path == null ? manifest : bytes;
      });
      expect(archive.get('g/$_publisher/$_rkey', 'a' * 32), isNotNull);
      expect(archive.bytes('g/$_publisher/$_rkey', 'a' * 32, cid), bytes);
      archive.remove('g/$_publisher/$_rkey', 'a' * 32);
      expect(archive.get('g/$_publisher/$_rkey', 'a' * 32), isNull);
    });
  });
}
