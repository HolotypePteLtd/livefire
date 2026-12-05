import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

import 'browser_ui.dart';
import 'browser_transport.dart';
import 'dart:async';

@JS('livefirePublisherOAuth')
external _OAuth? get _oauth;

extension type _OAuth(JSObject _) implements JSObject {
  external JSPromise<JSAny?> connect(String handle, bool idea);
  external JSPromise<_OAuthSession?> resume();
}

extension type _OAuthSession(JSObject _) implements JSObject {
  external JSPromise<web.Response> fetch(String path, web.RequestInit init);
  external JSPromise<JSAny?> signOut();
  external _OAuthIdentity get who;
  external bool get idea;
}

extension type _OAuthIdentity(JSObject _) implements JSObject {
  external String get did;
  external String get handle;
  external String get pdsUrl;
}

class PublisherIdentity {
  const PublisherIdentity(
    this.did,
    this.handle,
    this.pds, {
    this.external = false,
  });
  final String did, handle;
  final Uri pds;
  final bool external;
}

class PublisherAccounts {
  PublisherAccounts({
    required this.useRepository,
    required this.clearRepository,
    required this.onSignedIn,
  });

  final void Function(PublisherIdentity who, AuthorizedFetch fetch)
  useRepository;
  final void Function() clearRepository;
  final void Function(PublisherAccounts account) onSignedIn;
  PublisherIdentity? _current;
  Future<void> Function()? _signOut;
  Future<_OAuth>? _oauthLoad;
  var _managed = false, _linking = false, _leaving = false;

  PublisherIdentity get current => _current!;

  PublisherIdentity authorize(String? owner) {
    final identity = _current;
    if (identity == null) {
      throw const PublishingException('Sign in to your publisher account.');
    }
    if (owner != null && owner.isNotEmpty && owner != identity.did) {
      throw const PublishingException(
        'Sign out and sign in to the account that owns this listing.',
      );
    }
    return identity;
  }

  Future<Json> _api(String action, [Json? data]) async {
    final response = await web.window
        .fetch(
          '/api/publisher/$action'.toJS,
          web.RequestInit(
            method: data == null ? 'GET' : 'POST',
            credentials: 'same-origin',
            cache: 'no-store',
            headers:
                {if (data != null) 'Content-Type': 'application/json'}.jsify()
                    as web.HeadersInit,
            body: data == null ? null : jsonEncode(data).toJS,
          ),
        )
        .toDart;
    final result = object(jsonDecode((await response.text().toDart).toDart));
    if (!response.ok) {
      throw PublishingException(
        result['error'] as String? ?? 'Publisher sign-in is unavailable.',
      );
    }
    return result;
  }

  Future<_OAuth> _loadOAuth() => _oauthLoad ??= _load();
  Future<_OAuth> _load() async {
    final loaded = _oauth;
    if (loaded != null) return loaded;
    final script = web.HTMLScriptElement()
      ..type = 'module'
      ..src = Uri.base.resolve('oauth.mjs').toString();
    final finished = script.onLoad.first;
    final failed = script.onError.first.then<_OAuth>((_) {
      throw const PublishingException('Publisher sign-in is unavailable.');
    });
    web.document.head!.appendChild(script);
    return Future.any([
      failed,
      finished.then(
        (_) =>
            _oauth ??
            (throw const PublishingException(
              'Publisher sign-in is unavailable.',
            )),
      ),
    ]);
  }

  void _status(Object error) {
    el(
      _current != null && el('accountGate').isHidden
          ? 'choiceStatus'
          : 'loginStatus',
    ).textContent = error is String
        ? error
        : message(error);
  }

  bool get _idea => Uri.base.queryParameters['start'] == 'idea';

