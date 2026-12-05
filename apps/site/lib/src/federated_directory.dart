import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

web.Response _reply(HostJson value, [int status = 200]) =>
    jsonResponse(value, status, {'Cache-Control': 'no-store'});

Future<({bool hosted, HostJson? game})> _inspect(
  String did,
  String key,
  HostEnv env,
) async {
  final transport = env.binding<JSFunction>('PUBLIC_FETCH');
  final pds = await publisherPds(did, transport);
  if (pds == (env.text('ASSET_PDS_ORIGIN') ?? 'https://pds.example.com')) {
    return (hosted: true, game: null);
  }
  final rpc = Uri.parse(pds)
      .resolve('/xrpc/com.atproto.repo.getRecord')
      .replace(
        queryParameters: {
          'repo': did,
          'collection': catalogCollection,
          'rkey': key,
        },
      );
  final reply = await fetchWithoutRedirects(
    rpc,
    web.RequestInit(signal: web.AbortSignal.timeout(7000)),
    transport,
  );
  const missing = (hosted: false, game: null);
  if (reply.status == 404) return missing;
  final row = hostObject(
    jsonDecode(
      utf8.decode(await publicBytes(reply.body, reply.headers, 128 * 1024)),
    ),
  );
  if (reply.status == 400 && row?['error'] == 'RecordNotFound') return missing;
  if (!reply.ok) throw StateError('Publisher repository unavailable.');
  final uri = 'at://$did/$catalogCollection/$key';
  if (row?['uri'] != uri || !validRecordCid(row?['cid'])) {
    throw StateError('Unexpected repository reply.');
  }
  final value = hostObject(row?['value']);
  final name = value?['name'],
      tagline = value?['tagline'],
      tags = value?['tags'];
  final play = value?['playUrl'];
  final url = play is String ? Uri.tryParse(play) : null;
  if (value?[r'$type'] != catalogCollection ||
      name is! String ||
      name.trim().isEmpty ||
      name.length > 64 ||
      url == null ||
      !url.isScheme('https') ||
      url.host.isEmpty ||
      url.userInfo.isNotEmpty ||
      (tagline != null && (tagline is! String || tagline.length > 160)) ||
      (tags != null &&
          (tags is! List ||
              tags.length > 8 ||
              tags.any((tag) => tag is! String || tag.length > 24)))) {
    return missing;
  }
  String? image(Object? candidate) {
    final blob = hostObject(candidate);
    final cid = hostObject(blob?['ref'])?[r'$link'];
    if (!validBlobCid(cid) ||
        ![
          'image/png',
          'image/jpeg',
          'image/webp',
        ].contains(blob?['mimeType'])) {
      return null;
    }
    return Uri.parse(pds)
        .resolve('/xrpc/com.atproto.sync.getBlob')
        .replace(queryParameters: {'did': did, 'cid': cid as String})
        .toString();
  }

  final pictures = value?['screenshots'];
  return (
    hosted: false,
    game: {
      'uri': uri,
      'did': did,
      'rkey': key,
      'cid': row!['cid'],
      'record': value,
      'name': name,
      'iconUrl': image(value!['icon']),
      'screenshots': [
        if (pictures is List)
          ...pictures.take(8).map(image).whereType<String>(),
      ],
      'playingNow': 0,
    },
  );
}

Future<web.Response> _node(String suffix, HostEnv env) => fetchWithoutRedirects(
  Uri.parse(
    '${env.text('ASSET_NODE_ORIGIN') ?? 'https://node.example.com'}/v1/games$suffix',
  ),
  web.RequestInit(signal: web.AbortSignal.timeout(7500)),
);

String _path(String did, String key) => '/${Uri.encodeComponent(did)}/$key';

