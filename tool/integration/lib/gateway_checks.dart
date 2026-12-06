import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:web/web.dart' as web;

import 'harness.dart';

const _origin = 'https://games.example';
const _pds = 'https://pds.example.com';
const _publisher = 'did:web:studio.example.com';
const _alice = 'did:web:alice.example.com';
const _bob = 'did:web:bob.example.com';
const _scope = 'g/$_publisher/one';
const _tid = 'al5sejmco4lf3';
const _collection = 'sg.com.holotype.game.build';
const _catalog = 'sg.com.holotype.game.catalog';
const _releaseCid =
    'bafyreic3rhyxb4pi5blapt37o4s5iefcyoqpe7g6qiulbzdmrvt5rumzua';

Future<void> gatewayChecks() async {
  final worker = await node.load('apps/game_gateway/worker.mjs');
  final rules = await node.load('apps/game_gateway/build/release_rules.mjs');
  final runtime = (await node.load(
    'apps/game_gateway/build/gateway_runtime.mjs',
  )).get('default').object;

  check(
    'a room rejects stale or oversized writes and preserves the winning update',
    () async {
      final states = <String, JSAny?>{};
      final storage = JSObject();
      setMember(storage, 'get', ((String key) => states[key]).toJS);
      setMember(
        storage,
        'put',
        ((String key, JSAny? value) {
          states[key] = value;
        }).toJS,
      );
      setMember(
        storage,
        'transaction',
        ((JSFunction callback) => callback.callAsFunction(null, storage)).toJS,
      );
      JSObject open() => construct(worker.get('GameRoom').function, [
        {'storage': storage},
      ]);
      const url = '$_origin/room/test';
      var room = open();
      Future<web.Response> get() async =>
          (await room.invoke('fetch', [request(url)]).settle) as web.Response;
      Future<web.Response> put(int version, Object state) async =>
          (await room.invoke('fetch', [
                request(
                  url,
                  method: 'PUT',
                  headers: {'Content-Type': 'application/json'},
                  body: {'version': version, 'state': state},
                ),
              ]).settle)
              as web.Response;

      same(await (await get()).fields(), {'version': 0, 'state': null});
      equal((await put(0, {'move': 1})).status, 200);
      final stale = await put(0, {'move': 2});
      equal(stale.status, 409);
      same(await stale.fields(), {
        'version': 1,
        'state': {'move': 1},
      });
      equal((await put(1, 'x' * 16384)).status, 413);
      room = open();
      same(await (await get()).fields(), {
        'version': 1,
        'state': {'move': 1},
      });
    },
  );

  for (final did in ['did:plc:fixturepublisher22222222', _publisher]) {
    check('preview, release integrity and withdrawal for $did', () async {
      await _releaseCheck(worker.get('default').object, rules, did);
    });
  }

  check('DID discovery refuses redirected identities', () async {
    final identity = (await node.load(
      'apps/game_gateway/build/identity.mjs',
    )).get('default').object;
    var calls = 0;
    node.mockFetch((_, init) {
      calls++;
      equal(init.get('redirect').text, 'manual');
      return web.Response.redirect('https://elsewhere.example.com', 302);
    });
    await rejects(
      () => identity.invoke('publisherPds', [_publisher]).settle,
      'redirect',
    );
    equal(calls, 1);
  });

  check(
    'release actions change the build identity and pin their instructions',
    () async {
      final base = _manifest([
        _file('index.html', _rawCid('page'), 4),
        _file('design.txt', _rawCid('design'), 6),
      ]);
      for (final name in ['net.example.track', 'org.studio.model']) {
        final agent = {
          'label': 'Design',
          'collection': name,
          'instructions': 'design.txt',
          'blobTypes': ['image/png'],
        };
        different(
          await _key(rules, {...base, 'agent': agent}),
          await _key(rules, base),
        );
        await rejects(
          () => _key(rules, {
            ...base,
            'agent': {...agent, 'instructions': 'missing.txt'},
          }),
        );
        await rejects(
          () => _key(rules, {
            ...base,
            'agent': {
              ...agent,
              'blobTypes': ['*/*'],
            },
          }),
        );
      }
      await rejects(
        () => _key(rules, {
          ...base,
          'services': ['unknown-runtime'],
        }),
      );
    },
  );

  final operations = {
    for (final (name, caller) in [
      ('all', 'public'),
      ('play', 'player'),
      ('manage', 'publisher'),
      ('move', 'participant'),
      ('service', _bob),
      ('guest', 'guest'),
    ])
      name: {
        'callers': [caller],
        'capabilities': <String>[],
      },
  };
  final workerDescriptor = rules.invoke('workerDescriptor', [
    {'abi': 1, 'module': 'rules.wasm', 'operations': operations},
  ]);
  check(
    'worker checks the authenticated principal and pinned scope before loading Wasm',
    () async {
      await _invocation(runtime, workerDescriptor);
    },
  );

  check(
    'caller grants and code path are part of the release identity',
    () async {
      final descriptor = Map<String, Object?>.from(
        workerDescriptor.dartify() as Map,
      );
      final manifest = {
        ..._manifest([
          _file('rules.wasm', 'bafkrei${'a' * 52}', 10, 'application/wasm'),
          _file('index.html', 'bafkrei${'a' * 52}', 10, 'application/wasm'),
        ]),
        'services': ['worker'],
        'worker': descriptor,
      };
      final key = await _key(rules, manifest);
      different(
        await _key(rules, {
          ...manifest,
          'worker': {
            ...descriptor,
            'operations': {
              'play': {
                'callers': ['public'],
                'capabilities': [],
              },
            },
          },
        }),
        key,
      );
      await rejects(
        () => _key(rules, {
          ...manifest,
          'worker': {...descriptor, 'module': 'missing.wasm'},
        }),
      );
      await rejects(
        () => rules.invoke('workerDescriptor', [
          {
            ...descriptor,
            'operations': {
              'play': {'callers': [], 'capabilities': []},
            },
          },
        ]),
      );
    },
  );

  check(
    'public action delivery verifies the authoritative actor and exact operation grant',
    () async {
      await _delivery(runtime, rules);
    },
  );
}

