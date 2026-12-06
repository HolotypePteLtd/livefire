import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:livefire_hosting/node_host.dart';
import 'package:web/web.dart' as web;

import 'asset_fixture.dart';
import 'browser.dart';
import 'harness.dart';

const _studio = 'did:web:studio.example.com';
const _recordKey = 'al5sejmco4lf3';
const _releaseCid =
    'bafyreic3rhyxb4pi5blapt37o4s5iefcyoqpe7g6qiulbzdmrvt5rumzua';
const _pds = 'https://pds.example.com';

void workerBrowser({required bool realtime}) {
  check(
    realtime
        ? 'two browsers exchange authoritative Wasm room snapshots'
        : 'a signed-in browser runs Wasmtime with a durable provider job',
    () async {
      final fixture = _WorkerFixture(realtime);
      Browser? browser;
      try {
        await fixture.start();
        browser = await Browser.open();
        if (realtime) {
          await _room(browser, fixture);
        } else {
          await _jobs(browser, fixture);
        }
      } finally {
        await browser?.close();
        await fixture.stop();
      }
    },
  );
}

class _WorkerFixture {
  _WorkerFixture(this.realtime);
  final bool realtime;
  late final JSObject _rules;
  late final JSObject _gateway;
  final _flows = <String, String>{};
  final _blobs = <String, Uint8List>{};
  late final Json _env;
  late final Json _release;
  late final String _build;
  late String origin;
  JSObject? _server;
  var moduleReads = 0;
  late final String _moduleCid;

  String get stable =>
      _rules.invoke('gameURL', ['g', _studio, _recordKey, origin]).text;
  String get preview =>
      "${_rules.invoke('gameURL', ['b', _studio, _build, origin]).text}preview/$_recordKey/";

  Future<void> start() async {
    _rules = await node.load('apps/game_gateway/build/release_rules.mjs');
    _gateway = (await node.load(
      'apps/game_gateway/worker.mjs',
    )).get('default').object;
    final module = node.api.invoke('readBytes', [
      node.env('LF_TEST_WORKER_MODULE_FILE')!,
    ]).bytes;
    final html = Uint8List.fromList(
      utf8.encode(
        '<!doctype html><title>Worker fixture</title><p>Worker fixture</p>',
      ),
    );
    final workerFile = realtime ? 'room.wasm' : 'worker.wasm';
    final files = [
      await _file('index.html', html, 'text/html'),
      await _file(workerFile, module, 'application/wasm'),
    ];
    _moduleCid =
        ((files.last['blob'] as Json)['ref'] as Map)[r'$link'] as String;
    _release = {
      r'$type': buildCollection,
      'entry': 'index.html',
      'worker': {
        'abi': 1,
        'module': workerFile,
        'operations': {
          if (!realtime)
            'compute': {
              'callers': ['publisher'],
              'capabilities': ['provider:sample'],
            },
        },
        if (realtime)
          'room': {
            'callers': ['player'],
            'capacity': 2,
            'tickHz': 20,
          },
      },
      'services': [if (realtime) 'room-worker', 'worker'],
      'files': files,
    };
    _build = (await _rules.invoke('manifestKey', [_release]).settle).text;
    _env = {
      'WORKER_IDENTITY_ORIGIN': 'https://node.example.com',
      'WORKER_EXECUTOR_URL': 'https://executor.example.com',
      'WORKER_EXECUTOR_TOKEN': 't' * 40,
      'WORKER_SESSION_KEY': 's' * 40,
      if (realtime) 'WORKER_ROOM_URL': 'https://rooms.example.com',
      'PLAYER_ASSETS': {
        'fetch': ((web.Request request) => _playerAsset(request).toJS).toJS,
      },
    };
    node.mockFetch(_remote);
    final scheme = realtime ? 'https' : 'http';
    final bindings = NodeHost(
      {
        'createServer': realtime
            ? ((JSFunction handler) => node.api.invoke('createSecureServer', [
                node.env('LF_TEST_KEY')!,
                node.env('LF_TEST_CERT')!,
                handler,
              ]).object).toJS
            : node.api.get('createServer'),
        'toWeb': node.api.get('toWeb'),
        'fromWeb': node.api.get('fromWeb'),
        'pipeline': node.api.get('pipeline'),
      }.jsify().object,
    );
    final server = serveNode(bindings, '$scheme://127.0.0.1', (incoming, url) {
      final init = web.RequestInit(
        method: incoming.method,
        headers: incoming.headers,
      );
      if (incoming.body case final stream?) {
        init.body = stream;
        setMember(init, 'duplex', 'half'.toJS);
      }
      return serve(
        web.Request(
          '$origin${url.path}${url.hasQuery ? '?${url.query}' : ''}'.toJS,
          init,
        ),
      );
    }, errorStatus: 500);
    origin = (await node.api.invoke('listen', [server, scheme]).settle).text;
    _server = server;
  }

