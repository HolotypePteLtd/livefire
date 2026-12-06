import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart';

import 'archive.dart';
import 'game_shell.dart';
import 'invoke.dart' as invoke;
import 'shared_room.dart';

const _mime = {
  'html': 'text/html; charset=utf-8',
  'htm': 'text/html; charset=utf-8',
  'js': 'text/javascript',
  'mjs': 'text/javascript',
  'css': 'text/css',
  'json': 'application/json',
  'wasm': 'application/wasm',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'svg': 'image/svg+xml',
  'ico': 'image/x-icon',
  'avif': 'image/avif',
  'woff': 'font/woff',
  'woff2': 'font/woff2',
  'mp3': 'audio/mpeg',
  'ogg': 'audio/ogg',
  'wav': 'audio/wav',
  'mp4': 'video/mp4',
  'webm': 'video/webm',
  'txt': 'text/plain; charset=utf-8',
  'md': 'text/plain; charset=utf-8',
  'glb': 'model/gltf-binary',
  'gltf': 'model/gltf+json',
  'webmanifest': 'application/manifest+json',
};
const _noCache = {'cache-control': 'no-store'};
const _cors = {'access-control-allow-origin': '*', ..._noCache};
const _workerRoutes = {
  'invoke',
  'jobs',
  'status',
  'cancel',
  'resume',
  'retain',
  'authority',
  'match',
  'create',
  'transition',
  'deliver',
  'binding',
  'profiles',
  'session',
  'logout',
  'login',
  'poll',
  'guest',
  'device',
  'room-join',
};
final _launch = RegExp(
  r'^/([gb])/([a-z2-7]{24}|did:web:[a-z0-9.-]{1,253})/([a-z2-7]{13}|[0-9a-f]{32})/(.*)$',
);
final _preview = RegExp(r'^preview/([a-z2-7]{13})/(.*)$');
final _pinned = RegExp(r'^at/([0-9a-f]{32})/(.*)$');
final _hex32 = RegExp(r'^[0-9a-f]{32}$');
final _hex64 = RegExp(r'^[0-9a-f]{64}$');
final _action = RegExp(
  r'^at://([^/]+)/(dev\.livefire\.game\.action)/([a-zA-Z0-9._~:-]{1,120})$',
);
final _rosterKey = RegExp(r'^[a-zA-Z0-9_-]{1,80}$');
final _html = RegExp(r'\.html?$', caseSensitive: false);

HostResponse _unavailable(int status) => HostResponse(status, headers: _noCache);
HostResponse _data(Object? value) => jsonResponse(value, 200, _cors);

Json? _object(Object? value) => value is Json ? value : null;
List<Json> _files(Object? value) => (value as List).cast<Json>();
Json? _file(List<Json> files, String path) =>
    files.where((file) => file['path'] == path).firstOrNull;
String _cid(Json file) => file['blob']['ref'][r'$link'] as String;
int _size(Json file) => file['blob']['size'] as int;
Iterable<String> _caps(Json? worker) {
  final operations = _object(worker?['operations']);
  return (operations?.values ?? const []).expand(
    (op) => (op['capabilities'] as List).cast<String>(),
  );
}

class Gateway {
  Gateway(
    this.env, {
    this.archive,
    this.rooms,
    this.playerAssetsDir,
  });

  final HostEnv env;
  final ReleaseArchive? archive;
  final RoomStore? rooms;
  final Directory? playerAssetsDir;

  String get _publisher =>
      env.text('PUBLISHER_ORIGIN') ?? 'https://publish.example.com';
  String get _assetDid => env.text('ASSET_DID') ?? defaultAssetDid;
  bool get _workers => invoke.workerEnabled(env);
  bool get _roomWorkers => invoke.roomWorkerEnabled(env);

  Future<HostResponse> _rpc(
    String pds,
    String method,
    Map<String, String> parameters,
  ) => fetchWithoutRedirects(
    Uri.parse(pds).resolve('/xrpc/$method').replace(queryParameters: parameters),
    timeout: const Duration(seconds: 12),
    transport: env.publicTransport,
  );

  Future<Uint8List> _bytes(HostResponse response, int limit) =>
      publicBytes(response.body, response.headers, limit);

