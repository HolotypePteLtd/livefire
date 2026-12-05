import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'harness.dart';

const _origin = 'https://livefire.pages.dev';
const _studio = 'did:web:studio.example.com';
const _pds = 'https://repo.example.com';
const _catalog = 'sg.com.holotype.game.catalog';
const _key = 'al5sejmco4lf3';
final _cid = 'bafyrei${'a' * 52}';

Future<void> siteChecks() async {
  final directory = (await node.load(
    'apps/site/build/directory.mjs',
  )).get('default');
  final pages = await node.load('apps/site/build/pages.mjs');
  Future<String> render(
    String url,
    web.Response Function(web.URL) fetch,
  ) async => (await directory.call([web.URL(url), fetch.toJS]).settle).text;

  check(
    'directory uses the tag and cursor and links to the next page',
    () async {
      final html = await render('https://site.test/?tag=co-op&cursor=first', (
        api,
      ) {
        equal(api.origin, 'https://site.test');
        equal(api.pathname, '/api/games');
        equal(api.searchParams.get('tag'), 'co-op');
        equal(api.searchParams.get('cursor'), 'first');
        return json({
          'items': [
            {
              'record': {
                'name': 'Fish & Chips',
                'playUrl': 'https://game.test/',
                'tags': ['co-op'],
              },
            },
          ],
          'cursor': 'next',
        });
      });
      matches(html, 'Play Fish &amp; Chips');
      matches(html, 'href="/?tag=co-op&amp;cursor=next"');
    },
  );

  check(
    'only web links and escaped catalog text reach the storefront',
    () async {
      final html = await render(
        'https://site.test/',
        (_) => json({
          'items': [
            {
              'record': {'name': 'Hidden game', 'playUrl': 'file:///draft'},
            },
            {
              'record': {
                'name': '<demo>',
                'playUrl': 'https://game.test/',
                'spectateUrl': 'data:text/plain,no',
              },
            },
          ],
        }),
      );
      matches(html, 'Play &lt;demo&gt;');
      excludes(html, RegExp('Hidden game|data:text|<demo>'));
    },
  );

  check(
    'an empty catalog and an unavailable catalog have distinct states',
    () async {
      const url = 'https://site.test/?tag=puzzle';
      matches(
        await render(url, (_) => json({'items': []})),
        'no published games with this tag',
      );
      final failed = await render(url, (_) => status(503));
      matches(failed, 'temporarily unavailable');
      matches(failed, 'href="/?tag=puzzle"');
    },
  );

  check('discovery, tags, updates and removal use the publisher PDS', () async {
    final db = _database();
    try {
      final listing = {
        'uri': 'at://$_studio/$_catalog/$_key',
        'cid': _cid,
        'value': {
          r'$type': _catalog,
          'name': 'Test release',
          'tags': ['Racing'],
          'playUrl': 'https://games.example.com/play',
        },
      };
      var listed = true;
      node.mockFetch((url, _) {
        if (url.hostname == 'studio.example.com')
          return json(didDocument(_studio, _pds));
        if (url.origin == _pds) {
          equal(url.searchParams.get('repo'), _studio);
          return listed
              ? json(listing)
              : json({'error': 'RecordNotFound'}, 400);
        }
        if (url.hostname == 'node.example.com') return json({'items': []});
        throw StateError('Unknown URL: ${url.href}');
      });
      Future<web.Response> sync() =>
          _invoke(pages, 'syncGame', [db.d1, _studio, _key]);
      Future<web.Response> page(String query) => _invoke(
        pages,
        'directoryPage',
        [db.d1, web.URLSearchParams(query.toJS)],
      );
      equal((await sync()).status, 200);
      equal((await sync()).status, 200);
      equal(
        ((await (await page('tag=racing')).fields())['items'] as List).length,
        1,
      );
      (listing['value'] as Map)['name'] = 'Revised';
      final details = await _invoke(pages, 'gameDetail', [
        db.d1,
        _studio,
        _key,
      ]);
      equal((await details.fields())['game']['name'], 'Revised');
      listed = false;
      same((await (await page('')).fields())['items'], []);
      equal((await sync()).status, 404);
      equal(
        db
            .prepare('SELECT COUNT(*) n FROM external_games')
            .get()
            .object
            .get('n')
            .integer,
        0,
      );
    } finally {
      db.close();
    }
  });

  check(
    'verified provider logins, explicit linking and hosted PDS session',
    () async {
      final db = _database();
      try {
        await _publisherAuth(pages, db);
      } finally {
        db.close();
      }
    },
  );

  check(
    'only the registering harness can collect its provider response',
    () async {
      final db = Database()
        ..exec(node.readRepo('apps/site/migrations/0004_agent_handoffs.sql'));
      try {
        await _agentHandoff(pages, db);
      } finally {
        db.close();
      }
    },
  );
}

