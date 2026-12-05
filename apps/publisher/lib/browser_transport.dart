import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

/// Public release reads and scoped asset uploads omit browser cookies.
class ReleaseBrowserClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bytes = await request.finalize().toBytes();
    final reply = await web.window
        .fetch(
          request.url.toString().toJS,
          web.RequestInit(
            method: request.method,
            headers: request.headers.jsify()! as web.HeadersInit,
            body: bytes.isEmpty ? null : bytes.toJS,
            credentials: 'omit',
            redirect: 'error',
            cache: 'no-store',
            signal: web.AbortSignal.timeout(90000),
          ),
        )
        .toDart;
    return _response(reply);
  }
}

typedef AuthorizedFetch =
    Future<web.Response> Function(
      Uri destination,
      String method,
      String contentType,
      JSUint8Array bytes,
    );

/// Delegates AT Protocol authorization to the active browser account adapter.
class RepositoryBrowserClient extends http.BaseClient {
  RepositoryBrowserClient(this.origin, this.fetch);
  final Uri origin;
  final AuthorizedFetch fetch;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.origin != origin.origin ||
        !request.url.path.startsWith('/xrpc/')) {
      throw StateError('Unexpected publishing destination.');
    }
    final bytes = await request.finalize().toBytes();
    final reply = await fetch(
      request.url,
      request.method,
      request.headers['content-type'] ?? '',
      bytes.toJS,
    );
    return _response(reply);
  }
}

http.StreamedResponse _response(web.Response reply) {
  final headers = <String, String>{};
  reply.headers.callMethod<JSAny?>(
    'forEach'.toJS,
    ((String value, String name) {
      headers[name.toLowerCase()] = value;
    }).toJS,
  );
  return http.StreamedResponse(
    _body(reply.body),
    reply.status,
    headers: headers,
  );
}

Stream<List<int>> _body(web.ReadableStream? body) async* {
  if (body == null) return;
  final reader = body.getReader() as web.ReadableStreamDefaultReader;
  var ended = false;
  try {
    while (!ended) {
      final chunk = await reader.read().toDart;
      ended = chunk.done;
      if (!ended) yield (chunk.value as JSUint8Array).toDart;
    }
  } finally {
    if (!ended) {
      try {
        await reader.cancel().toDart;
      } catch (_) {
        /* The source closed. */
      }
    }
    reader.releaseLock();
  }
}