  Future<Json?> _record(
    String pds,
    String did,
    String collection,
    String key,
  ) async {
    final response = await _rpc(pds, 'com.atproto.repo.getRecord', {
      'repo': did,
      'collection': collection,
      'rkey': key,
    });
    if (response.status == 404) return null;
    if (response.status == 400 &&
        object(
              jsonDecode(utf8.decode(await _bytes(response, 8192))),
            )['error'] ==
            'RecordNotFound') {
      return null;
    }
    if (!response.ok) throw StateError('PDS returned ${response.status}');
    final row = object(
      jsonDecode(utf8.decode(await _bytes(response, maxManifest + 16384))),
    );
    if (row['uri'] != 'at://$did/$collection/$key' ||
        !validRecordCid(row['cid']) ||
        _object(row['value'])?[r'$type'] != collection) {
      throw StateError('Unexpected record.');
    }
    return row;
  }

  Future<HostResponse> fetch(HostRequest request) async {
    final url = request.url;
    if (request.headers.contains('service-worker')) return _unavailable(405);
    final route = url.path;
    final roomAction = RegExp(
      r'^/api/room-worker/(stream|input|leave)$',
    ).firstMatch(route);
    if (roomAction != null) {
      return invoke.roomTransport(request, env, roomAction[1]!);
    }
    if (route == '/.well-known/livefire-hosting') {
      return _data({
        'service': 'livefire-game-gateway',
        'version': 1,
        'services': [
          if (rooms != null) 'room-state',
          if (_workers) 'worker',
          if (_roomWorkers) 'room-worker',
        ],
      });
    }
    if (route == '/api/agent-auth/callback' && request.method == 'GET') {
      final target = Uri.parse(
        _publisher,
      ).resolve(route).replace(query: url.query);
      return fetchWithoutRedirects(target, transport: env.transport);
    }
    if (route == '/player.js' || route == '/player-frame.js') {
      final dir = playerAssetsDir ?? env.staticDir;
      if (dir == null) return _unavailable(404);
      final file = File('${dir.path}$route');
      if (!file.existsSync()) return _unavailable(404);
      final bytes = await file.readAsBytes();
      final headers = <String, String>{
        'content-type': 'text/javascript',
        'cache-control': 'public, max-age=300',
        if (route == '/player-frame.js') ...{
          'access-control-allow-origin': '*',
          'cross-origin-resource-policy': 'cross-origin',
        },
      };
      return HostResponse(
        200,
        bytes: request.method == 'HEAD' ? null : bytes,
        headers: headers,
      );
    }

    final match = _launch.firstMatch(route);
    if (match == null) return _unavailable(404);
    final kind = match[1]!, actor = match[2]!, key = match[3]!;
    final did = actor.startsWith('did:web:') ? actor : 'did:plc:$actor';
    if (!validDid(did) || (kind == 'g') != (key.length == 13)) {
      return _unavailable(404);
    }
    var tail = match[4]!, instance = key;
    if (kind == 'b' && tail.startsWith('preview/')) {
      final preview = _preview.firstMatch(tail);
      if (preview == null) return _unavailable(404);
      instance = '${preview[1]}/$key';
      tail = preview[2]!;
    }
    final pinned = kind == 'g' ? _pinned.firstMatch(tail) : null;
    if (pinned != null) tail = pinned[2]!;
    final readiness =
        tail == 'readiness.json' && kind == 'b' && instance.contains('/');
    final replay =
        pinned != null &&
            tail.startsWith('replay/') &&
            _hex64.hasMatch(tail.substring(7))
        ? tail.substring(7)
        : null;
    final inventory = tail == 'release.json';
    final backend =
        tail.startsWith('worker/') && _workerRoutes.contains(tail.substring(7))
        ? tail.substring(7)
        : null;
    final room = tail.startsWith('room/') && _hex64.hasMatch(tail.substring(5))
        ? tail.substring(5)
        : null;
    final agent =
        tail == 'agent/instructions' || tail == 'agent/oauth-client.json';
    if (backend == null &&
        room == null &&
        !['GET', 'HEAD'].contains(request.method)) {
      return _unavailable(405);
    }
    var path = '';
    if (tail.isNotEmpty &&
        backend == null &&
        room == null &&
        !agent &&
        !inventory &&
        !readiness &&
        replay == null) {
      if (!tail.startsWith('files/')) return _unavailable(404);
      try {
        path = Uri.decodeComponent(tail.substring(6));
      } catch (_) {
        return _unavailable(400);
      }
      if (!pathOK(path)) return _unavailable(404);
    }

    try {
      final scope = '$kind/$did/$instance';
      var releaseKey = pinned?[1] ?? key;
      final retained = pinned == null ? null : archive?.get(scope, releaseKey);
      if (pinned != null && retained == null) return _unavailable(404);
      if (replay != null) {
        final after = int.tryParse(url.queryParameters['after'] ?? '-1');
        if (after == null || after < -1 || after > 9007199254740991) {
          return _unavailable(400);
        }
        return _data({
          'receipts': archive!.replay(scope, releaseKey, replay, after),
        });
      }
      final pds = retained != null
          ? null
          : await publisherPds(did, env.publicTransport);
      Object? expected;
      if (pinned == null && kind == 'g') {
        final listing = await _record(pds!, did, catalogCollection, key);
        final build = _object(_object(listing?['value'])?['build']);
        final uri = build?['uri'];
        final prefix = 'at://$did/$buildCollection/';
        if (!validRecordCid(build?['cid']) ||
            uri is! String ||
            !uri.startsWith(prefix)) {
          return _unavailable(404);
        }
        releaseKey = uri.substring(prefix.length);
        if (!_hex32.hasMatch(releaseKey)) return _unavailable(404);
        expected = build?['cid'];
      }

      final release =
          _object(retained?['release']) ??
          await _record(pds!, did, buildCollection, releaseKey);
      if (release == null || (expected != null && release['cid'] != expected)) {
        return _unavailable(404);
      }
      final manifest = object(release['value']);
      if (manifestKey(manifest, _assetDid) != releaseKey) {
        return _unavailable(404);
      }
      final cid = release['cid'] as String,
          worker = _object(manifest['worker']);
      final code = _files(manifest['files']);
      final base = retained == null
          ? gameUrl(url, 'b', did, releaseKey)
          : gameUrl(url, 'g', did, key).resolve('at/$releaseKey/');
      final production = kind == 'b' && instance.contains('/')
          ? 'g/$did/${instance.split('/').first}'
          : null;

      Future<Uint8List> wasm(String module) async {
        final file = _file(code, module)!;
        final hash = _cid(file);
        final Uint8List bytes;
        if (retained != null) {
          bytes = archive!.bytes(scope, releaseKey, hash)!;
        } else {
          final response = await _rpc(pds!, 'com.atproto.sync.getBlob', {
            'did': did,
            'cid': hash,
          });
          if (!response.ok) throw StateError('Worker blob unavailable.');
          bytes = await _bytes(response, _size(file));
        }
        if (bytes.length != _size(file) || fileCid(bytes) != hash) {
          throw StateError('Worker blob verification failed.');
        }
        return bytes;
      }

      if (readiness) {
        return await _readiness(worker, cid, production!, wasm);
      }
      if (backend != null) {
        if (worker == null) return _unavailable(404);
        Future<String> retain(String target) async {
          final origin = gameUrl(url, 'b', did, releaseKey);
          await archive!.save(target, releaseKey, release, ([String? name]) async {
            final child = name == null
                ? 'release.json'
                : 'files/${name.split('/').map(Uri.encodeComponent).join('/')}';
            final reply = await fetch(HostRequest('GET', origin.resolve(child)));
            if (!reply.ok) throw StateError('Release is unavailable.');
            return name == null
                ? jsonDecode(utf8.decode(reply.syncBytes)) as Object
                : reply.syncBytes;
          });
          return gameUrl(
            url,
            'g',
            did,
            target.split('/')[2],
          ).resolve('at/$releaseKey/').toString();
        }

        return await invoke.workerRoute(
          invoke.WorkerInvocation(
            request: request,
            env: env,
            route: backend,
            release: release,
            publisher: did,
            pinned: pinned != null,
            archive: archive,
            releaseKey: releaseKey,
            retain: archive != null ? retain : null,
            productionScope: production,
            scope: scope,
            wasm: wasm,
            actionRecord: _actionRecord,
            membership: (String actor, Object? raw) async {
              if (raw is! String || !_rosterKey.hasMatch(raw)) return false;
              final ownerPds =
                  pds ?? await publisherPds(did, env.publicTransport);
              final roster = await _record(
                ownerPds,
                did,
                'dev.livefire.game.participants',
                raw,
              );
              final value = _object(roster?['value']);
              final members = value?['members'];
              return value?['scope'] == scope &&
                  value?['release'] == cid &&
                  members is List &&
                  members.contains(actor);
            },
          ),
        );
      }
      if (agent) {
        final action = _object(manifest['agent']);
        return action == null
            ? _unavailable(404)
            : _agent(base, action, tail, did, request.method, _publisher);
      }
      if (room != null) {
        final roomStore = rooms;
        if (roomStore == null) return _unavailable(503);
        return await roomRequest(request, roomStore, '$scope/$room');
      }

      var files = retained == null ? code : _files(retained['files']);
      var storageDid = did, storagePds = pds;
      var file = _file(files, path);
      final ref = _object(manifest['assets']);
      if (retained == null &&
          ref != null &&
          (inventory || path.isNotEmpty && file == null)) {
        final servicePds = await publisherPds(_assetDid, env.publicTransport);
        final setKey = (ref['uri'] as String).split('/').last;
        final set = await _record(
          servicePds,
          _assetDid,
          assetCollection,
          setKey,
        );
        if (set == null || set['cid'] != ref['cid']) return _unavailable(404);
        final value = object(set['value']);
        files = checkSplitFiles(manifest, value, did);
        final assets = _files(value['files']);
        if (assetPlanKey(did, [
              for (final entry in assets)
                {
                  'path': entry['path'],
                  'cid': _cid(entry),
                  'size': _size(entry),
                },
            ]) !=
            setKey) {
          return _unavailable(404);
        }
        if (file == null) {
          file = _file(assets, path);
          storageDid = _assetDid;
          storagePds = servicePds;
        }
      }
      if (inventory) {
        return _data({
          'build': {'uri': release['uri'], 'cid': cid},
          'assets': ?ref,
          'entry': manifest['entry'],
          'services': manifest['services'] ?? [],
          'worker': ?worker,
          'agent': ?manifest['agent'],
          'files': [
            for (final item in files)
              {'path': item['path'], 'blob': item['blob']},
          ],
          'code': [for (final item in code) item['path']],
          'cid': cid,
        });
      }
      if (path.isEmpty) {
        final assets = base.resolve('files/');
        final requested = url.queryParameters['page'];
        final page = requested == null || requested.isEmpty
            ? manifest['entry'] as String
            : requested;
        if (!_html.hasMatch(page) || _file(code, page) == null) {
          return _unavailable(404);
        }
        final action = _object(manifest['agent']);
        return gameShell({
          'scope': scope,
          'entry': assets.resolve(page).toString(),
          'assets': assets.toString(),
          'agent': action == null
              ? null
              : {
                  'label': action['label'],
                  'url': base.resolve('agent/instructions').toString(),
                },
          'worker': worker != null && _workers ? cid : null,
          'roomWorker': worker?['room'] != null && _roomWorkers,
          'matchUrl':
              kind == 'g' &&
                  (retained != null || archive?.get(scope, releaseKey) != null)
              ? gameUrl(
                  url,
                  'g',
                  did,
                  key,
                ).resolve('at/$releaseKey/').toString()
              : null,
          'identityOrigin': _workers
              ? Uri.parse(env.text('WORKER_IDENTITY_ORIGIN')!).origin
              : null,
          'allowGuest': worker != null && invoke.allowsGuest(worker),
          'canRetain':
              archive != null &&
              pinned == null &&
              (kind == 'g' || instance.contains('/')),
          'previewProduction': production != null,
          'collections': releaseCollections(worker),
          'hasRules': _caps(worker).any((cap) => cap.startsWith('match.')),
          'requestMethod': request.method,
        });
      }
      if (file == null) return _unavailable(404);
      return await _serveFile(
        request,
        file,
        storageDid,
        storagePds,
        retained == null ? null : archive,
        scope,
        releaseKey,
      );
    } catch (error) {
      stderr.writeln('Game release unavailable: $error');
      return _unavailable(502);
    }
  }