Database _database() => Database()
  ..exec(node.readRepo('apps/site/migrations/0001_publishers.sql'))
  ..exec(node.readRepo('apps/site/migrations/0002_directory_revision.sql'));

Future<web.Response> _invoke(
  JSObject pages,
  String method,
  List<Object?> args,
) async => (await pages.invoke(method, args).settle) as web.Response;

Future<void> _agentHandoff(JSObject pages, Database db) async {
  const issuer = 'https://pds.example';
  const base = 'https://livefire.example/api/agent-auth/';
  const state = 'abcdefghijk1234567890AB';
  final binding = db.d1;
  Future<web.Response> call(
    String path,
    String method, {
    Map<String, String> headers = const {},
    Object? body,
  }) => _invoke(pages, 'handleHandoff', [
    request('$base$path', method: method, headers: headers, body: body),
    path.split('?').first,
    binding,
  ]);
  Future<web.Response> register() {
    final body = {'state': state, 'issuer': issuer};
    return call(
      'start',
      'POST',
      headers: {'Content-Length': '${jsonEncode(body).length}'},
      body: body,
    );
  }

  Future<web.Response> poll(String token) =>
      call('poll', 'POST', headers: {'Authorization': 'Bearer $token'});
  Future<web.Response> callback(Map<String, String> params) => call(
    'callback?${Uri(queryParameters: {'state': state, ...params}).query}',
    'GET',
  );

  final first = await register();
  equal(first.status, 201);
  final token = (await first.fields())['pollToken'] as String;
  equal((await register()).status, 409);
  equal((await poll('a' * 64)).status, 410);
  equal((await poll(token)).status, 202);
  equal(
    (await callback({
      'iss': 'https://other.example',
      'code': 'invalid',
    })).status,
    400,
  );
  final done = await callback({'iss': issuer, 'code': 'fixture'});
  equal(done.status, 200);
  equal(done.headers.get('Referrer-Policy'), 'no-referrer');
  equal((await callback({'iss': issuer, 'code': 'replaced'})).status, 400);
  same(await (await poll(token)).fields(), {
    'state': state,
    'iss': issuer,
    'code': 'fixture',
  });
  equal((await poll(token)).status, 410);
  final denyToken = (await (await register()).fields())['pollToken'] as String;
  equal((await callback({'error': 'access_denied'})).status, 200);
  same(await (await poll(denyToken)).fields(), {
    'state': state,
    'error': 'access_denied',
  });
  final oldToken = (await (await register()).fields())['pollToken'] as String;
  db.exec('UPDATE agent_handoffs SET expires=0');
  equal((await callback({'iss': issuer, 'code': 'late'})).status, 400);
  equal((await poll(oldToken)).status, 410);
}

