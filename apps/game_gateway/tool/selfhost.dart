import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:livefire_hosting/asset_upload.dart';
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/node_host.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

import '../lib/src/archive.dart';
import '../lib/src/asset_credentials.dart';
import '../lib/src/gateway.dart';
import '../lib/src/shared_room.dart';

@JS('__livefireModule')
external set _module(JSFunction value);

@JS('Object.assign')
external JSObject _assign(JSObject target, JSObject source);

final _upload = RegExp(r'^/api/asset-uploads(?:/([a-z0-9]+))?$');

@JSExport()
class _RoomStorage {
  _RoomStorage(this.db, this.id);
  final NodeDatabase db;
  final String id;

  JSAny? get(String _) {
    final row = jsObject(
      db.prepare('SELECT value FROM rooms WHERE id=?').get([id.toJS]),
    );
    return row == null
        ? null
        : (jsonDecode(row['value'] as String) as Object?).jsify();
  }

  JSPromise<JSAny?> transaction(JSFunction action) => hostPromise(() async {
    while (true) {
      final before = get('game');
      JSAny? next;
      final storage = JSObject()
        ..['get'] = ((String _) => before).toJS
        ..['put'] = ((String _, JSAny? value) {
          next = value;
        }).toJS;
      final result = await hostResult(action.callAsFunction(null, storage));
      if (next == null) return result;
      final value = stringify(next)!.toJS;
      // Commit with a compare-and-swap so concurrent node processes share rooms.
      final change = before == null
          ? db.prepare('INSERT OR IGNORE INTO rooms VALUES(?,?)').run([
              id.toJS,
              value,
            ])
          : db
                .prepare(
                  "UPDATE rooms SET value=? WHERE id=? AND json_extract(value,'\$.version')=?",
                )
                .run([
                  value,
                  id.toJS,
                  ((jsObject(before)!['version']) as int).toJS,
                ]);
      if (jsObject(change)?['changes'] != 0) return result;
    }
  });
}

@JSExport()
class _RoomBinding {
  _RoomBinding(this.db);
  final NodeDatabase db;

  String idFromName(String name) => name;
  JSObject get(String name) {
    final storage =
        createJSInteropWrapper(_RoomStorage(db, name)) as RoomStorage;
    return JSObject()
      ..['fetch'] = ((web.Request request) => hostPromise(
        () => roomRequest(request, storage),
      )).toJS;
  }
}

Future<web.Response> _serve(web.Request request, Uri url, HostEnv env) {
  final upload = _upload.firstMatch(url.path);
  if (upload == null) return Gateway(env).fetch(request);
  return AssetUploads(
    env,
    assetToken,
  ).handle(request, [if (upload[1] != null) upload[1]!]);
}

NodeServer _host(
  NodeHost node,
  String root,
  HostEnv settings,
  JSFunction? supplied,
) {
  final gateway = httpsOrigin(settings.text('GAME_ORIGIN'));
  final publisher = httpsOrigin(settings.text('PUBLISHER_ORIGIN'));
  if (gateway == publisher)
    throw StateError('Use a separate origin for uploaded games.');
  if (!validDid(settings.text('ASSET_DID')))
    throw StateError('Configure the asset account DID.');
  final pds = httpsOrigin(settings.text('ASSET_PDS_ORIGIN'));
  final directory = httpsOrigin(settings.text('ASSET_NODE_ORIGIN'));
  final db = node.openDatabase(settings.text('GAME_DATA')!);
  try {
    db.exec(
      'PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; '
      'CREATE TABLE IF NOT EXISTS rooms(id TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    db.transaction(() {
      if (db
              .prepare(
                "SELECT name FROM sqlite_master WHERE name='asset_uploads'",
              )
              .get() ==
          null) {
        db.exec(
          node
              .readTextSync(
                node.resolve(root, '../site/migrations/0003_asset_uploads.sql'),
              )
              .toDart,
        );
      }
    });
    final archive = createJSInteropWrapper(
      ReleaseArchive(db as ArchiveDatabase, 1 << 30),
    );
    final player = {
      for (final path in ['/player.js', '/player-frame.js'])
        path: node.readFileSync(node.resolve(root, 'public$path')),
    };
    final assets = JSObject()
      ..['fetch'] = ((web.Request request) => hostPromise(
        () async => web.Response(
          request.method == 'HEAD' ? null : player[Uri.parse(request.url).path],
          responseOptions(200, {
            'Content-Type': 'text/javascript',
            'X-Content-Type-Options': 'nosniff',
          }),
        ),
      )).toJS;
    final env = HostEnv(
      _assign(JSObject(), settings)
        ..['GAME_ARCHIVE'] = archive
        ..['PUBLISHER_ORIGIN'] = publisher.toJS
        ..['PUBLIC_FETCH'] = supplied ?? node.publicFetch
        ..['PUBLISHERS'] = createJSInteropWrapper(NodeDatabaseBinding(node, db))
        ..['ASSET_PDS_ORIGIN'] = pds.toJS
        ..['ASSET_NODE_ORIGIN'] = directory.toJS
        ..['GAME_ROOMS'] = createJSInteropWrapper(_RoomBinding(db))
        ..['PLAYER_ASSETS'] = assets,
    );
    return serveNode(
      node,
      gateway,
      (req, url) => _serve(req, url, env),
      errorStatus: 502,
    )..once('close', (() => db.close()).toJS);
  } catch (_) {
    db.close();
    rethrow;
  }
}

void main() {
  _module =
      ((NodeHost node, String root) =>
              ((HostEnv settings, [JSFunction? fetch]) => _host(
                node,
                root,
                settings,
                fetch,
              )).toJS)
          .toJS;
}