Future<String> _key(JSObject rules, Map<String, Object?> manifest) async =>
    (await rules.invoke('manifestKey', [manifest]).settle).text;

Map<String, Object?> _manifest(List<Map<String, Object?>> files) => {
  r'$type': _collection,
  'entry': 'index.html',
  'files': files,
};

Map<String, Object?> _file(
  String name,
  String cid,
  int size, [
  String mime = 'text/html',
]) => {
  'path': name,
  'blob': {
    r'$type': 'blob',
    'ref': {r'$link': cid},
    'mimeType': mime,
    'size': size,
  },
};

// Independent raw CID calculation for the gateway's byte integrity check.
String _rawCid(String value) {
  final bits = [
    1,
    0x55,
    0x12,
    0x20,
    ...sha256.convert(utf8.encode(value)).bytes,
  ].map((byte) => byte.toRadixString(2).padLeft(8, '0')).join();
  const alphabet = 'abcdefghijklmnopqrstuvwxyz234567';
  return 'b${RegExp('.{1,5}').allMatches(bits).map((match) => alphabet[int.parse(match[0]!.padRight(5, '0'), radix: 2)]).join()}';
}

Future<void> _releaseCheck(JSObject gateway, JSObject rules, String did) async {
  const html = '<html>Play!</html>';
  final file = _file('index.html', _rawCid(html), html.length);
  final agent = {
    'label': 'Design an item',
    'instructions': 'guide.txt',
    'collection': did.startsWith('did:web:')
        ? 'org.studio.model'
        : 'net.fixture.track',
    'blobTypes': ['image/png'],
  };
  final manifest = {
    ..._manifest([
      file,
      {...file, 'path': 'guide.txt'},
    ]),
    'agent': agent,
  };
  final key = await _key(rules, manifest);
  final uri = 'at://$did/$_collection/$key';
  final preview = rules.invoke('gameURL', ['b', did, key, _origin]).text;
  final stable = rules.invoke('gameURL', ['g', did, _tid, _origin]).text;
  final env = {'GATEWAY': _origin, 'PDS_ORIGIN': _pds};
  var corrupt = false;
  var withdrawn = false;
  node.mockFetch((url, init) {
    if (url.hostname ==
        (did.startsWith('did:plc:') ? 'plc.directory' : 'studio.example.com')) {
      return json(didDocument(did, _pds));
    }
    equal(url.origin, _pds);
    equal(init.get('redirect').text, 'manual');
    if (url.pathname.endsWith('getBlob'))
      return response(corrupt ? 'x' * html.length : html);
    final collection = url.searchParams.get('collection');
    final rkey = url.searchParams.get('rkey');
    if (collection == _catalog && rkey == _tid && !withdrawn) {
      return json({
        'uri': 'at://$did/$_catalog/$_tid',
        'cid': _releaseCid,
        'value': {
          r'$type': _catalog,
          'build': {'uri': uri, 'cid': _releaseCid},
        },
      });
    }
    if (collection == _collection && rkey == key) {
      return json({'uri': uri, 'cid': _releaseCid, 'value': manifest});
    }
    return status(404);
  });

  Future<web.Response> serve(
    String url, [
    Map<String, String> headers = const {},
  ]) async =>
      (await gateway.invoke('fetch', [
            request(url, headers: headers),
            env,
          ]).settle)
          as web.Response;
  matches(await (await serve(stable)).textBody(), 'iframe');
  final guide = await (await serve('${stable}agent/instructions')).textBody();
  matches(guide, '${preview}files/guide.txt');
  matches(guide, '${preview}agent/oauth-client.json');
  final metadata = await (await serve(
    '${preview}agent/oauth-client.json',
  )).fields();
  equal(metadata['client_id'], '${preview}agent/oauth-client.json');
  same(metadata['redirect_uris'], ['$_origin/api/agent-auth/callback']);
  equal(
    metadata['scope'],
    'atproto repo:${agent['collection']}?action=create blob:image/png',
  );
  same(
    (await (await serve('${preview}release.json')).fields())['agent'],
    agent,
  );
  matches(await (await serve(stable)).textBody(), 'Copy instructions');
  final ready = await serve(preview);
  equal(ready.status, 200);
  matches(ready.headers.get('content-type')!, RegExp(r'^text/html'));
  matches(await ready.textBody(), 'sandbox="allow-scripts');
  equal(await (await serve('${preview}files/index.html')).textBody(), html);
  equal((await serve('${preview}absent.js')).status, 404);
  equal((await serve(preview, {'Service-Worker': 'script'})).status, 405);
  equal((await serve('https://play.example/')).status, 404);
  corrupt = true;
  equal((await serve('${preview}files/index.html')).status, 502);
  withdrawn = true;
  equal((await serve(stable)).status, 404);
  await rejects(() => _key(rules, {...manifest, 'entry': '../bad'}));
}

