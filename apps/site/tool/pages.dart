import 'dart:js_interop';

@JS('__livefireModule')
external set _module(JSObject value);

@JS('URL')
extension type _Url._(JSObject _) implements JSObject {
  external factory _Url(String url);
  external String get origin;
  external JSObject get searchParams;
}

@JS('Response')
extension type _Response._(JSObject _) implements JSObject {
  external factory _Response(JSAny? body, JSObject options);
  external static _Response json(JSObject data, JSObject options);
  external bool get ok;
  external JSAny? get body;
  external _Headers get headers;
}

extension type _Headers(JSObject _) implements JSObject {
  external String? get(String name);
  external void set(String name, String value);
  external void delete(String name);
}

extension type _Request(JSObject _) implements JSObject {
  external String get url;
  external String get method;
  external _Headers get headers;
}

extension type _Context(JSObject _) implements JSObject {
  external _Request get request;
  external _Env get env;
  external _Params get params;
  external JSPromise<_Response> next();
}

extension type _Params(JSObject _) implements JSObject {
  external String? get action;
  external JSArray<JSString>? get path;
}

extension type _Assets(JSObject _) implements JSObject {
  external JSPromise<_Response> fetch(String url);
}

extension type _Env(JSObject _) implements JSObject {
  external _Assets get ASSETS;
  external JSAny? get PUBLISHERS;
}

extension type _Services(JSObject _) implements JSObject {
  external JSPromise<_Response> directoryPage(
    JSAny? db,
    JSObject params,
    _Env env,
  );
  external JSPromise<_Response> gameDetail(
    JSAny? db,
    String did,
    String key,
    _Env env,
  );
  external JSPromise<_Response> syncGame(
    JSAny? db,
    String did,
    String key,
    _Env env,
  );
  external JSPromise<JSString> renderDirectory(_Url url, JSFunction read);
  external _Response rewriteDirectory(_Response page, String html);
  external JSPromise<_Response> handleAuth(
    _Request request,
    _Env env,
    String? action,
  );
  external JSPromise<_Response> handleHandoff(
    _Request request,
    String? action,
    JSAny? db,
  );
  external JSPromise<_Response> assetUpload(
    _Request request,
    _Env env,
    JSArray<JSString> path,
  );
}

JSObject _options(int status, [Map<String, String>? headers]) =>
    {'status': status, 'headers': ?headers}.jsify() as JSObject;

@JSExport()
class _Pages {
  _Pages(this._services);
  final _Services _services;

  JSPromise<_Response> notFound(_Context ctx) => (() async {
    final target = Uri.parse(ctx.request.url).resolve('/404.html');
    final page = await ctx.env.ASSETS.fetch(target.toString()).toDart;
    return _Response(
      ctx.request.method == 'HEAD' ? null : page.body,
      _options(404, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
      }),
    );
  })().toJS;

  JSPromise<_Response> index(_Context ctx) => (() async {
    final pendingPage = ctx.next().toDart;
    final pendingDirectory = _services
        .renderDirectory(
          _Url(ctx.request.url),
          ((_Url url) => _services.directoryPage(
            ctx.env.PUBLISHERS,
            url.searchParams,
            ctx.env,
          )).toJS,
        )
        .toDart;
    final (page, directory) = await (pendingPage, pendingDirectory).wait;
    if (!page.ok) return page;
    final response = _services.rewriteDirectory(page, directory.toDart);
    response.headers.set('Cache-Control', 'no-store');
    response.headers.delete('ETag');
    return response;
  })().toJS;

  JSPromise<_Response> publisherAuth(_Context ctx) =>
      _services.handleAuth(ctx.request, ctx.env, ctx.params.action);

  JSPromise<_Response> agentAuth(_Context ctx) => _services.handleHandoff(
    ctx.request,
    ctx.params.action,
    ctx.env.PUBLISHERS,
  );

  JSPromise<_Response> assets(_Context ctx) => _services.assetUpload(
    ctx.request,
    ctx.env,
    ctx.params.path ?? <JSString>[].toJS,
  );

  JSPromise<_Response> games(_Context ctx) => (() async {
    final request = ctx.request,
        url = _Url(ctx.request.url),
        db = ctx.env.PUBLISHERS;
    List<String> path;
    try {
      path = [
        for (final segment in ctx.params.path?.toDart ?? <JSString>[])
          Uri.decodeComponent(segment.toDart),
      ];
    } on FormatException {
      return _Response(null, _options(400));
    } on ArgumentError {
      return _Response(null, _options(400));
    }
    try {
      if (request.method == 'GET') {
        if (path.isEmpty) {
          return await _services
              .directoryPage(db, url.searchParams, ctx.env)
              .toDart;
        }
        if (path.length == 2) {
          return await _services
              .gameDetail(db, path[0], path[1], ctx.env)
              .toDart;
        }
      }
      if (path.length == 2 &&
          request.method == 'POST' &&
          request.headers.get('Origin') == url.origin) {
        return await _services.syncGame(db, path[0], path[1], ctx.env).toDart;
      }
      return _Response(null, _options(405));
    } catch (_) {
      return _Response.json(
        {
              'error':
                  'The publisher repository or directory is temporarily unavailable.',
            }.jsify()
            as JSObject,
        _options(503),
      );
    }
  })().toJS;
}

void main() {
  _module = ((_Services services) => createJSInteropWrapper(
    _Pages(services),
  )).toJS;
}
