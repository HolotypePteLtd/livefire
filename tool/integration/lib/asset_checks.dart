import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'asset_fixture.dart';
import 'harness.dart';

const _key = 'al5sejmco4lf3';

Future<void> assetChecks() async {
  check(
    'a scoped publisher grant pins assets, checks bytes, limits storage and expires',
    () async {
      const did = 'did:web:studio.example.com';
      final fixture = await AssetFixture.open(
        did,
        'https://external.example.com',
      );
      try {
        await _uploadGrant(fixture);
      } finally {
        fixture.db.close();
      }
    },
  );

  check(
    'a self-hosted release keeps its room and retained launch after publisher withdrawal',
    () async {
      final fixture = await AssetFixture.open(
        'did:web:creator.example.com',
        'https://pds.creator.example',
        assetNode: 'https://node.operator.example',
        assetPds: 'https://pds.operator.example',
      );
      try {
        await _selfHost(fixture);
      } finally {
        fixture.db.close();
      }
    },
  );

  check(
    'self-host public reads require globally routable IPv4 addresses',
    () async {
      final host = await node.load('apps/game_gateway/build/public_fetch.mjs');
      for (final ip in [
        '127.0.0.1',
        '169.254.1.5',
        '192.168.2.1',
        '100.64.5.5',
        'ff01::1',
        '::ffff:127.0.0.1',
      ]) {
        equal(host.invoke('publicAddress', [ip]).boolean, false);
      }
      equal(host.invoke('publicAddress', ['1.1.1.1']).boolean, true);
    },
  );
}

Future<void> _uploadGrant(AssetFixture f) async {
  final secret = 'a' * 64;
  const base = 'https://livefire.pages.dev/api/asset-uploads';
  Future<web.Response> call(
    String part,
    String method, {
    Object? body,
    String? token,
  }) => f.upload(
    request(
      '$base$part',
      method: method,
      body: body,
      headers: {'Authorization': 'Bearer ${token ?? secret}'},
    ),
  );
  final bytes = Uint8List.fromList([11, 12]);
  final cid = await f.fileCid(bytes);
  final files = <Json>[
    {'path': 'piece.png', 'cid': cid, 'size': 2},
  ];
  final plan = {'did': f.owner, 'rkey': _key, 'files': files};
  final hash = await f.tokenHash(secret);
  await rejects(
    () => f.rules.invoke('assetPlan', [
      [
        ...files,
        {'path': 'copy.png', 'cid': cid, 'size': 3},
      ],
    ]),
    'size',
  );
  equal((await call('', 'POST', body: plan)).status, 403);
  await f.row(f.owner, grantCollection, _key, {
    r'$type': grantCollection,
    'tokenHash': hash,
    'planKey': await f.planKey(f.owner, files),
    'expiresAt': DateTime.now()
        .toUtc()
        .add(const Duration(minutes: 15))
        .toIso8601String(),
  });
  equal(
    (await call(
      '',
      'POST',
      body: {
        ...plan,
        'files': [
          {...files.single, 'path': 'renamed.png'},
        ],
      },
    )).status,
    403,
  );
  same(await (await call('', 'POST', body: plan)).fields(), {
    'missing': [cid],
  });
  equal((await call('/complete', 'POST')).status, 409);
  equal((await call('/$cid', 'PUT', body: bytes, token: 'b' * 64)).status, 401);
  equal(
    (await call('/$cid', 'PUT', body: Uint8List.fromList([12, 11]))).status,
    400,
  );
  equal((await call('/$cid', 'PUT', body: bytes)).status, 200);
  final first = await (await call('/complete', 'POST')).fields();
  final uri = first['uri'] as String;
  expect(uri.startsWith('at://${f.assetServiceDid}/'));
  same(await (await call('', 'POST', body: plan)).fields(), {'missing': []});
  same(await (await call('/complete', 'POST')).fields(), first);
  equal(f.assetWrites, 1);

  final code = await f.blob(
    f.owner,
    _bytes('<title>Test</title>'),
    'text/html',
  );
  final build = {
    r'$type': buildCollection,
    'entry': 'index.html',
    'files': [
      {'path': 'index.html', 'blob': code},
    ],
    'assets': first,
  };
  final key = await f.buildKey(build);
  await f.row(f.owner, buildCollection, key, build);
  final preview = f.rules.invoke('gameURL', ['b', f.owner, key]).text;
  Future<web.Response> read() => f.play(request('${preview}files/piece.png'));
  same(await (await read()).readBytes(), bytes);
  final pinned = f.records.remove(uri)!;
  equal((await read()).status, 404);
  f.records[uri] = {...pinned, 'cid': 'bafyrei${'a' * 52}'};
  equal((await read()).status, 404);
  f.records[uri] = {
    ...pinned,
    'value': {
      ...pinned['value'] as Json,
      'publisher': 'did:web:other.example.com',
    },
  };
  equal((await read()).status, 502);
  f.records[uri] = pinned;
  f.blobs['${f.assetServiceDid}/$cid'] = Uint8List.fromList([12, 11]);
  equal((await read()).status, 502);
  f.db.exec('UPDATE asset_uploads SET expires=0');
  equal((await call('/complete', 'POST')).status, 401);
  await rejects(
    () => f.db.prepare('INSERT INTO asset_storage VALUES(?,?,?,NULL)').run([
      f.owner,
      'over-quota',
      268435456,
    ]),
    'quota',
  );
}

