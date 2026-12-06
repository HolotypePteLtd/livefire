import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

const _resolver = String.fromEnvironment(
  'HUB_PDS',
  defaultValue: 'https://pds.example.com',
);

@JS('livefireBrowserOAuthClient')
external JSFunction? get _library;

@JS('livefireBrowserOAuthClient')
extension type _BrowserClient._(JSObject _) implements JSObject {
  external factory _BrowserClient(JSObject options);
  external JSPromise<JSAny?> signInRedirect(String handle, JSObject options);
  external JSPromise<_Restored?> init();
  external _Resolver get identityResolver;
}

extension type _Resolver(JSObject _) implements JSObject {
  external JSPromise<_Identity> resolve(String did);
}

extension type _Identity(JSObject _) implements JSObject {
  external String get handle;
}

extension type _Restored(JSObject _) implements JSObject {
  external _Session get session;
  external String? get state;
}

extension type _Session(JSObject _) implements JSObject {
  external String get did;
  external JSPromise<_Token> getTokenInfo();
  external JSPromise<JSAny?> signOut();
  external JSPromise<web.Response> fetchHandler(
    String path,
    web.RequestInit init,
  );
}

extension type _Token(JSObject _) implements JSObject {
  external String get aud;
  external String get scope;
}

class RestoredPublisher {
  const RestoredPublisher._(this._session, this.handle, this.pds, this.idea);
  final _Session _session;
  final String handle;
  final Uri pds;
  final bool idea;
  String get did => _session.did;
  Future<void> signOut() async => (await _session.signOut().toDart);
  Future<web.Response> fetch(String path, web.RequestInit init) =>
      _session.fetchHandler(path, init).toDart;
}

class BrowserOAuth {
  Future<_BrowserClient>? _client;

  Future<_BrowserClient> _ready() => _client ??= _load();

  Future<_BrowserClient> _load() async {
    if (_library == null) {
      final script = web.HTMLScriptElement()
        ..type = 'module'
        ..src = Uri.base.resolve('oauth.mjs').toString();
      final success = script.onLoad.first;
      final failure = script.onError.first.then<web.Event>((_) {
        throw const PublishingException('Publisher sign-in is unavailable.');
      });
      web.document.head!.appendChild(script);
      await Future.any([success, failure]);
    }
    if (_library == null) {
      throw const PublishingException('Publisher sign-in is unavailable.');
    }
    final response = await web.window
        .fetch(
          Uri.base.resolve('oauth-client.json').toString().toJS,
          web.RequestInit(redirect: 'error'),
        )
        .toDart;
    if (!response.ok) {
      throw const PublishingException(
        'Publisher OAuth metadata is unavailable.',
      );
    }
    final metadata = (await response.json().toDart) as JSObject;
    if ((metadata['scope'] as JSString?)?.toDart != publisherOAuthScope) {
      throw const PublishingException(
        'The publisher OAuth permissions need to match the Livefire SDK.',
      );
    }
    return _BrowserClient(
      {
            'clientMetadata': metadata,
            'handleResolver': _resolver,
            'responseMode': 'query',
          }.jsify()
          as JSObject,
    );
  }

  Future<void> connect(String handle, bool idea) async {
    final client = await _ready();
    await client
        .signInRedirect(
          handle.trim().replaceFirst(RegExp(r'^@'), ''),
          {
                'scope': publisherOAuthScope,
                'state': idea ? 'idea' : 'listing',
              }.jsify()
              as JSObject,
        )
        .toDart;
  }

  Future<RestoredPublisher?> resume() async {
    final client = await _ready();
    final result = await client.init().toDart;
    if (result == null) return null;
    final session = result.session;
    final token = await session.getTokenInfo().toDart;
    final granted = token.scope.split(RegExp(r'\s+')).toSet();
    if (!publisherOAuthScope.split(' ').every(granted.contains)) {
      await session.signOut().toDart;
      throw const PublishingException(
        'Livefire needs permission to write game listings, builds, uploads and asset permissions. Connect again to approve.',
      );
    }
    final identity = await client.identityResolver.resolve(session.did).toDart;
    final handle = identity.handle;
    return RestoredPublisher._(
      session,
      handle == 'handle.invalid' ? '' : handle,
      Uri.parse(token.aud),
      result.state == 'idea',
    );
  }
}