  Future<HostJson?> _actionRecord(HostJson? ref) async {
    final uri = ref?['uri'];
    if (uri is! String || !validRecordCid(ref?['cid'])) return null;
    final match = _action.firstMatch(uri);
    if (match == null || !validDid(match[1]) || ['.', '..'].contains(match[3])) {
      return null;
    }
    final actor = match[1]!;
    final pds = await publisherPds(actor, env.publicTransport);
    final row = await _record(pds, actor, match[2]!, match[3]!);
    return row?['cid'] == ref?['cid'] ? {'actor': actor, 'row': row} : null;
  }

  Future<HostResponse> _readiness(
    Json? worker,
    String cid,
    String scope,
    Future<Uint8List> Function(String) wasm,
  ) async {
    if (worker?['room'] != null &&
        !await invoke.validateRoomWorker(
          env,
          await wasm(worker!['module'] as String),
        )) {
      return _unavailable(503);
    }
    final caps = _caps(worker);
    final names = caps
        .where((value) => value.startsWith('provider:'))
        .map((value) => value.substring(9))
        .toSet();
    final rules = caps.any((value) => value.startsWith('match.'));
    final collections = releaseCollections(worker);
    final missing = <String>[];
    var referee = false;
    if (names.isNotEmpty || rules || collections.isNotEmpty) {
      if (!_workers) return _unavailable(503);
      final executor = Uri.parse(
        env.text('WORKER_EXECUTOR_URL')!,
      ).resolve('/profiles');
      final reply = await fetchWithoutRedirects(
        executor,
        method: 'POST',
        timeout: const Duration(seconds: 5),
        headers: {
          'authorization': 'Bearer ${env.text('WORKER_EXECUTOR_TOKEN')}',
          'content-type': 'application/json',
        },
        bodyText: jsonEncode({'scope': scope, 'release': cid}),
        transport: env.transport,
      );
      if (!reply.ok) return _unavailable(503);
      final config = object(jsonDecode(utf8.decode(await _bytes(reply, 8192))));
      final enabled = config['enabled'] as List,
          approved = config['collections'] as List? ?? [];
      missing.addAll(names.where((value) => !enabled.contains(value)));
      missing.addAll(collections.where((value) => !approved.contains(value)));
      referee = config['referee'] != null && config['referee'] != false;
    }
    return _data({
      'release': cid,
      'missing': missing,
      'needsReferee': rules && !referee,
    });
  }