  Future<void> _guard(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      _status(error);
    }
  }

  void mount() {
    for (final (id, field) in [
      ('atLogin', 'atHandle'),
      ('publisherChoice', 'publisherHandle'),
    ]) {
      listen(el(id), 'submit', (event) async {
        event.preventDefault();
        final button = Ui(el(id).querySelector('button')!);
        button.disabled = true;
        try {
          _status('Opening your account provider…');
          await (await _loadOAuth()).connect(el(field).value, _idea).toDart;
        } catch (error) {
          _status(error);
          button.disabled = false;
        }
      });
    }
    listen(el('changePublisher'), 'click', (_) {
      final choice = el('publisherChoice');
      choice.isHidden = !choice.isHidden;
      if (!choice.isHidden) el('publisherHandle').focus();
    });
    listen(
      el('useHosted'),
      'click',
      (_) => _guard(() async {
        await _api('preference', {'did': null});
        await _signOut?.call();
        web.window.location.reload();
      }),
    );
    listen(el('accountOut'), 'click', (_) async {
      if (_leaving) return;
      _leaving = true;
      try {
        if (_managed) await _api('logout', {});
        await _signOut?.call();
        clearRepository();
        _current = null;
        web.window.location.reload();
      } catch (error) {
        _leaving = false;
        el('publisherChoice').isHidden = false;
        _status(error);
      }
    });
    unawaited(_guard(_startLogins));
  }

  void _activate(
    PublisherIdentity who,
    Future<web.Response> Function(String, web.RequestInit) send, {
    bool idea = false,
    Future<void> Function()? signOut,
  }) {
    el('useHosted').isHidden = !_managed || !who.external;
    useRepository(who, (endpoint, method, type, bytes) async {
      if (endpoint.origin != who.pds.origin ||
          !RegExp(
            r'^/xrpc/com\.atproto\.repo\.(getRecord|createRecord|putRecord|deleteRecord|uploadBlob)$',
          ).hasMatch(endpoint.path)) {
        throw const PublishingException('Unexpected publishing endpoint.');
      }
      final response = await send(
        endpoint.path + (endpoint.hasQuery ? '?${endpoint.query}' : ''),
        web.RequestInit(
          method: method,
          redirect: 'error',
          credentials: 'omit',
          headers:
              {if (type.isNotEmpty) 'Content-Type': type}.jsify()
                  as web.HeadersInit,
          body: method == 'GET' ? null : bytes,
        ),
      );
      if (who.external && (response.status == 401 || response.status == 403)) {
        el('publisherChoice').isHidden = false;
        el('publisherHandle').value = who.did;
        el('choiceStatus').textContent =
            'Reconnect this publisher to renew permission, then retry.';
      }
      return response;
    });
    _signOut = signOut;
    if (idea) web.window.history.replaceState(null, '', '?start=idea');
    _current = who;
    el('accountStatus').textContent =
        'Publishing as ${who.handle.isEmpty ? who.did : '@${who.handle}'}';
    el('accountSummary').textContent = who.did;
    el('accountGate').isHidden = true;
    el('publisherView').isHidden = false;
    onSignedIn(this);
  }

  Future<void> _startHosted([String? handle]) async {
    Future<Json> get() => _api('repository', {
      if (handle != null && handle.isNotEmpty) 'handle': handle,
    });
    var keys = await get();
    final did = keys['did'] as String;
    final pdsUrl = keys['pdsUrl'] as String;
    final who = PublisherIdentity(
      did,
      keys['handle'] as String? ?? '',
      Uri.parse(pdsUrl),
    );
    _activate(who, (path, init) async {
      Future<web.Response> send() {
        final headers = web.Headers(init.headers);
        headers.set('Authorization', 'Bearer ${keys['accessJwt']}');
        init.headers = headers;
        return web.window
            .fetch(who.pds.resolve(path).toString().toJS, init)
            .toDart;
      }

      var response = await send();
      if (response.status == 401) {
        final renewed = await get();
        if (renewed['did'] != did || renewed['pdsUrl'] != pdsUrl) {
          throw const PublishingException('Sign in again to this publisher.');
        }
        keys = renewed;
        response = await send();
      }
      return response;
    });
  }

  Future<void> _startLogins() async {
    Json options;
    try {
      options = await _api('session');
    } catch (_) {
      options = {};
    }
    _managed = options['signedIn'] == true;
    el('useHosted').isHidden = true;
    final providers = (options['providers'] as List? ?? const [])
        .cast<String>();
    final email = el('emailForm');
    for (final provider in providers) {
      final button = web.HTMLButtonElement()
        ..className = 'secondary'
        ..textContent =
            'Continue with ${const {'google': 'Google', 'github': 'GitHub', 'email': 'email'}[provider]}';
      listen(
        button,
        'click',
        (_) => _guard(() async {
          if (provider == 'email') {
            email.isHidden = false;
            el('loginEmail').focus();
            return;
          }
          final result = await _api('start', {
            'provider': provider,
            'link': _linking,
            'idea': _idea,
          });
          web.window.location.assign(result['url'] as String);
        }),
      );
      el('providerButtons').appendChild(button);
    }
    listen(email, 'submit', (event) async {
      event.preventDefault();
      final button = Ui(email.querySelector('button')!);
      button.disabled = true;
      try {
        final address = el('loginEmail'), code = el('loginCode');
        if ((code as web.HTMLInputElement).disabled) {
          await _api('email', {'email': address.value, 'link': _linking});
          address.readOnly = true;
          code.disabled = false;
          Ui(code.closest('label')!).isHidden = false;
          button.textContent = 'Verify code';
          code.focus();
        } else {
          await _api('verify', {'email': address.value, 'code': code.value});
          web.window.location.reload();
        }
      } catch (error) {
        _status(error);
      } finally {
        button.disabled = false;
      }
    });
    el('linkLogin').isHidden = !_managed || providers.isEmpty;
    listen(el('linkLogin'), 'click', (_) {
      _linking = true;
      el('providerButtons').isHidden = false;
      el('publisherView').isHidden = true;
      el('accountGate').isHidden = false;
      el('hostedSetup').isHidden = el('resumeHosted').isHidden =
          el('atLogin').isHidden = true;
      el('accountTitle').textContent = 'Add a sign-in method';
      _status('Verify the new login to use it with this Livefire account.');
      final back = web.HTMLButtonElement()
        ..className = 'text'
        ..textContent = 'Back to publisher';
      listen(back, 'click', (_) => web.window.location.reload());
      el('providerButtons').appendChild(back);
    });
    listen(el('hostedSetup'), 'submit', (event) async {
      event.preventDefault();
      final button = Ui(el('hostedSetup').querySelector('button')!);
      button.disabled = true;
      await _guard(() async {
        await _api('preference', {'did': null});
        await _startHosted(el('hostedHandle').value.trim());
      });
      button.disabled = false;
    });
    listen(
      el('resumeHosted'),
      'click',
      (_) => _guard(() async {
        await _api('preference', {'did': null});
        await _startHosted();
      }),
    );

    final params = Uri.base.queryParameters;
    if (params.containsKey('login_error')) {
      _status('Sign-in was canceled or expired. Try again.');
    }
    final callback =
        params.containsKey('state') &&
        (params.containsKey('code') || params.containsKey('error'));
    _OAuthSession? external;
    try {
      external = await (await _loadOAuth()).resume().toDart;
    } catch (error) {
      _status(error);
      if (callback) return;
    }
    if (external != null &&
        (!_managed ||
            callback ||
            options['preferredDid'] == external.who.did)) {
      final who = external.who;
      if (_managed && callback) await _api('preference', {'did': who.did});
      _activate(
        PublisherIdentity(
          who.did,
          who.handle,
          Uri.parse(who.pdsUrl),
          external: true,
        ),
        (path, init) => external!.fetch(path, init).toDart,
        idea: external.idea,
        signOut: () async {
          await external!.signOut().toDart;
        },
      );
    } else if (_managed) {
      el('providerButtons').isHidden = true;
      final preferred = options['preferredDid'] as String?;
      if (preferred != null && preferred.isNotEmpty) {
        el('atHandle').value = preferred;
        _status(
          'Authorize your publishing account on this device, or use your Livefire publisher.',
        );
      }
      if (options['hostedDid'] != null && preferred == null) {
        await _startHosted();
      } else if (options['hostedDid'] != null) {
        el('resumeHosted').isHidden = false;
      } else {
        el('hostedSetup').isHidden = false;
      }
    }
  }
}
