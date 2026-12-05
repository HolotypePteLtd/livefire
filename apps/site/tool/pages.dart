import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

import '../lib/src/agent_handoff.dart' as handoff;
import '../lib/src/directory_cards.dart';
import '../lib/src/federated_directory.dart' as directory;
import '../lib/src/publisher_auth.dart';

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

@JS('HTMLRewriter')
extension type _HtmlRewriter._(JSObject _) implements JSObject {
  external factory _HtmlRewriter();
  external _HtmlRewriter on(String selector, JSObject handler);
  external _Response transform(_Response response);
}

extension type _Element(JSObject _) implements JSObject {
  external void setAttribute(String name, String value);
  external _Element setInnerContent(String content, JSObject options);
}

JSObject _options(int status, [Map<String, String>? headers]) =>
    {'status': status, 'headers': ?headers}.jsify() as JSObject;

@JSExport()
class _Pages {
  _Pages(this._upload);
  final JSFunction _upload;

  JSPromise<_Response> missing(_Context ctx) {
    // Pages dispatches the catch-all ahead of the root file route.
    // Fall through to the static asset for the root request.
    if (Uri.parse(ctx.request.url).path == '/') {
      if (ctx.request.method == 'GET') return _index(ctx);
      if (ctx.request.method == 'HEAD') return ctx.next();
    }
    return _notFound(ctx);
  }

  JSPromise<_Response> _notFound(_Context ctx) => (() async {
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

  JSPromise<_Response> _index(_Context ctx) => hostPromise(() async {
    final pendingPage = ctx.next().toDart;
    final pendingDirectory = renderDirectory(
      Uri.parse(ctx.request.url),
      (url, _) => directory.directoryPage(
        ctx.env.PUBLISHERS as HostDatabase,
        web.URL(url.toString()).searchParams,
        ctx.env as HostEnv,
      ),
    );
    final (page, content) = await (pendingPage, pendingDirectory).wait;
    if (!page.ok) return page;
    final response = _HtmlRewriter()
        .on(
          '[data-directory]',
          {
                'element': ((_Element element) {
                  element.setAttribute('data-rendered', 'true');
                  element.setInnerContent(
                    content,
                    {'html': true}.jsify() as JSObject,
                  );
                }).toJS,
              }.jsify()
              as JSObject,
        )
        .transform(page);
    response.headers.set('Cache-Control', 'no-store');
    response.headers.delete('ETag');
    return response;
  });

  JSPromise<web.Response> publisherAuth(_Context ctx) => handleAuth(
    ctx.request as web.Request,
    ctx.env as HostEnv,
    ctx.params.action,
  );

  JSPromise<web.Response> handleAuth(
    web.Request request,
    HostEnv env,
    String? action,
  ) => hostPromise(() => PublisherAuth(env).handle(request, action));

  JSPromise<web.Response> agentAuth(_Context ctx) => handleHandoff(
    ctx.request as web.Request,
    ctx.params.action,
    ctx.env.PUBLISHERS as HostDatabase,
  );

  JSPromise<web.Response> handleHandoff(
    web.Request request,
    String? action,
    HostDatabase db,
  ) => handoff.handleHandoff(request, action, db).toJS;

  JSPromise<_Response> assets(_Context ctx) =>
      _upload.callAsFunction(
            null,
            ctx.request,
            ctx.env,
            ctx.params.path ?? <JSString>[].toJS,
          )
          as JSPromise<_Response>;

  JSPromise<web.Response> directoryPage(
    HostDatabase db,
    web.URLSearchParams params, [
    HostEnv? env,
  ]) => directory.directoryPage(db, params, env ?? HostEnv(JSObject())).toJS;

  JSPromise<web.Response> syncGame(
    HostDatabase db,
    String did,
    String key, [
    HostEnv? env,
  ]) => directory.syncGame(db, did, key, env ?? HostEnv(JSObject())).toJS;

  JSPromise<web.Response> gameDetail(
    HostDatabase db,
    String did,
    String key, [
    HostEnv? env,
  ]) => directory.gameDetail(db, did, key, env ?? HostEnv(JSObject())).toJS;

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
          return await directoryPage(
                db as HostDatabase,
                url.searchParams as web.URLSearchParams,
                ctx.env as HostEnv,
              ).toDart
              as _Response;
        }
        if (path.length == 2) {
          return await gameDetail(
                db as HostDatabase,
                path[0],
                path[1],
                ctx.env as HostEnv,
              ).toDart
              as _Response;
        }
      }
      if (path.length == 2 &&
          request.method == 'POST' &&
          request.headers.get('Origin') == url.origin) {
        return await syncGame(
              db as HostDatabase,
              path[0],
              path[1],
              ctx.env as HostEnv,
            ).toDart
            as _Response;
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
  _module = ((JSFunction upload) => createJSInteropWrapper(
    _Pages(upload),
  )).toJS;
}