final _workerEnv = {
  'WORKER_IDENTITY_ORIGIN': 'https://node.example.com',
  'WORKER_EXECUTOR_URL': 'https://executor.example.com',
  'WORKER_EXECUTOR_TOKEN': 't' * 40,
  'WORKER_SESSION_KEY': 'k' * 40,
};

Future<web.Response> _workerRoute(
  JSObject runtime,
  Map<String, Object?> input,
) async =>
    (await runtime.invoke('workerRoute', [input]).settle) as web.Response;

Future<void> _invocation(JSObject runtime, JSAny? descriptor) async {
  var did = _alice;
  var wakes = 0;
  node.mockFetch((url, init) {
    switch (url.pathname) {
      case '/auth/player/start':
        return json({
          'authorizationUrl': 'https://auth.example.com/login',
          'flow': 'x' * 24,
        });
      case '/auth/result':
        return json({'status': 'ok', 'purpose': 'player', 'did': did});
      case '/auth/player/guest':
        return json({
          'did': did,
          'expires': DateTime.now().millisecondsSinceEpoch + 60000,
        });
    }
    equal(url.origin, _workerEnv['WORKER_EXECUTOR_URL']);
    equal(
      init.get('headers').object.get('Authorization').text,
      'Bearer ${_workerEnv['WORKER_EXECUTOR_TOKEN']}',
    );
    return json({'result': inputJson(init)['actor']});
  });
  const origin = 'https://game.example.com';
  Future<web.Response> call(
    String route, {
    Map<String, Object?> body = const {},
    String cookie = '',
    String scope = _scope,
    String from = origin,
  }) => _workerRoute(runtime, {
    'request': request(
      '$origin/g/one/worker/$route',
      method: 'POST',
      headers: {
        'origin': from,
        'cookie': cookie,
        'content-type': 'application/json',
      },
      body: {'release': 'pinned', ...body},
    ),
    'env': _workerEnv,
    'route': route,
    'publisher': _publisher,
    'scope': scope,
    'release': {
      'cid': 'pinned',
      'value': {'worker': descriptor},
    },
    'membership':
        ((String actor, JSAny? match) =>
                actor == _alice && match.dartify() == 'one')
            .toJS,
    'wasm': (() {
      wakes++;
      return Uint8List.fromList([1]).toJS;
    }).toJS,
  });
  Future<String> login(String handle) async {
    final start = await call('login', body: {'handle': handle});
    return (await call('poll', cookie: start.cookie)).cookie;
  }

  Future<web.Response> invoke(
    String name, {
    String cookie = '',
    String scope = _scope,
    Map<String, Object?> extra = const {},
  }) => call(
    'invoke',
    cookie: cookie,
    scope: scope,
    body: {
      'operation': name,
      'input': {},
      'requestId': 'random-request-id-01',
      ...extra,
    },
  );
  final authenticated = await login('alice.example.com');
  equal((await invoke('play', extra: {'did': _alice})).status, 401);
  for (final name in ['manage', 'service', 'move']) {
    equal((await invoke(name, cookie: authenticated)).status, 403);
  }
  equal(
    (await invoke(
      'play',
      cookie: authenticated,
      scope: 'g/another/game',
    )).status,
    401,
  );
  equal(
    (await invoke(
      'play',
      cookie: authenticated,
      extra: {'release': 'old'},
    )).status,
    409,
  );
  equal(
    (await call('invoke', cookie: authenticated, from: 'null')).status,
    403,
  );
  final invalid = '${authenticated.substring(0, authenticated.length - 2)}xx';
  equal((await invoke('play', cookie: invalid)).status, 401);
  equal(wakes, 0);
  equal(
    (await (await invoke(
      'play',
      cookie: authenticated,
      extra: {'did': _bob},
    )).fields())['result'],
    _alice,
  );
  equal(
    (await invoke(
      'move',
      cookie: authenticated,
      extra: {
        'input': {'match': 'one'},
      },
    )).status,
    200,
  );
  equal((await invoke('all')).status, 200);
  did = _bob;
  final service = await login('bob.example.com');
  equal((await invoke('service', cookie: service)).status, 200);
  const session = {'session': 'gs_fixture'};
  final guest = (await call('guest', body: session)).cookie;
  equal(
    (await call('guest', body: session, cookie: authenticated)).status,
    409,
  );
  equal((await call('guest', body: session, cookie: guest)).status, 200);
  equal((await invoke('play', cookie: guest)).status, 403);
  equal((await invoke('guest', cookie: guest)).status, 200);
  equal(wakes, 5);
}

