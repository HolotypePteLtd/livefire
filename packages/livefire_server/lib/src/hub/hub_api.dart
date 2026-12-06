/// The hub's HTTP surface: the public directory API (`/v1/games`,
/// `/v1/games/{did}/{rkey}`, `/v1/activity`) and the hub page (`/hub/`),
/// all served by the node. Reads only — publishing is a write to the
/// developer's own repository (the SDK's `HubPublisher`), which the node
/// sees on the firehose.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:atproto/firehose.dart';

import '../node_store.dart';
import '../room_supervisor.dart';
import 'directory.dart';
import 'hub_assets.dart';

export 'directory.dart';

/// Connects to an AT Protocol `com.atproto.sync.subscribeRepos` WebSocket
/// endpoint and decodes frames via `package:atproto`'s [SyncSubscribeReposAdaptor].
Future<FirehoseConnection> connectFirehose(
  Uri endpoint, {
  int? cursor,
}) async {
  final uri = endpoint.replace(
    queryParameters: {if (cursor != null) 'cursor': '$cursor'},
  );
  final url = cursor == null
      ? uri.toString().replaceFirst(RegExp(r'\?$'), '')
      : uri.toString();
  final socket = await WebSocket.connect(
    url,
    headers: {'User-Agent': 'livefire-hub/0.1'},
  ).timeout(const Duration(seconds: 20));
  final stream = socket
      .where((event) => event is List<int>)
      .map((event) => const SyncSubscribeReposAdaptor().execute(event));
  return FirehoseConnection(stream, close: socket.close);
}

/// The games hub, wired: the directory (its tables in the node's store), the
/// firehose consumer filling it, and the HTTP surface. [source] is the PDS
/// origin the records are seen on — where their blobs are fetched from.
final class GamesHub {
  GamesHub._(this.directory, this.firehose, this.api);

  final GameDirectory directory;
  final Firehose firehose;
  final HubApi api;

  /// [firehoseUrl] is the WebSocket XRPC endpoint to consume
  /// (`wss://host/xrpc/com.atproto.sync.subscribeRepos`); [source] the PDS
  /// origin those records live on.
  factory GamesHub.open({
    required NodeStore store,
    required RoomSupervisor supervisor,
    required Uri firehoseUrl,
    required Uri source,
    String? docsUrl,
    void Function(String message)? log,
  }) {
    final directory = GameDirectory(store.db, source: source.toString());
    final firehose = Firehose(
      connect: (cursor) => connectFirehose(firehoseUrl, cursor: cursor),
      cursorStore: directory,
      flushEveryEvents: 1,
      onError: (error, _) => log?.call('firehose: $error'),
    );
    unawaited(
      firehose.start((message) async {
        if (message.isCommit) await directory.onCommit(message.commit!);
      }),
    );
    return GamesHub._(
      directory,
      firehose,
      HubApi(
        directory: directory,
        supervisor: supervisor,
        docsUrl: docsUrl,
        log: log,
      ),
    );
  }

  /// The HTTP routes; false for paths that are not the hub's.
  Future<bool> handle(HttpRequest request) => api.handle(request);

  Future<void> close() => firehose.stop();
}

class HubApi {
  HubApi({
    required this.directory,
    required this.supervisor,
    this.docsUrl,
    this.log,
  });

  final GameDirectory directory;
  final RoomSupervisor supervisor;

  /// Where the "publish your game" instructions live (the docs site); the
  /// hub page links there when set.
  final String? docsUrl;
  final void Function(String message)? log;

