import 'dart:convert';
import 'dart:io';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_site/site.dart';
import 'package:test/test.dart';

void main() {
  group('livefire_site native Jaspr server', () {
    late HostDatabase db;
    late DocsCatalog docs;
    late Directory publicDir;
    late HostEnv env;
    late HostHandler handler;

    setUp(() {
      db = HostDatabase.memory();
      db.applyMigrations(Directory('migrations'));
      docs = DocsCatalog.load(Directory('content/docs'));
      publicDir = Directory('public');
      env = HostEnv(
        {
          'PUBLISHER_ORIGIN': 'https://publish.example.org',
          'ASSET_NODE_ORIGIN': 'https://node.example.org',
          'ASSET_PDS_ORIGIN': 'https://pds.example.org',
          'PUBLISHER_KEY': base64Url.encode(List<int>.filled(32, 7)),
        },
        database: db,
        transport: (req, {timeout = const Duration(seconds: 15), streamResponse = false}) async {
          if (req.url.path.startsWith('/v1/games')) {
            return jsonResponse({
              'items': [
                {
                  'uri': 'at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/dev.livefire.game.catalog/3kzaaaaaaaaaa',
                  'record': {
                    'name': 'Orbit Drift',
                    'tagline': 'Zero-G racer',
                    'playUrl': 'https://example-games.net/g/aaaaaaaaaaaaaaaaaaaaaaaa/3kzaaaaaaaaaa/',
                    'tags': ['arcade'],
                  },
                  'playingNow': 3,
                },
              ],
            }, 200);
          }
          return HostResponse(404);
        },
      );
      handler = createSiteHandler(env, docs: docs, publicDir: publicDir);
    });

    tearDown(() {
      env.close();
      db.close();
    });

    test('renders Jaspr home page with SSR directory cards', () async {
      final res = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/')),
      );
      expect(res.status, 200);
      final html = await res.readText();
      expect(html, contains('Play games'));
      expect(html, contains('Orbit Drift'));
      expect(html, contains('3 playing now'));
      expect(html, contains('https://example-games.net/g/aaaaaaaaaaaaaaaaaaaaaaaa/3kzaaaaaaaaaa/'));
    });

    test('renders Jaspr developers and docs pages and llms.txt', () async {
      final devs = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/developers/')),
      );
      expect(devs.status, 200);
      expect(await devs.readText(), contains('For developers'));

      final docsIndex = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/docs/')),
      );
      expect(docsIndex.status, 200);
      expect(await docsIndex.readText(), contains('docs-shell'));

      final selfHost = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/docs/self-hosting/')),
      );
      expect(selfHost.status, 200);
      expect(await selfHost.readText(), contains('node.json'));

      final llms = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/llms.txt')),
      );
      expect(llms.status, 200);
      expect(await llms.readText(), contains('# Livefire'));
    });

    test('agent handoff start -> callback -> one-time poll', () async {
      final state = 'state_token_1234567890abcdef';
      final start = await handler(
        HostRequest(
          'POST',
          Uri.parse('https://publish.example.org/api/agent-auth/start'),
          headers: {'content-type': 'application/json'},
          text: jsonEncode({'issuer': 'https://bsky.social', 'state': state}),
        ),
      );
      expect(start.status, 201);
      final pollToken = (jsonDecode(await start.readText()) as Map)['pollToken'] as String;

      final pending = await handler(
        HostRequest(
          'POST',
          Uri.parse('https://publish.example.org/api/agent-auth/poll'),
          headers: {'authorization': 'Bearer $pollToken'},
        ),
      );
      expect(pending.status, 202);

      final callback = await handler(
        HostRequest(
          'GET',
          Uri.parse(
            'https://publish.example.org/api/agent-auth/callback?state=$state&code=abc&iss=https%3A%2F%2Fbsky.social',
          ),
        ),
      );
      expect(callback.status, 200);

      final done = await handler(
        HostRequest(
          'POST',
          Uri.parse('https://publish.example.org/api/agent-auth/poll'),
          headers: {'authorization': 'Bearer $pollToken'},
        ),
      );
      expect(done.status, 200);
      expect((jsonDecode(await done.readText()) as Map)['code'], 'abc');

      final replay = await handler(
        HostRequest(
          'POST',
          Uri.parse('https://publish.example.org/api/agent-auth/poll'),
          headers: {'authorization': 'Bearer $pollToken'},
        ),
      );
      expect(replay.status, 410);
    });

    test('publisher session endpoint reports unauthenticated state', () async {
      final res = await handler(
        HostRequest('GET', Uri.parse('https://publish.example.org/api/publisher/session')),
      );
      expect(res.status, 200);
      final body = jsonDecode(await res.readText()) as Map<String, Object?>;
      expect(body['signedIn'], isFalse);
    });
  });
}