  Future<web.Response> _playerAsset(web.Request request) async {
    final path = Uri.parse(request.url).path;
    final contents = node.readRepo('apps/game_gateway/public$path');
    return web.Response(
      contents.toJS,
      web.ResponseInit(
        headers: {'Content-Type': 'text/javascript'}.jsify().object,
      ),
    );
  }

  Future<Json> _file(String name, Uint8List contents, String mime) async {
    final cid = (await _rules.invoke('fileCid', [contents]).settle).text;
    _blobs[cid] = contents;
    return {
      'path': name,
      'blob': {
        r'$type': 'blob',
        'mimeType': mime,
        'size': contents.length,
        'ref': {r'$link': cid},
      },
    };
  }

  Future<web.Response> serve(web.Request req) async =>
      (await _gateway.invoke('fetch', [req, _env]).settle) as web.Response;

  Future<web.Response> _remote(web.URL url, JSObject init) async {
    switch (url.hostname) {
      case 'rooms.example.com':
      case 'executor.example.com':
        final port = node.env('LF_TEST_WORKER_PORT')!;
        return (await node.api.invoke('nativeFetch', [
              'http://127.0.0.1:$port${url.pathname}',
              init,
            ]).settle)
            as web.Response;
      case 'node.example.com':
        if (url.pathname.endsWith('start')) {
          final random = Random.secure();
          final flow = List.generate(
            24,
            (_) => random.nextInt(16).toRadixString(16),
          ).join();
          _flows[flow] = 'did:web:${url.searchParams.get('handle')}';
          return json({
            'flow': flow,
            'authorizationUrl': 'https://auth.example.com/ok',
          });
        }
        return json({
          'status': 'ok',
          'purpose': 'player',
          'did': _flows[url.searchParams.get('flow')],
        });
      case 'studio.example.com':
        return json(didDocument(_studio, _pds));
      case 'pds.example.com':
        if (url.pathname.endsWith('getBlob')) {
          final cid = url.searchParams.get('cid');
          if (cid == _moduleCid) moduleReads++;
          return response(_blobs[cid]!);
        }
        final release = 'at://$_studio/$buildCollection/$_build';
        if (url.searchParams.get('collection') == catalogCollection) {
          return json({
            'uri': 'at://$_studio/$catalogCollection/$_recordKey',
            'cid': _releaseCid,
            'value': {
              r'$type': catalogCollection,
              'build': {'uri': release, 'cid': _releaseCid},
            },
          });
        }
        return json({'uri': release, 'cid': _releaseCid, 'value': _release});
      default:
        throw StateError('Unexpected upstream: ${url.href}');
    }
  }

  Future<void> stop() async {
    if (_server case final server?) {
      server.invoke('closeAllConnections');
      await node.api.invoke('close', [server]).settle;
    }
  }
}

Future<Page> _open(Browser browser, _WorkerFixture fixture) async {
  final context = await browser.context({
    'ignoreHTTPSErrors': fixture.realtime,
  });
  await context.route(
    'https://auth.example.com/**',
    (route) => route.fulfill({
      'body': 'Authorized fixture',
      'contentType': 'text/plain',
    }),
  );
  final page = await context.page();
  await page.go(fixture.stable);
  try {
    await page.frame('iframe').text('Worker fixture').wait(timeout: 10000);
  } catch (_) {
    final shell = await (await fixture.serve(
      request(fixture.stable),
    )).textBody();
    throw StateError(
      'Game fixture did not load: ${await page.locator('body').text()} '
      '(gateway response: ${shell.substring(0, min(700, shell.length))})',
    );
  }
  return page;
}

Future<void> _signIn(Page page, String handle) async {
  await page.text('Player account', exact: true).click();
  await page.label('AT Protocol handle').fill(handle);
  await page.role('button', name: 'Sign in', exact: true).click();
  await page.text('Signed in as did:web:$handle').wait(timeout: 10000);
}

