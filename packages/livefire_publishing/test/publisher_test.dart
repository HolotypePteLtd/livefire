import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:test/test.dart';

void main() {
  test(
    'production grants and catalog CIDs guard promotion and withdrawal',
    () async {
      const did = 'did:web:studio.example.com', game = 'al5sejmco4lf3';
      final gateway = Uri.parse('https://games.example.com');
      final pds = Uri.parse('https://repo.example.com');
      final manifest = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'services': ['worker'],
        'worker': {
          'module': 'rules.wasm',
          'abi': 1,
          'operations': {
            'make': {
              'callers': ['guest'],
              'capabilities': ['match.create'],
            },
          },
        },
        'files': [
          for (final path in ['index.html', 'rules.wasm'])
            {
              'path': path,
              'blob': {
                r'$type': 'blob',
                'size': 8,
                'mimeType': 'application/octet-stream',
                'ref': {r'$link': fileCid(utf8.encode('example!'))},
              },
            },
        ],
      };
      final releaseCid = 'bafyrei${'a' * 52}',
          listingCid = 'bafyrei${'b' * 52}',
          newCid = 'bafyrei${'c' * 52}';
      final key = manifestKey(manifest, defaultAssetDid);
      final releaseUri = 'at://$did/$buildCollection/$key';
      final listingUri = 'at://$did/$catalogCollection/$game';
      final play = gameUrl(gateway, 'g', did, game).toString();
      var approved = false, writes = 0;
      Json? listing = {
        'uri': listingUri,
        'cid': listingCid,
        'value': {
          r'$type': catalogCollection,
          'name': 'My game',
          'playUrl': play,
          'description': 'Keep this field.',
        },
      };
      http.Response reply(Json data, {int status = 200}) => http.Response(
        jsonEncode(data),
        status,
        headers: {'content-type': 'application/json'},
      );
      final client = MockClient((request) async {
        if (request.url.path.endsWith('/readiness.json')) {
          return reply({
            'missing': [],
            'needsReferee': !approved,
            'release': releaseCid,
          });
        }
        expect(request.url.origin, pds.origin);
        if (request.method == 'GET') {
          if (request.url.queryParameters['collection'] == buildCollection) {
            expect(request.url.queryParameters['rkey'], key);
            return reply({
              'uri': releaseUri,
              'cid': releaseCid,
              'value': manifest,
            });
          }
          return listing == null
              ? reply({'error': 'RecordNotFound'}, status: 400)
              : reply(listing!);
        }
        writes++;
        final payload = object(jsonDecode(request.body));
        expect(payload['rkey'], game);
        expect(payload['swapRecord'], listing?['cid']);
        if (request.url.path.endsWith('putRecord')) {
          final value = object(payload['record']);
          expect(value['description'], 'Keep this field.');
          listing = {'uri': listingUri, 'cid': newCid, 'value': value};
          return reply({'uri': listingUri, 'cid': newCid});
        }
        expect(request.url.path.endsWith('deleteRecord'), isTrue);
        listing = null;
        return reply({});
      });
      addTearDown(client.close);
      final publisher = ReleasePublisher(
        ReleaseRepository(
          HubCredentials.delegated(did: did, pdsUrl: pds),
          client,
          client,
        ),
        gateway: gateway,
        publisherOrigin: gateway,
        assetDid: defaultAssetDid,
        client: client,
      );
      final draft = {
        'game': game,
        'release': key,
        'cid': releaseCid,
        'previous': listingCid,
      };
      await expectLater(
        publisher.promote(draft),
        throwsA(
          isA<PublishingException>().having(
            (error) => error.detail?['ref']['cid'],
            'blocked release',
            releaseCid,
          ),
        ),
      );
      expect(writes, 0);
      approved = true;
      expect((await publisher.promote(draft))['playUrl'], play);
      expect((await publisher.promote(draft))['cid'], newCid);
      expect(writes, 1);
      await expectLater(
        publisher.unpublish(game, listingCid),
        throwsA(isA<PublishingException>()),
      );
      expect(writes, 1);
      expect((await publisher.unpublish(game, newCid))['unpublished'], isTrue);
      expect(writes, 2);
    },
  );
}