  Future<HostResponse> _serveFile(
    HostRequest request,
    Json file,
    String did,
    String? pds,
    ReleaseArchive? archive,
    String scope,
    String release,
  ) async {
    final cid = _cid(file), size = _size(file);
    final headers = {
      ..._cors,
      'content-type':
          _mime[(file['path'] as String).toLowerCase().split('.').last] ??
          'application/octet-stream',
      'content-length': '$size',
      'x-content-type-options': 'nosniff',
      'cross-origin-opener-policy': 'same-origin',
      'cross-origin-embedder-policy': 'require-corp',
      'referrer-policy': 'no-referrer',
      'cross-origin-resource-policy': 'cross-origin',
      'content-security-policy':
          "sandbox allow-scripts allow-pointer-lock; frame-ancestors 'none'; object-src 'none'; form-action 'none'; base-uri 'none'",
      'origin-agent-cluster': '?1',
    };
    if (request.method == 'HEAD') {
      return HostResponse(200, headers: headers);
    }
    final Uint8List? bytes;
    if (archive != null) {
      bytes = archive.bytes(scope, release, cid);
    } else {
      final blob = await _rpc(pds!, 'com.atproto.sync.getBlob', {
        'did': did,
        'cid': cid,
      });
      if (!blob.ok) return _unavailable(blob.status == 404 ? 404 : 502);
      bytes = await _bytes(blob, size);
    }
    if (bytes == null || bytes.length != size || fileCid(bytes) != cid) {
      return _unavailable(502);
    }
    return HostResponse(200, bytes: bytes, headers: headers);
  }
}

