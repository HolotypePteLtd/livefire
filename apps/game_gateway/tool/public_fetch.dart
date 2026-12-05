import 'dart:async';
import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

@JS('__livefireModule')
external set _module(JSFunction value);

@JS('String')
external String _string(JSAny? value);

extension type _Node(JSObject _) implements JSObject {
  external _BlockList blockList();
  external bool isIPv4(String input);
  external JSPromise<JSArray<JSString>> resolve4(String host);
  external _Upstream request(JSObject options, JSFunction onResponse);
  external web.ReadableStream toWeb(_Response response);
}

extension type _BlockList(JSObject _) implements JSObject {
  external void addSubnet(String address, int prefix);
  external bool check(String address);
}

extension type _Upstream(JSObject _) implements JSObject {
  external void on(String event, JSFunction listener);
  external void end();
}

extension type _Response(JSObject _) implements JSObject {
  external int get statusCode;
  external JSObject get headers;
  external void destroy();
  external void resume();
}

extension type _Options(JSObject _) implements JSObject {
  external web.AbortSignal? get signal;
}

extension type _AbortSignal(JSObject _) implements JSObject {
  external void throwIfAborted();
}

const _reserved = [
  ('0.0.0.0', 8),
  ('10.0.0.0', 8),
  ('100.64.0.0', 10),
  ('127.0.0.0', 8),
  ('169.254.0.0', 16),
  ('172.16.0.0', 12),
  ('192.0.0.0', 24),
  ('192.0.2.0', 24),
  ('192.88.99.0', 24),
  ('192.168.0.0', 16),
  ('198.18.0.0', 15),
  ('198.51.100.0', 24),
  ('203.0.113.0', 24),
  ('224.0.0.0', 4),
  ('240.0.0.0', 4),
];

@JSExport()
class _PublicFetch {
  _PublicFetch(this.node) {
    for (final (network, bits) in _reserved) {
      _blocked.addSubnet(network, bits);
    }
  }

  final _Node node;
  late final _BlockList _blocked = node.blockList();

  bool publicAddress(String address) =>
      node.isIPv4(address) && !_blocked.check(address);

  JSPromise<web.Response> publicFetch(JSAny? target, [_Options? options]) =>
      hostPromise(() => _read(web.URL(_string(target)), options?.signal));

  Future<web.Response> _read(web.URL url, web.AbortSignal? signal) async {
    if (url.protocol != 'https:' ||
        url.port.isNotEmpty ||
        url.username.isNotEmpty ||
        url.password.isNotEmpty) {
      throw StateError('Public PDS reads require HTTPS on port 443.');
    }
    final addresses = (await node.resolve4(url.hostname).toDart).toDart
        .map((value) => value.toDart)
        .toList();
    if (addresses.isEmpty || !addresses.every(publicAddress)) {
      throw StateError('Non-public repository address.');
    }
    (signal as _AbortSignal?)?.throwIfAborted();

    // Pin the TCP connection to the resolved address while keeping the
    // original hostname for TLS verification and the Host header.
    final result = Completer<web.Response>();
    final upstream = node.request(
      {
            'hostname': addresses.first,
            'servername': url.hostname,
            'agent': false,
            'signal': ?signal,
            'headers': {'host': url.host},
            'path': url.pathname + url.search,
          }.jsify()
          as JSObject,
      ((_Response response) {
        try {
          final status = response.statusCode;
          if (status >= 300 && status < 400) {
            response.destroy();
            throw StateError('Repository redirect refused.');
          }
          final headers = web.Headers();
          for (final field in jsObject(response.headers)!.entries) {
            final value = field.value;
            if (value != null)
              headers.set(
                field.key,
                value is List ? value.join(',') : value.toString(),
              );
          }
          final web.ReadableStream? body;
          if (status == 204) {
            response.resume();
            body = null;
          } else {
            body = node.toWeb(response);
          }
          result.complete(
            web.Response(
              body,
              web.ResponseInit(status: status, headers: headers),
            ),
          );
        } catch (error, stack) {
          if (!result.isCompleted) result.completeError(error, stack);
        }
      }).toJS,
    );
    upstream.on(
      'error',
      ((JSAny? error) {
        if (!result.isCompleted)
          result.completeError(StateError(_string(error)));
      }).toJS,
    );
    upstream.end();
    return result.future;
  }
}

void main() {
  _module = ((_Node node) => createJSInteropWrapper(_PublicFetch(node))).toJS;
}
