import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

@JS('crypto')
external web.Crypto get _crypto;

late Node node;

/// Utilities for asserting JavaScript host behavior from Dart.
class Node {
  Node(this.api);

  final JSObject api;

  String path(String relative) => api.invoke('path', [relative]).text;
  String read(String path) => api.invoke('readText', [path]).text;
  String readRepo(String relative) => read(path(relative));
  String? env(String key) => api.get('env').object.get(key)?.text;

  Future<JSObject> load(String filename) async =>
      (await api.invoke('load', [filename]).settle).object;

  Future<web.Response> fetch(
    String url, [
    Map<String, Object?>? options,
  ]) async =>
      (await api.invoke('nativeFetch', [url, options]).settle) as web.Response;

  void mockFetch(FutureOr<web.Response> Function(web.URL, JSObject) handler) {
    api.invoke('mockFetch', [
      ((JSAny input, JSObject? init) async {
        final url = api.invoke('url', [input]) as web.URL;
        return await handler(url, init ?? JSObject());
      }).promise2,
    ]);
  }

  void resetFetch() => api.invoke('mockFetch', [null]);
}

extension on Future<web.Response> Function(JSAny, JSObject?) {
  JSFunction get promise2 => ((JSAny a, JSObject? b) => this(a, b).toJS).toJS;
}

extension ObjectInterop on JSObject {
  JSAny? get(String name) => getProperty<JSAny?>(name.toJS);

  JSAny? invoke(String name, [List<Object?> args = const []]) =>
      callMethodVarArgs<JSAny?>(name.toJS, [
        for (final value in args) value.jsify(),
      ]);
}

extension ValueInterop on JSAny? {
  JSObject get object => this as JSObject;
  String get text => (this as JSString).toDart;
  int get integer => (this as JSNumber).toDartInt;
  bool get boolean => (this as JSBoolean).toDart;
  JSFunction get function => this as JSFunction;
  Uint8List get bytes => (this as JSUint8Array).toDart;
  Future<JSAny?> get settle async {
    final value = this;
    if (value.isA<JSPromise>()) return (value as JSPromise<JSAny?>).toDart;
    return value;
  }

  JSAny? call([List<Object?> args = const []]) =>
      object.callMethodVarArgs<JSAny?>('call'.toJS, [
        null,
        for (final arg in args) arg.jsify(),
      ]);
}

void check(String description, FutureOr<void> Function() body) {
  node.api.invoke('test', [
    description,
    {'timeout': 60000},
    (() => _perform(body).toJS).toJS,
  ]);
}

Future<JSAny?> _perform(FutureOr<void> Function() body) async {
  try {
    await body();
    return null;
  } catch (error, stack) {
    throw StateError('$error\n$stack');
  } finally {
    node.resetFetch();
  }
}

void _assert(String method, List<Object?> values) {
  final message = node.api.invoke('assert', [method, values]);
  if (message != null) throw StateError(message.text);
}

void equal(Object? actual, Object? expected) =>
    _assert('strictEqual', [actual, expected]);
void different(Object? actual, Object? expected) =>
    _assert('notStrictEqual', [actual, expected]);
void same(Object? actual, Object? expected) => _assert('deepStrictEqual', [
  actual is Uint8List ? actual.toList() : actual,
  expected is Uint8List ? expected.toList() : expected,
]);
void expect(bool condition, [String? message]) =>
    _assert('ok', [condition, message]);
void matches(String actual, Pattern expected) => expect(
  expected.allMatches(actual).isNotEmpty,
  'Expected $actual to match $expected',
);
void excludes(String actual, Pattern expected) => expect(
  expected.allMatches(actual).isEmpty,
  'Expected $actual to exclude $expected',
);

Future<void> rejects(
  FutureOr<Object?> Function() operation, [
  Pattern? detail,
]) async {
  try {
    await operation();
  } catch (error) {
    if (detail != null) matches(error.toString(), detail);
    return;
  }
  throw StateError('Expected operation to fail');
}

web.Request request(
  String url, {
  String method = 'GET',
  Map<String, String> headers = const {},
  Object? body,
}) => web.Request(
  url.toJS,
  web.RequestInit(
    method: method,
    headers: headers.jsify().object,
    body: switch (body) {
      null => null,
      Uint8List bytes => bytes.toJS,
      _ => jsonEncode(body).toJS,
    },
  ),
);

web.Response json(Object? value, [int status = 200]) => web.Response(
  jsonEncode(value).toJS,
  web.ResponseInit(
    status: status,
    headers: {'Content-Type': 'application/json'}.jsify().object,
  ),
);

web.Response status(int code) =>
    web.Response(null, web.ResponseInit(status: code));
