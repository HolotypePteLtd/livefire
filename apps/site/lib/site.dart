library;

import 'dart:convert';
import 'dart:io';

import 'package:livefire_hosting/livefire_hosting.dart';

import 'src/agent_handoff.dart';
import 'src/directory_cards.dart';
import 'src/docs_loader.dart';
import 'src/federated_directory.dart';
import 'src/publisher_auth.dart';
import 'src/site_pages.dart';

export 'src/agent_handoff.dart';
export 'src/directory_cards.dart';
export 'src/docs_loader.dart';
export 'src/federated_directory.dart';
export 'src/publisher_auth.dart';
export 'src/site_pages.dart';

const _types = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.json': 'application/json',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
  '.webp': 'image/webp',
  '.jpg': 'image/jpeg',
  '.woff': 'font/woff',
  '.woff2': 'font/woff2',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/plain; charset=utf-8',
  '.xml': 'application/xml',
  '.wasm': 'application/wasm',
  '.zip': 'application/zip',
};

const _securityHeaders = {
  'content-security-policy': "frame-ancestors 'self'",
  'x-frame-options': 'SAMEORIGIN',
  'x-content-type-options': 'nosniff',
  'referrer-policy': 'strict-origin-when-cross-origin',
};

final _gameList = RegExp(r'^/api/games(?:/(.*))?$');
final _publisher = RegExp(r'^/api/publisher/([a-z-]+)$');
final _handoff = RegExp(r'^/api/agent-auth/([a-z]+)$');

HostHandler createSiteHandler(
  HostEnv env, {
  required DocsCatalog docs,
  required Directory publicDir,
}) {
  final db = env.database!;
  final publicRoot = publicDir.absolute.path;

  Future<HostResponse> handleGames(HostRequest request, String? rest) async {
    final parts = rest == null || rest.isEmpty
        ? const <String>[]
        : rest.split('/').map(Uri.decodeComponent).toList();
    if (parts.isEmpty && request.method == 'GET') {
      return directoryPage(db, request.url.queryParameters, env);
    }
    if (parts.length == 2 && request.method == 'GET') {
      return gameDetail(db, parts[0], parts[1], env);
    }
    if (parts.length == 2 && request.method == 'POST') {
      return syncGame(db, parts[0], parts[1], env);
    }
    return jsonResponse({'error': 'Unknown directory route.'}, 404);
  }

  return (HostRequest request) async {
    final path = request.url.path;

    final gamesMatch = _gameList.firstMatch(path);
    if (gamesMatch != null) return handleGames(request, gamesMatch[1]);

    final pubMatch = _publisher.firstMatch(path);
    if (pubMatch != null) {
      return PublisherAuth(env).handle(request, pubMatch[1]);
    }

    final handoffMatch = _handoff.firstMatch(path);
    if (handoffMatch != null) {
      return handleHandoff(request, handoffMatch[1], db);
    }

    if (request.method != 'GET' && request.method != 'HEAD') {
      return textResponse('Method not allowed', 405, _securityHeaders);
    }

    if (path == '/' || path == '/index.html') {
      String dirHtml;
      try {
        final reply = await directoryPage(
          db,
          directoryQueryParams(request.url),
          env,
        );
        dirHtml = reply.ok
            ? renderDirectoryFromJson(
                request.url,
                hostObject(jsonDecode(await reply.readText()))!,
              )
            : directoryErrorHtml(request.url);
      } catch (_) {
        dirHtml = directoryErrorHtml(request.url);
      }
      final body = await renderSitePage(HomePage(directoryHtml: dirHtml));
      return htmlResponse(
        request.method == 'HEAD' ? '' : body,
        200,
        {..._securityHeaders, 'cache-control': 'no-store'},
      );
    }

    if (path == '/developers' || path == '/developers/') {
      final body = await renderSitePage(const DevelopersPage());
      return htmlResponse(
        request.method == 'HEAD' ? '' : body,
        200,
        _securityHeaders,
      );
    }

    if (path == '/developers/publisher-accounts' ||
        path == '/developers/publisher-accounts/') {
      final body = await renderSitePage(const PublisherAccountsPage());
      return htmlResponse(
        request.method == 'HEAD' ? '' : body,
        200,
        _securityHeaders,
      );
    }

    if (path == '/docs' || path == '/docs/' || path.startsWith('/docs/')) {
      final slug = path
          .replaceFirst(RegExp(r'^/docs/?'), '')
          .replaceFirst(RegExp(r'/$'), '');
      final doc = docs.find(slug);
      if (doc == null) {
        return textResponse('Not found', 404, _securityHeaders);
      }
      final body = await renderSitePage(DocsPage(doc: doc, allDocs: docs.pages));
      return htmlResponse(
        request.method == 'HEAD' ? '' : body,
        200,
        _securityHeaders,
      );
    }

    if (path == '/llms.txt') {
      final origin = env.text('PUBLISHER_ORIGIN') ?? request.url.origin;
      return textResponse(
        request.method == 'HEAD' ? '' : docs.llmsIndex(origin),
        200,
        _securityHeaders,
      );
    }

    // Static assets (including /publish/*, /agents/*, /spec/*, /styles/*, /directory.dart.js)
    final rel = path.endsWith('/') ? '${path}index.html' : path;
    final resolved = File('$publicRoot$rel').absolute;
    if (!resolved.path.startsWith('$publicRoot${Platform.pathSeparator}')) {
      return textResponse('Forbidden', 403, _securityHeaders);
    }
    var target = resolved;
    if (!target.existsSync() && Directory(resolved.path).existsSync()) {
      target = File('${resolved.path}/index.html');
    }
    if (!target.existsSync()) {
      return textResponse('Not found', 404, _securityHeaders);
    }
    final dot = target.path.lastIndexOf('.');
    final ext = dot == -1 ? '' : target.path.substring(dot).toLowerCase();
    final bytes = request.method == 'HEAD' ? null : await target.readAsBytes();
    return HostResponse(
      200,
      bytes: bytes,
      headers: {
        ..._securityHeaders,
        'content-type': _types[ext] ?? 'application/octet-stream',
        'cache-control': ext == '.html' ? 'no-cache' : 'public, max-age=300',
      },
    );
  };
}