Future<void> _jobs(Browser browser, _WorkerFixture fixture) async {
  final page = await _open(browser, fixture);
  final errors = <String>[];
  page.errors(errors);
  final frame = page.innerFrame;
  const invoke = '''
async () => {
  try { return await livefire.invoke("compute", {}, {requestId: "browser-00000000001"}); }
  catch (error) { return {status: error.status}; }
}
''';
  same((await frame.evaluate(invoke)).dartify(), {'status': 401});
  equal(fixture.moduleReads, 0);
  await _signIn(page, 'studio.example.com');
  await page.text('Worker credentials', exact: true).click();
  await page.label('Binding name').fill('sample');
  await page.label('Provider profile').fill('fixture');
  await page.label('API key').fill('fixture-private-key');
  await page.role('button', name: 'Save binding').click();
  await page.text('Credential saved for this release.').wait();
  same((await frame.evaluate(invoke)).dartify(), {'calls': 1});
  same((await frame.evaluate(invoke)).dartify(), {'calls': 1});
  final job = await frame.evaluate('''
() => livefire.startJob("compute", {}, {requestId: "durable-browser-000001"})
''');
  final id = job.object.get('jobId').text;
  await page.reload();
  await page.frame('iframe').text('Worker fixture').wait();
  final resumed = page.innerFrame;
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (true) {
    final result = (await resumed.evaluate(
      '(id) => livefire.jobStatus(id)',
      id,
    )).object;
    final status = result.get('status').text;
    if (status == 'complete') {
      same(result.get('result').dartify(), {'calls': 2});
      equal(result.get('confirmedEffects').integer, 1);
      break;
    }
    if (!{'queued', 'running'}.contains(status) ||
        DateTime.now().isAfter(deadline)) {
      throw StateError('Durable browser job ended with status $status.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  same(errors, []);
  await page.capture(node.env('LIVEFIRE_WORKER_CAPTURE'));
}

Future<void> _room(Browser browser, _WorkerFixture fixture) async {
  final readiness = await fixture.serve(
    request('${fixture.preview}readiness.json'),
  );
  equal(readiness.status, 200);
  same(await readiness.fields(), {
    'release': _releaseCid,
    'missing': [],
    'needsReferee': false,
  });
  final first = await _open(browser, fixture);
  var frame = first.innerFrame;
  await frame.evaluate('() => localStorage.setItem("fixture", "saved")');
  await first.waitFor('''
() => {
  const entries = localStorage.getItem("livefire.game:" + location.pathname);
  return entries?.includes('"fixture","saved"');
}
''');
  await first.reload();
  await first.frame('iframe').text('Worker fixture').wait();
  frame = first.innerFrame;
  equal(
    (await frame.evaluate('() => localStorage.getItem("fixture")')).text,
    'saved',
  );
  await frame.evaluate('() => localStorage.removeItem("fixture")');
  equal(await frame.evaluate('() => localStorage.getItem("fixture")'), null);
  final denied = await frame.evaluate('''
async () => {
  try { await livefire.joinWorkerRoom("1".repeat(64)); }
  catch (error) { return error.status; }
}
''');
  equal(denied.integer, 401);
  await _signIn(first, 'first.example.com');
  final second = await _open(browser, fixture);
  await _signIn(second, 'second.example.com');
  final peers = [first.innerFrame, second.innerFrame];
  const join = '''
async () => {
  globalThis.snapshots = [];
  globalThis.connection = await livefire.joinWorkerRoom("1".repeat(64), {
    onSnapshot: (snapshot) => snapshots.push(snapshot),
  });
  return connection.player;
}
''';
  final a = await peers[0].evaluate(join);
  final b = await peers[1].evaluate(join);
  different(a, b);
  await peers[0].evaluate('() => connection.send({ move: "right" })');
  await Future.wait(
    peers.map((peer) => peer.waitFor('() => snapshots.length >= 4')),
  );
  final histories = await Future.wait(
    peers.map(
      (peer) async =>
          ((await peer.evaluate('() => snapshots.slice()')).dartify() as List)
              .cast<Map>(),
    ),
  );
  final initial = {
    for (final snapshot in histories[0]) snapshot['tick']: snapshot,
  };
  final shared = histories[1].firstWhere(
    (snapshot) => initial.containsKey(snapshot['tick']),
  );
  same(shared, initial[shared['tick']]);
  if (node.env('LF_TEST_REAL_PHYSICS') == '1') {
    expect(histories[0].any((snapshot) => (snapshot['state'][0] as num) > 0));
    expect(
      histories[0].any((snapshot) => (snapshot['state'][1] as num) < 3000),
    );
  }
  for (final peer in peers) {
    await peer.evaluate('() => connection.close()');
  }
}