web.Response response(Object body, [int code = 200]) =>
    web.Response(body.jsify(), web.ResponseInit(status: code));

extension ResponseBody on web.Response {
  Future<String> textBody() => text().toDart.then((value) => value.toDart);
  Future<JSAny?> jsonBody() => this.json().toDart;
  Future<Map<String, dynamic>> fields() async =>
      Map<String, dynamic>.from((await jsonBody()).dartify() as Map);
  Future<Uint8List> readBytes() async =>
      (await arrayBuffer().toDart).toDart.asUint8List();
  String get cookie =>
      headers.getSetCookie().toDart.first.toDart.split(';').first;
}

Map<String, dynamic> inputJson(JSObject init) =>
    jsonDecode(init.get('body').text) as Map<String, dynamic>;

Map<String, Object?> didDocument(String did, String pds) => {
  'id': did,
  'service': [
    {
      'id': '#atproto_pds',
      'type': 'AtprotoPersonalDataServer',
      'serviceEndpoint': pds,
    },
  ],
};

class Database {
  Database([String path = ':memory:'])
    : raw = node.api.invoke('open', [path]).object;
  final JSObject raw;

  void exec(String sql) => raw.invoke('exec', [sql]);
  void close() => raw.invoke('close');
  Statement prepare(String sql) =>
      Statement(raw.invoke('prepare', [sql]).object);

  JSObject get d1 => {
    'prepare': ((String sql) => _d1Statement(sql, [])).toJS,
    'batch':
        ((JSArray<JSObject> queries) => queries.toDart
                .map((query) => query.invoke('run'))
                .toList()
                .toJS)
            .toJS,
  }.jsify().object;

  JSObject _d1Statement(String sql, List<JSAny?> args) {
    final stmt = prepare(sql);
    return {
      'bind': node.api.invoke('variadic', [
        ((JSArray<JSAny?> args) => _d1Statement(sql, args.toDart)).toJS,
      ]),
      'first': (() => stmt.get(args)).toJS,
      'all': (() => {'results': stmt.all(args)}.jsify()).toJS,
      'run': (() => {
        'results': stmt.all(args),
        'meta': prepare('SELECT changes() AS changes').get(),
      }.jsify()).toJS,
    }.jsify().object;
  }
}

class Statement {
  Statement(this._raw);
  final JSObject _raw;

  JSAny? get([List<Object?> args = const []]) => _run('get', args);
  JSAny? all([List<Object?> args = const []]) => _run('all', args);
  JSAny? run([List<Object?> args = const []]) => _run('run', args);
  JSAny? _run(String method, List<Object?> args) =>
      node.api.invoke('statement', [_raw, method, args]);
}

Map<String, dynamic> decodedJwtPart(String encoded) =>
    jsonDecode(utf8.decode(base64Url.decode(base64Url.normalize(encoded))))
        as Map<String, dynamic>;

Future<web.CryptoKey> importSigningKey(Map jwk) => _crypto.subtle
    .importKey(
      'jwk',
      jwk.jsify().object,
      {'name': 'ECDSA', 'namedCurve': 'P-256'}.jsify().object,
      false,
      ['verify'.toJS].toJS,
    )
    .toDart;

Future<bool> verifySignature(web.CryptoKey key, String assertion) async {
  final parts = assertion.split('.');
  final signature = base64Url.decode(base64Url.normalize(parts[2]));
  final input = Uint8List.fromList(utf8.encode('${parts[0]}.${parts[1]}'));
  return (await _crypto.subtle
          .verify(
            {'name': 'ECDSA', 'hash': 'SHA-256'}.jsify().object,
            key,
            signature.toJS,
            input.toJS,
          )
          .toDart)
      .boolean;
}

void setMember(JSObject target, String name, JSAny? value) =>
    target.setProperty(name.toJS, value);

JSObject construct(JSFunction constructor, List<Object?> args) =>
    constructor.callAsConstructorVarArgs<JSObject>([
      for (final value in args) value.jsify(),
    ]);

JSFunction globalFetch() => node.api.invoke('currentFetch').function;

class LocalHost {
  LocalHost(this._create, this._settings, this._remote);
  final JSAny? _create;
  final Map<String, Object?> _settings;
  final JSFunction _remote;
  JSObject? _server;
  late String origin;

  Future<void> start() async {
    final server = _create.call([_settings, _remote]).object;
    origin = (await node.api.invoke('listen', [server]).settle).text;
    _server = server;
  }

  Future<void> stop() async {
    if (_server case final server?) {
      _server = null;
      await node.api.invoke('close', [server]).settle;
    }
  }

  Future<web.Response> fetch(String path, [Map<String, Object?>? options]) =>
      node.fetch('$origin$path', options);
}