HostResponse _agent(
  Uri base,
  Json action,
  String route,
  String did,
  String method,
  String publisher,
) {
  final client = base.resolve('agent/oauth-client.json');
  final metadata = route.endsWith('.json');
  final String body;
  if (metadata) {
    body = jsonEncode({
      'client_id': client.toString(),
      'client_name': "${action['label']} · $did",
      'client_uri': base.toString(),
      'application_type': 'web',
      'redirect_uris': [base.resolve('/api/agent-auth/callback').toString()],
      'grant_types': ['authorization_code', 'refresh_token'],
      'response_types': ['code'],
      'token_endpoint_auth_method': 'none',
      'dpop_bound_access_tokens': true,
      'scope': [
        'atproto',
        'repo:${action['collection']}?action=create',
        for (final type in action['blobTypes'] as List) 'blob:$type',
      ].join(' '),
    });
  } else {
    final name = (action['instructions'] as String)
        .split('/')
        .map(Uri.encodeComponent)
        .join('/');
    final instructions = base.resolve('files/$name');
    body = [
      action['label'],
      'Published by $did',
      '',
      'Read the game developer’s design instructions at $instructions',
      'Prepare the record and files in your workspace, then follow the Livefire publishing instructions at $publisher/agents/publish/instructions.txt',
      'Use this release’s OAuth client URL: $client',
      "The record collection is ${action['collection']}. Return the published URI and CID to the player.",
    ].join('\n');
  }
  return HostResponse(
    200,
    text: method == 'HEAD' ? null : body,
    headers: {
      ..._cors,
      'x-content-type-options': 'nosniff',
      'content-type': metadata
          ? 'application/json'
          : 'text/plain; charset=utf-8',
    },
  );
}