Future<void> _publisherAuth(JSObject pages, Database db) async {
  final jar = <String, String>{};
  final env = <String, Object?>{
    'PUBLISHERS': db.d1,
    'ASSET_NODE_ORIGIN': 'https://node.example.com',
    'ASSET_PDS_ORIGIN': 'https://pds.example.com',
  };
  Future<web.Response> api(
    String action, [
    Map<String, Object?>? body,
    String path = '',
  ]) async {
    final req = request(
      '$_origin/api/publisher/$action$path',
      method: body == null ? 'GET' : 'POST',
      headers: {
        'cookie': jar.entries.map((e) => '${e.key}=${e.value}').join('; '),
        if (body != null) ...{
          'Origin': _origin,
          'Content-Type': 'application/json',
        },
      },
      body: body,
    );
    final result = await _invoke(pages, 'handleAuth', [req, env, action]);
    for (final field in result.headers.getSetCookie().toDart) {
      final pair = field.toDart.split(';').first.split('=');
      jar[pair.first] = pair[1];
    }
    return result;
  }

  same((await (await api('session')).fields())['providers'], []);
  env.addAll({
    'PUBLISHER_KEY': base64UrlEncode(List.filled(32, 7)).replaceAll('=', ''),
    for (final key in [
      'GOOGLE_CLIENT_ID',
      'GOOGLE_CLIENT_SECRET',
      'GITHUB_CLIENT_ID',
      'GITHUB_CLIENT_SECRET',
      'PUBLISHER_EMAIL_FROM',
      'RESEND_API_KEY',
    ])
      key: 'fixture',
  });
  String? emailCode;
  late web.CryptoKey publicKey;
  const owner = 'did:plc:abcdefghijklmnopqrstuvwx';
  const session = {
    'did': owner,
    'handle': 'studio.pds.example.com',
    'pdsUrl': 'https://pds.example.com',
    'accessJwt': 'fixture',
  };
  node.mockFetch((url, init) async {
    if (url.hostname == 'api.resend.com') {
      emailCode = RegExp(
        '[0-9]{8}',
      ).firstMatch(inputJson(init)['text'] as String)![0];
      return json({'id': 'fixture'});
    }
    if (url.pathname.endsWith('/access_token') || url.pathname == '/token') {
      final form = init.get('body') as web.URLSearchParams;
      expect(form.get('code_verifier')?.isNotEmpty ?? false);
      return json({'access_token': 'fixture'});
    }
    if (url.hostname == 'api.github.com') return json({'id': 823});
    if (url.hostname == 'openidconnect.googleapis.com')
      return json({'sub': 'google-one'});
    if (url.pathname == '/ident/device-account') {
      publicKey = await importSigningKey(
        inputJson(init)['rotationPubJwk'] as Map,
      );
      return json(session);
    }
    if (url.pathname == '/ident/nonce') return json({'nonce': 'once'});
    if (url.pathname == '/ident/recover') {
      final assertion = inputJson(init)['assertion'] as String;
      equal(decodedJwtPart(assertion.split('.')[1])['iss'], owner);
      expect(await verifySignature(publicKey, assertion));
      return json(session);
    }
    throw StateError('Unknown URL: ${url.href}');
  });

  Future<void> oauth(String provider, {bool link = false}) async {
    final dest = Uri.parse(
      (await (await api('start', {
            'provider': provider,
            'link': link,
          })).fields())['url']
          as String,
    );
    equal(dest.queryParameters['code_challenge_method'], 'S256');
    final callback = await api(
      'callback',
      null,
      '?code=sample&state=${dest.queryParameters['state']}',
    );
    equal(callback.headers.get('location'), '/publish/');
  }

  await oauth('github');
  equal(
    (await (await api('repository', {'handle': 'studio'})).fields())['did'],
    owner,
  );
  await oauth('google', link: true);
  await api('email', {'email': 'studio@example.com', 'link': true});
  Future<web.Response> verify(String code) =>
      api('verify', {'email': 'studio@example.com', 'code': code});
  equal((await verify('wrong')).status, 401);
  equal((await verify(emailCode!)).status, 200);
  equal((await verify(emailCode!)).status, 400);
  await api('preference', {'did': _studio});
  await api('logout', {});
  equal((await api('repository', {})).status, 401);
  await oauth('google');
  equal((await (await api('session')).fields())['preferredDid'], _studio);
  equal((await (await api('repository', {})).fields())['did'], owner);
  equal(
    db
        .prepare('SELECT COUNT(*) n FROM publisher_accounts')
        .get()
        .object
        .get('n')
        .integer,
    1,
  );
}