  /// Handles `/v1/games*`, `/v1/activity` and `/hub*`; false for the rest.
  Future<bool> handle(HttpRequest request) async {
    final path = request.uri.path;
    final segments = request.uri.pathSegments;
    if (path == '/v1/games' ||
        path == '/v1/activity' ||
        (segments.length >= 2 &&
            segments[0] == 'v1' &&
            segments[1] == 'games')) {
      if (request.method == 'OPTIONS') {
        request.response.statusCode = 204;
        request.response.headers.set('Access-Control-Allow-Origin', '*');
        request.response.headers.set('Access-Control-Allow-Methods', 'GET');
        await request.response.close();
        return true;
      }
      try {
        await _api(request, segments);
      } catch (error) {
        log?.call('request failed: $error');
        try {
          await _error(request, 500, 'internal', 'internal error');
        } on StateError {
          /* already answered */
        }
      }
      return true;
    }
    if (path == '/hub' || path == '/hub/') {
      if (request.method != 'GET') return false;
      await _html(request, hubPageHtml(docsUrl), 'text/html; charset=utf-8');
      return true;
    }
    if (path == '/hub/app.js' && request.method == 'GET') {
      await _html(request, hubAppJs, 'text/javascript; charset=utf-8');
      return true;
    }
    if (path == '/hub/hub.css' && request.method == 'GET') {
      await _html(request, hubCss, 'text/css; charset=utf-8');
      return true;
    }
    return false;
  }

  Future<void> _api(HttpRequest request, List<String> segments) async {
    final q = request.uri.queryParameters;
    final path = request.uri.path;
    if (request.method != 'GET') {
      return _error(request, 405, 'method_not_allowed', 'Use GET.');
    }
    if (path == '/v1/games') {
      final limit = int.tryParse(q['limit'] ?? '') ?? 30;
      final tag = q['tag']?.trim();
      if (tag != null && tag.length > 24) {
        return _error(request, 400, 'invalid_tag', 'Unknown tag.');
      }
      final page = directory.games(
        tag: tag == null || tag.isEmpty ? null : tag,
        limit: limit,
        cursor: q['cursor'],
      );
      final playing = directory.playingNowByGame(supervisor);
      return _json(request, 200, {
        'items': [
          for (final game in page.games)
            game.toJson(playingNow: playing[game.uri] ?? 0),
        ],
        'cursor': ?page.cursor,
      });
    }
    if (path == '/v1/activity') {
      final page = directory.activity(
        limit: int.tryParse(q['limit'] ?? '') ?? 30,
        cursor: q['cursor'],
      );
      return _json(request, 200, {'items': page.items, 'cursor': ?page.cursor});
    }
    if (segments.length == 4) {
      final did = segments[2], rkey = segments[3];
      final game = directory.game(did, rkey);
      if (game == null) {
        return _error(
          request,
          404,
          'not_found',
          directory.tombstoned(did, rkey)
              ? 'This game was unpublished.'
              : 'Unknown game.',
        );
      }
      return _json(request, 200, {
        'game': game.toJson(
          playingNow: directory.playingNow(supervisor, game.uri),
        ),
      });
    }
    return _error(request, 404, 'not_found', 'unknown route');
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    final response = request.response;
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.headers.set('Cache-Control', 'no-store');
    response.headers.set('Access-Control-Allow-Origin', '*');
    response.write(jsonEncode(body));
    await response.close();
  }

  Future<void> _error(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) => _json(request, status, {
    'error': {'code': code, 'message': message},
  });

  Future<void> _html(
    HttpRequest request,
    String body,
    String contentType,
  ) async {
    final response = request.response;
    response.statusCode = 200;
    response.headers.contentType = ContentType.parse(contentType);
    response.headers.set('Cache-Control', 'no-store');
    // Like the panel: no inline script or style, everything from this
    // origin; cover art loads from the PDSes the catalog records live on.
    response.headers.set(
      'Content-Security-Policy',
      "default-src 'self'; script-src 'self'; style-src 'self'; "
          "connect-src 'self'; img-src 'self' data: https: http://localhost:* "
          "http://127.0.0.1:*; frame-ancestors 'none'",
    );
    response.headers.set('X-Content-Type-Options', 'nosniff');
    response.write(body);
    await response.close();
  }
}
