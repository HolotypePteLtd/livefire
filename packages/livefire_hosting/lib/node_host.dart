// Node host bindings are passed in by the generated module entry point.
import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'livefire_hosting.dart';

extension type NodeHost(JSObject _) implements JSObject {
  external NodeServer createServer(JSFunction handle);
  external NodeDatabase openDatabase(String filename);
  external JSFunction collectArguments(JSFunction callback);
  external JSUint8Array readFileSync(String filename);
  external JSString readTextSync(String filename);
  external JSArray<JSString> readdirSync(String directory);
  external JSPromise<JSString> readText(String filename);
  external JSPromise<NodeStats> stat(String filename);
  external JSObject createReadStream(String filename);
  external web.ReadableStream toWeb(JSObject stream);
  external JSObject fromWeb(web.ReadableStream stream);
  external JSPromise<JSAny?> pipeline(JSObject body, NodeResponse outgoing);
  external String resolve(String first, [String? second]);
  external String extname(String file);
  external String get sep;
  external JSFunction get publicFetch;
}

extension type NodeStats(JSObject _) implements JSObject {
  external bool isDirectory();
  external bool isFile();
  external int get size;
}

extension type NodeServer(JSObject _) implements JSObject {
  external NodeServer once(String event, JSFunction callback);
}

extension type NodeIncoming(JSObject _) implements JSObject {
  external String get url;
  external String get method;
  external web.HeadersInit get headers;
}

extension type NodeResponse(JSObject _) implements JSObject {
  external bool get headersSent;
  external void setHeader(String name, JSAny? value);
  external NodeResponse writeHead(int status);
  external void end();
}

extension type _HeadersWithIterator(JSObject _) implements JSObject {
  external void forEach(JSFunction visit);
}

String httpsOrigin(String? input) {
  final url = input == null ? null : Uri.tryParse(input);
  if (url == null ||
      !url.isScheme('https') ||
      url.host.isEmpty ||
      url.userInfo.isNotEmpty ||
      url.hasQuery ||
      url.hasFragment ||
      (url.path.isNotEmpty && url.path != '/')) {
    throw StateError('Configure an HTTPS origin.');
  }
  return url.origin;
}

NodeServer serveNode(
  NodeHost node,
  String origin,
  Future<web.Response> Function(web.Request, Uri) route, {
  required int errorStatus,
  Map<String, String> headers = const {},
}) => node.createServer(
  ((NodeIncoming incoming, NodeResponse outgoing) {
    unawaited(() async {
      try {
        final path = incoming.url;
        if (!path.startsWith('/') || path.startsWith('//')) {
          outgoing.writeHead(400).end();
          return;
        }
        final url = Uri.parse(origin + path);
        final method = incoming.method;
        final init = web.RequestInit(method: method, headers: incoming.headers);
        if (method != 'GET' && method != 'HEAD') {
          init.body = node.toWeb(incoming);
          (init as JSObject)['duplex'] = 'half'.toJS;
        }
        final response = await route(
          web.Request(url.toString().toJS, init),
          url,
        );
        for (final entry in headers.entries) {
          outgoing.setHeader(entry.key, entry.value.toJS);
        }
        _HeadersWithIterator(response.headers).forEach(
          ((String value, String key) {
            if (key != 'set-cookie') outgoing.setHeader(key, value.toJS);
          }).toJS,
        );
        final cookies = response.headers.getSetCookie();
        if (cookies.toDart.isNotEmpty)
          outgoing.setHeader('set-cookie', cookies);
        outgoing.writeHead(response.status);
        final body = response.body;
        if (body == null) {
          outgoing.end();
        } else {
          await node.pipeline(node.fromWeb(body), outgoing).toDart;
        }
      } catch (_) {
        if (!outgoing.headersSent) outgoing.writeHead(errorStatus);
        outgoing.end();
      }
    }());
  }).toJS,
);

@JS('Reflect.apply')
external JSAny? _apply(JSFunction fn, JSObject receiver, JSArray<JSAny?> args);

extension type NodeDatabase(JSObject _) implements JSObject {
  external void exec(String sql);
  external void close();
  external NodeStatement prepare(String sql);
  void transaction(void Function() mutate) {
    exec('BEGIN IMMEDIATE');
    try {
      mutate();
      exec('COMMIT');
    } catch (_) {
      exec('ROLLBACK');
      rethrow;
    }
  }
}

extension type NodeStatement(JSObject value) implements JSObject {
  external JSArray<JSObject> columns();

  JSAny? invoke(String method, Iterable<JSAny?> args) => _apply(
    value.getProperty<JSFunction>(method.toJS),
    value,
    args.toList().toJS,
  );
  JSObject? get([List<JSAny?> args = const []]) =>
      invoke('get', args) as JSObject?;
  JSAny? run([List<JSAny?> args = const []]) => invoke('run', args);
}

/// Use the same database contract for SQLite on Node and D1 on Cloudflare.
@JSExport()
class NodeDatabaseBinding {
  NodeDatabaseBinding(this.node, this.db);
  final NodeHost node;
  final NodeDatabase db;

  JSObject prepare(String sql) {
    final statement = db.prepare(sql);
    return createJSInteropWrapper(_Bound(db, statement, const []))
      ..['bind'] = node.collectArguments(
        ((JSArray<JSAny?> values) => createJSInteropWrapper(
          _Bound(db, statement, values.toDart),
        )).toJS,
      );
  }

  JSArray<JSObject> batch(JSArray<_Statement> queries) {
    final results = <JSObject>[];
    db.transaction(() {
      for (final query in queries.toDart) {
        results.add(query.run());
      }
    });
    return results.toJS;
  }
}

extension type _Statement(JSObject _) implements JSObject {
  external JSObject run();
}

@JSExport()
class _Bound {
  _Bound(this.db, this.statement, this.args);
  final NodeDatabase db;
  final NodeStatement statement;
  final List<JSAny?> args;

  JSAny? first([String? column]) {
    final row = statement.get(args);
    return column == null ? row : row?.getProperty<JSAny?>(column.toJS);
  }

  JSObject all() => JSObject()..['results'] = statement.invoke('all', args);

  JSObject run() {
    if (statement.columns().toDart.isEmpty) {
      return JSObject()..['meta'] = statement.run(args);
    }
    final rows = all();
    final changes = db.prepare('SELECT changes() AS changes').get();
    return rows..['meta'] = changes;
  }
}