Future<void> _delivery(JSObject runtime, JSObject rules) async {
  final descriptor = rules.invoke('workerDescriptor', [
    {
      'module': 'private.wasm',
      'rules': 'rules.wasm',
      'abi': 1,
      'operations': {
        'advance': {
          'callers': [_alice],
          'capabilities': ['match.transition'],
        },
        'reward': {
          'callers': [_bob],
          'capabilities': ['match.transition'],
        },
        'request': {
          'callers': ['player'],
          'capabilities': ['provider:meter'],
        },
      },
    },
  ]);
  final release = {
    'cid': 'release',
    'uri': 'at://$_publisher/$_collection/key',
    'value': {
      'worker': descriptor,
      'files': [
        {
          'path': 'rules.wasm',
          'blob': {
            'ref': {r'$link': 'cid'},
          },
        },
      ],
    },
  };
  const ref = {
    'uri': 'at://$_alice/sg.com.holotype.game.action/one',
    'cid': 'a',
  };
  var author = _alice;
  var operation = 'advance';
  var loads = 0;
  node.mockFetch((url, init) {
    equal(url.pathname, '/ruling');
    final body = inputJson(init);
    equal(body['actor'], _alice);
    equal(body['operation'], 'advance');
    return json({
      'result': {'accepted': true},
    });
  });
  Future<web.Response> deliver() => _workerRoute(runtime, {
    'request': request(
      'https://game.example.com/worker/deliver',
      method: 'POST',
      headers: {'Content-Type': 'application/json'},
      body: {
        'release': 'release',
        'action': ref,
        'actor': _bob,
        'operation': 'reward',
      },
    ),
    'env': _workerEnv,
    'route': 'deliver',
    'scope': _scope,
    'publisher': _publisher,
    'release': release,
    'actionRecord': (() => Future<JSAny?>.value(
      {
        'actor': author,
        'row': {
          ...ref,
          'value': {
            'scope': _scope,
            'release': 'release',
            'kind': 'transition',
            'operation': operation,
            'requestId': 'signed-service-request',
            'match': 'one',
          },
        },
      }.jsify(),
    ).toJS).toJS,
    'wasm': ((String path) {
      equal(path, 'rules.wasm');
      loads++;
      return Uint8List.fromList([1]).toJS;
    }).toJS,
  });
  equal((await deliver()).status, 200);
  author = _bob;
  equal((await deliver()).status, 403);
  author = _alice;
  operation = 'reward';
  equal((await deliver()).status, 403);
  operation = 'request';
  equal((await deliver()).status, 403);
  equal(loads, 1);
}
