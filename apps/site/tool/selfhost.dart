import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/node_host.dart';
import 'package:web/web.dart' as web;

import '../lib/src/agent_handoff.dart';
import '../lib/src/directory_cards.dart';
import '../lib/src/federated_directory.dart';
import '../lib/src/publisher_auth.dart';

@JS('__livefireModule')
external set _module(JSFunction value);

@JS('Object.assign')
external JSObject _assign(JSObject target, JSObject source);

const _types = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css',
  '.js': 'text/javascript',
  '.mjs': 'text/javascript',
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

const _headers = {
  'Content-Security-Policy': "frame-ancestors 'self'",
  'X-Frame-Options': 'SAMEORIGIN',
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'strict-origin-when-cross-origin',
};
final _migration = RegExp(r'^\d+_\w+\.sql$');
final _gameList = RegExp(r'^/api/games(?:/(.*))?$');
final _publisher = RegExp(r'^/api/publisher/([a-z-]+)$');
final _handoff = RegExp(r'^/api/agent-auth/([a-z]+)$');
final _placeholder = RegExp(r'<div data-directory>.*?</div>', dotAll: true);

class _Site {
  _Site(this.node, this.root, this.env, this.database, this.games);
  final NodeHost node;
  final String root;
  final HostEnv env;
  final HostDatabase database;
  final JSFunction games;

  Future<NodeStats?> _stat(String filename) async {
    try {
      return await node.stat(filename).toDart;
    } catch (_) {
      return null;
    }
  }

  Future<web.Response> route(web.Request request, Uri url) async {
    // Keep the URL pathname encoded until the route's normal decoding step.
    final path = web.URL(request.url).pathname;
    final directory = _gameList.firstMatch(path);
    if (directory != null) {
      return await hostResult(
            games.callAsFunction(
              null,
              {
                'request': request,
                'env': env,
                'params': {
                  if (directory[1] case final String parts)
                    'path': parts.split('/'),
                },
              }.jsify(),
            ),
          )
          as web.Response;
    }
    final publisher = _publisher.firstMatch(path);
    if (publisher != null)
      return PublisherAuth(env).handle(request, publisher[1]);
    final agent = _handoff.firstMatch(path);
    if (agent != null) return handleHandoff(request, agent[1], database);

    if (!['GET', 'HEAD'].contains(request.method)) {
      return web.Response(null, responseOptions(405, const {}));
    }
    var file = node.resolve(root, '.${Uri.decodeComponent(path)}');
    if (file != root && !file.startsWith('$root${node.sep}')) {
      return web.Response(null, responseOptions(404, const {}));
    }
    if (path == '/' && request.method == 'GET') {
      final (page, content) = await (
        node.readText(node.resolve(root, 'index.html')).toDart,
        renderDirectory(
          url,
          (api, _) => directoryPage(
            database,
            web.URL(api.toString()).searchParams,
            env,
          ),
        ),
      ).wait;
      final html = page.toDart.replaceFirstMapped(
        _placeholder,
        (_) => '<div data-directory data-rendered="true">$content</div>',
      );
      return web.Response(
        html.toJS,
        responseOptions(200, {
          'Content-Type': _types['.html']!,
          'Cache-Control': 'no-store',
        }),
      );
    }
    if ((await _stat(file))?.isDirectory() == true)
      file = node.resolve(file, 'index.html');
    final info = await _stat(file);
    if (info == null || !info.isFile()) {
      JSString? page;
      if (request.method != 'HEAD') {
        try {
          page = await node.readText(node.resolve(root, '404.html')).toDart;
        } catch (_) {
          // A custom static installation may omit a 404 page.
        }
      }
      return web.Response(
        page,
        responseOptions(404, {'Content-Type': _types['.html']!}),
      );
    }
    return web.Response(
      request.method == 'HEAD' ? null : node.toWeb(node.createReadStream(file)),
      responseOptions(200, {
        'Content-Type':
            _types[node.extname(file)] ?? 'application/octet-stream',
        'Content-Length': '${info.size}',
      }),
    );
  }
}

NodeServer _start(
  NodeHost node,
  String base,
  JSFunction games,
  HostEnv settings,
  JSFunction? supplied,
) {
  final origin = httpsOrigin(settings.text('PUBLISHER_ORIGIN'));
  final root = node.resolve(
    settings.text('SITE_DIST') ?? node.resolve(base, 'dist'),
  );
  final db = node.openDatabase(settings.text('SITE_DATA')!);
  try {
    db.exec(
      'PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON',
    );
    db.transaction(() {
      db.exec(
        'CREATE TABLE IF NOT EXISTS site_migrations(name TEXT PRIMARY KEY)',
      );
      final applied = db.prepare('SELECT 1 FROM site_migrations WHERE name=?');
      final record = db.prepare('INSERT INTO site_migrations VALUES(?)');
      final migrations = node.resolve(base, 'migrations');
      final files =
          node
              .readdirSync(migrations)
              .toDart
              .map((name) => name.toDart)
              .where(_migration.hasMatch)
              .toList()
            ..sort();
      for (final name in files) {
        if (applied.get([name.toJS]) != null) continue;
        db.exec(node.readTextSync(node.resolve(migrations, name)).toDart);
        record.run([name.toJS]);
      }
    });
    final database =
        createJSInteropWrapper(NodeDatabaseBinding(node, db)) as HostDatabase;
    final env = HostEnv(
      _assign(JSObject(), settings)
        ..['PUBLIC_FETCH'] = supplied ?? node.publicFetch
        ..['PUBLISHERS'] = database,
    );
    final site = _Site(node, root, env, database, games);
    return serveNode(
      node,
      origin,
      site.route,
      errorStatus: 503,
      headers: _headers,
    )..once('close', (() => db.close()).toJS);
  } catch (_) {
    db.close();
    rethrow;
  }
}

void main() {
  _module =
      ((NodeHost host, String root, JSFunction games) =>
              ((HostEnv settings, [JSFunction? fetch]) => _start(
                host,
                root,
                games,
                settings,
                fetch,
              )).toJS)
          .toJS;
}