Future<web.Response> syncGame(
  HostDatabase db,
  String did,
  String key,
  HostEnv env,
) async {
  if (!validDid(did) || !isTid(key))
    return _reply({'error': 'Invalid game address.'}, 400);
  final prior = await db
      .prepare('SELECT revision FROM external_games WHERE did=? AND rkey=?')
      .bind([did, key])
      .firstRow();
  final result = await _inspect(did, key, env);
  if (result.game != null) {
    await db
        .prepare(
          'INSERT INTO external_games(did,rkey,revision) VALUES(?,?,?) '
          'ON CONFLICT(did,rkey) DO UPDATE SET revision=excluded.revision',
        )
        .bind([did, key, hostUuid()])
        .execute();
  } else if (prior != null) {
    await db
        .prepare(
          'DELETE FROM external_games WHERE did=? AND rkey=? AND revision=?',
        )
        .bind([did, key, prior['revision']])
        .execute();
  }
  return result.hosted
      ? _node(_path(did, key), env)
      : _reply({'game': result.game}, result.game == null ? 404 : 200);
}

String _params(Map<String, String> parameters) =>
    Uri(queryParameters: parameters).toString();

Future<web.Response> directoryPage(
  HostDatabase db,
  web.URLSearchParams query,
  HostEnv env,
) async {
  final cursor = query.get('cursor') ?? '', tag = query.get('tag') ?? '';
  final requested = int.tryParse(query.get('limit') ?? '') ?? 24;
  final limit = (requested == 0 ? 24 : requested).clamp(1, 50);
  if (cursor.length > 512 || tag.length > 24)
    return _reply({'error': 'Invalid directory query.'}, 400);
  final params = {'limit': '$limit', if (tag.isNotEmpty) 'tag': tag};
  if (cursor.startsWith('n.')) {
    if (cursor.length > 2) params['cursor'] = cursor.substring(2);
  } else {
    if (cursor.isNotEmpty &&
        !RegExp(r'^e\.[1-9][0-9]{0,15}$').hasMatch(cursor)) {
      return _reply({'error': 'Invalid cursor.'}, 400);
    }
    final count = min(limit, 8);
    final rows = await db
        .prepare(
          'SELECT seq,did,rkey FROM external_games WHERE seq<? ORDER BY seq DESC LIMIT ?',
        )
        .bind([
          cursor.isEmpty ? 9007199254740991 : int.parse(cursor.substring(2)),
          count + 1,
        ])
        .rows();
    final inspected = await Future.wait(
      rows.take(count).map((row) async {
        try {
          final result = await _inspect(
            row['did'] as String,
            row['rkey'] as String,
            env,
          );
          return result.game;
        } catch (_) {
          return null;
        }
      }),
    );
    final items = [
      for (final game in inspected.whereType<HostJson>())
        if (tag.isEmpty ||
            (hostObject(game['record'])?['tags'] as List?)?.any(
                  (value) =>
                      (value as String).toLowerCase() == tag.toLowerCase(),
                ) ==
                true)
          game,
    ];
    if (rows.length > count)
      return _reply({'items': items, 'cursor': 'e.${rows[count - 1]['seq']}'});
    if (items.length == limit) return _reply({'items': items, 'cursor': 'n.'});
    if (items.isNotEmpty) {
      params['limit'] = '${limit - items.length}';
      final node = await _node(_params(params), env);
      if (!node.ok) return _reply({'items': items, 'cursor': 'n.'});
      final page = hostObject(jsonDecode((await node.text().toDart).toDart))!;
      return _reply({
        'items': [...items, ...page['items'] as List],
        'cursor': _nativeCursor(page['cursor']),
      });
    }
  }
  final response = await _node(_params(params), env);
  if (!response.ok) return response;
  final page = hostObject(jsonDecode((await response.text().toDart).toDart))!;
  return _reply({...page, 'cursor': _nativeCursor(page['cursor'])});
}

String? _nativeCursor(Object? value) =>
    value is String && value.isNotEmpty ? 'n.$value' : null;

Future<web.Response> gameDetail(
  HostDatabase db,
  String did,
  String key,
  HostEnv env,
) async {
  if (!validDid(did) || !isTid(key))
    return _reply({'error': 'Invalid game address.'}, 400);
  final row = await db
      .prepare('SELECT seq FROM external_games WHERE did=? AND rkey=?')
      .bind([did, key])
      .firstRow();
  if (row != null) {
    final result = await _inspect(did, key, env);
    if (!result.hosted)
      return _reply({'game': result.game}, result.game == null ? 404 : 200);
  }
  return _node(_path(did, key), env);
}
