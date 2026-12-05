import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart' show hostPromise;
import 'package:livefire_hosting/public_repository.dart' as repo;
import 'package:web/web.dart' as web;

@JS('__livefireModule')
external set _module(JSObject value);

extension type _Body(JSObject _) implements JSObject {
  external web.ReadableStream? get body;
  external web.Headers get headers;
}

@JSExport()
class _Identity {
  JSPromise<JSString> publisherPds(String did, [JSFunction? transport]) =>
      hostPromise(() async => (await repo.publisherPds(did, transport)).toJS);
  JSPromise<JSUint8Array> publicBytes(_Body body, int limit) => repo
      .publicBytes(body.body, body.headers, limit)
      .then((value) => value.toJS)
      .toJS;
  JSPromise<web.Response> fetchWithoutRedirects(
    web.URL url,
    web.RequestInit init, [
    JSFunction? transport,
  ]) => hostPromise(
    () => repo.fetchWithoutRedirects(Uri.parse(url.href), init, transport),
  );
}

void main() => _module = createJSInteropWrapper(_Identity());