Future<void> _selfHost(AssetFixture f) async {
  final hostModule = await node.load('apps/game_gateway/selfhost.mjs');
  final runtime = await node.load(
    'apps/game_gateway/build/gateway_runtime.mjs',
  );
  final temp = node.api.invoke('tmpdir').text;
  final folder = node.api.invoke('mkdtempSync', ['$temp/lf-host-']).text;
  final settings = {
    ...f.env,
    'GAME_ORIGIN': 'https://games.operator.example',
    'PUBLISHER_ORIGIN': 'https://operator.example',
    'GAME_DATA': '$folder/games.db',
  };
  final remoteFetch = globalFetch();
  final host = LocalHost(hostModule.get('createHost'), settings, remoteFetch);
  Database? db;
  try {
    await host.start();
    final bytes = Uint8List.fromList([0, 11, 77]);
    final cid = await f.fileCid(bytes);
    final token = 'b' * 64;
    final files = <Json>[
      {'cid': cid, 'path': 'asset.bin', 'size': bytes.length},
    ];
    await f.row(f.owner, grantCollection, _key, {
      r'$type': grantCollection,
      'planKey': await f.planKey(f.owner, files),
      'expiresAt': DateTime.now()
          .toUtc()
          .add(const Duration(hours: 1))
          .toIso8601String(),
      'tokenHash': await f.tokenHash(token),
    });
    Future<web.Response> upload(String part, String method, [Object? body]) =>
        host.fetch('/api/asset-uploads$part', {
          'method': method,
          'body': body,
          'headers': {'Authorization': 'Bearer $token'},
        });
    same(
      await (await upload(
        '',
        'POST',
        jsonEncode({'did': f.owner, 'rkey': _key, 'files': files}),
      )).fields(),
      {
        'missing': [cid],
      },
    );
    equal((await upload('/$cid', 'PUT', bytes)).status, 200);
    final assets = await (await upload('/complete', 'POST')).fields();
    expect((assets['uri'] as String).startsWith('at://${f.assetServiceDid}/'));
    final source = await f.blob(
      f.owner,
      _bytes('<html><title>Release</title></html>'),
      'text/html',
    );
    final build = {
      r'$type': buildCollection,
      'entry': 'index.html',
      'files': [
        {'path': 'index.html', 'blob': source},
      ],
      'assets': assets,
      'services': ['room-state'],
    };
    final key = await f.buildKey(build);
    final release = await f.row(f.owner, buildCollection, key, build);
    final listing = await f.row(f.owner, catalogCollection, _key, {
      r'$type': catalogCollection,
      'build': {'uri': release['uri'], 'cid': release['cid']},
    });
    final scope = 'g/${f.owner}/$_key';
    final path = '/$scope/';
    matches(
      await (await host.fetch(path)).textBody(),
      'games.operator.example',
    );
    final room = '${path}room/${'e' * 64}';
    equal(
      (await host.fetch(room, {
        'method': 'PUT',
        'headers': {'Content-Type': 'application/json'},
        'body': jsonEncode({
          'version': 0,
          'state': {'value': 3},
        }),
      })).status,
      200,
    );

    db = Database('$folder/games.db');
    final archive = construct(runtime.get('ReleaseArchive').function, [db.raw]);
    await archive.invoke('save', [
      scope,
      key,
      release,
      (([String? file]) => _retainedFile(host, path, file).toJS).toJS,
    ]).settle;
    await host.stop();
    await host.start();
    equal((await (await host.fetch(room)).fields())['version'], 1);
    f.records.remove(listing['uri']);
    f.records.remove(release['uri']);
    f.blobs.clear();
    equal((await host.fetch(path)).status, 404);
    final pinned = '${path}at/$key/';
    same(
      await (await host.fetch('${pinned}files/asset.bin')).readBytes(),
      bytes,
    );
    matches(await (await host.fetch(pinned)).textBody(), 'at/$key/files/');
    final matchKey = 'e' * 64;
    final matchUri =
        'at://did:web:ref.example/sg.com.holotype.game.match/$matchKey';
    final value = {
      'match': matchUri,
      'sequence': 0,
      'status': 'paused',
      'checkpoint': '{"frame":7}',
    };
    final receipt = {
      'uri': 'at://did:web:ref.example/sg.com.holotype.game.receipt/a',
      'cid': release['cid'],
      'value': value,
    };
    archive.invoke('hold', [scope, key, 'request']);
    archive.invoke('settle', [scope, key, 'request', value, receipt]);
    final replay = '${pinned}replay/$matchKey';
    same(await (await host.fetch(replay)).fields(), {
      'receipts': [receipt],
    });
    same(await (await host.fetch('$replay?after=0')).fields(), {
      'receipts': [],
    });
    final row = db.prepare('SELECT expires FROM releases');
    equal(row.get().object.get('expires'), null);
    archive.invoke('hold', [scope, key, 'next']);
    archive.invoke('settle', [
      scope,
      key,
      'next',
      {'match': matchUri, 'sequence': 1, 'status': 'closed'},
    ]);
    expect(
      row.get().object.get('expires').integer >
          DateTime.now().millisecondsSinceEpoch,
    );
    archive.invoke('remove', [scope, key]);
    equal((await host.fetch(pinned)).status, 404);
  } finally {
    await host.stop();
    db?.close();
    node.api.invoke('rmSync', [
      folder,
      {'recursive': true, 'force': true},
    ]);
  }
}

Future<JSAny?> _retainedFile(LocalHost host, String path, String? file) async {
  if (file == null) return (await host.fetch('${path}release.json')).jsonBody();
  return (await (await host.fetch('${path}files/$file')).readBytes()).toJS;
}

Uint8List _bytes(String contents) => Uint8List.fromList(utf8.encode(contents));
