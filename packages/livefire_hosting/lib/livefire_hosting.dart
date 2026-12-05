library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

typedef HostJson = Map<String, Object?>;

@JS('Promise')
extension type _Promise(JSObject _) implements JSObject {
  external static JSPromise<JSAny?> resolve(JSAny? value);
}

Future<JSAny?> hostResult(JSAny? value) => _Promise.resolve(value).toDart;

/// Present exported handlers as native promises with native Error rejections.
JSPromise<T> hostPromise<T extends JSAny?>(Future<T> Function() action) =>
    _HostPromise(
          ((JSFunction resolve, JSFunction reject) {
            unawaited(() async {
              try {
                resolve.callAsFunction(null, await action());
              } catch (error) {
                reject.callAsFunction(null, _HostError(error.toString()));
              }
            }());
          }).toJS,
        )
        as JSPromise<T>;

@JS('Promise')
extension type _HostPromise._(JSObject _) implements JSObject {
  external factory _HostPromise(JSFunction callback);
}

@JS('Error')
extension type _HostError._(JSObject _) implements JSObject {
  external factory _HostError(String message);
}

@JS('Reflect.apply')
external JSAny? _apply(JSFunction fn, JSAny? receiver, JSArray<JSAny?> args);

@JS('fetch')
external JSPromise<web.Response> _hostFetch(
  web.URL url, [
  web.RequestInit? options,
]);

JSPromise<web.Response> hostFetch(String url, [web.RequestInit? options]) =>
    _hostFetch(web.URL(url), options);

@JS('crypto.randomUUID')
external String hostUuid();

@JS('JSON.stringify')
external String? stringify(JSAny? value);

HostJson? hostObject(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : null;

HostJson? jsObject(JSAny? value) {
  if (value.isUndefinedOrNull) return null;
  return hostObject(jsonDecode(stringify(value)!));
}

extension type HostEnv(JSObject value) implements JSObject {
  JSAny? lookup(String name) => value.getProperty<JSAny?>(name.toJS);
  String? text(String name) {
    final raw = lookup(name);
    return raw.isA<JSString>() ? (raw as JSString).toDart : null;
  }

  T? binding<T extends JSAny>(String name) => lookup(name) as T?;

  Future<web.Response> publicFetch(Uri url, web.RequestInit options) =>
      fetchUsing(url, options, binding<JSFunction>('PUBLIC_FETCH'));
}

Future<web.Response> fetchUsing(
  Uri url,
  web.RequestInit options,
  JSFunction? transport,
) {
  if (transport == null) return hostFetch(url.toString(), options).toDart;
  return (transport.callAsFunction(null, web.URL(url.toString()), options)
          as JSPromise<web.Response>)
      .toDart;
}

extension type HostDatabase(JSObject _) implements JSObject {
  external HostStatement prepare(String sql);
  external JSAny? batch(JSArray<HostStatement> statements);

  Future<List<HostDbResult>> runBatch(List<HostStatement> statements) async {
    final result =
        await hostResult(batch(statements.toJS)) as JSArray<HostDbResult>;
    return result.toDart;
  }
}

extension type HostStatement(JSObject value) implements JSObject {
  external JSAny? first([String? column]);
  external JSAny? run();
  external JSAny? all();

  HostStatement bind(List<Object?> args) =>
      _apply(
            value.getProperty<JSFunction>('bind'.toJS),
            value,
            args.map((arg) => arg.jsify()).toList().toJS,
          )
          as HostStatement;

  Future<HostJson?> firstRow() async => jsObject(await hostResult(first()));
  Future<HostDbResult> execute() async =>
      await hostResult(run()) as HostDbResult;
  Future<List<HostJson>> rows() async =>
      (await hostResult(all()) as HostDbResult).rows;
}

extension type HostDbResult(JSObject _) implements JSObject {
  external JSArray<JSObject>? get results;
  external _DbMeta get meta;
  List<HostJson> get rows => [
    for (final value in results?.toDart ?? <JSObject>[]) jsObject(value)!,
  ];
  int get changes => meta.changes;
}

extension type _DbMeta(JSObject _) implements JSObject {
  external int get changes;
}

web.Response jsonResponse(
  Object? value,
  int status, [
  Map<String, String> headers = const {},
]) => web.Response(
  jsonEncode(value).toJS,
  responseOptions(status, {'Content-Type': 'application/json', ...headers}),
);

web.ResponseInit responseOptions(int status, Map<String, String> headers) =>
    web.ResponseInit(
      status: status,
      headers: headers.jsify() as web.HeadersInit,
    );

Future<Uint8List> readBody(web.ReadableStream? stream, int max) async {
  if (stream == null) return Uint8List(0);
  final reader = stream.getReader() as web.ReadableStreamDefaultReader;
  final bytes = BytesBuilder(copy: false);
  try {
    while (true) {
      final chunk = await reader.read().toDart;
      if (chunk.done) return bytes.takeBytes();
      final data = (chunk.value as JSUint8Array).toDart;
      if (bytes.length + data.length > max) {
        await reader.cancel().toDart;
        throw const BodyTooLarge();
      }
      bytes.add(data);
    }
  } finally {
    reader.releaseLock();
  }
}

class BodyTooLarge implements Exception {
  const BodyTooLarge();
}

Future<HostJson?> readObject(web.ReadableStream? stream, int max) async {
  final bytes = await readBody(stream, max);
  return hostObject(jsonDecode(utf8.decode(bytes)));
}

String randomHex(int count, int Function(int) next) => List.generate(
  count,
  (_) => next(256).toRadixString(16).padLeft(2, '0'),
).join();
