import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire/livefire.dart' show Es256KeyPair;
import 'package:web/web.dart' as web;

import 'player_browser.dart';

class PlayerAccount {
  PlayerAccount(this.panel, this.workerRequest, this.leaveRoom);

  final web.HTMLElement panel;
  final Future<Message> Function(String, [Message]) workerRequest;
  final void Function() leaveRoom;
  late final _form = panel.querySelector('form')! as web.HTMLFormElement;
  late final _status = panel.querySelector('output')!;
  late final _logout =
      panel.querySelector('[data-logout]')! as web.HTMLButtonElement;
  late final _bindings =
      panel.querySelector('[data-bindings]')! as web.HTMLDetailsElement;
  late final _guest =
      panel.querySelector('[data-guest]') as web.HTMLButtonElement?;
  late final _environment =
      _bindings.querySelector('[data-environment]') as web.HTMLSelectElement?;
  bool get _production => _environment?.value == 'production';

  void mount() {
    listen(
      panel,
      'guest-connected',
      (event) =>
          display(((event as web.CustomEvent).detail as JSString?)?.toDart),
    );
    final guest = _guest;
    if (guest != null) listen(guest, 'click', (_) => _device(guest));
    listen(_form, 'submit', _login);
    listen(
      _logout,
      'click',
      (_) => _statusTask(() async {
        await workerRequest('logout');
        leaveRoom();
        display(null);
      }),
    );

    _button('[data-retain]', () async {
      final result = (await workerRequest('retain'))['result'] as Message;
      _status.textContent = 'Retained release: ${result['url']}';
    });
    _button('[data-revoke-writes]', () async {
      await workerRequest('authority', {
        'production': _production,
        'revoke': true,
      });
      _status.textContent = 'Public collection grants revoked.';
    });
    _button('[data-referee]', () async {
      final result =
          (await workerRequest('authority', {
                'production': _production,
              }))['result']
              as Message;
      _status.textContent = 'Public match referee: ${result['did']}';
    });

    listen(_bindings, 'toggle', (_) => _refreshBindings());
    final env = _environment;
    if (env != null) listen(env, 'change', (_) => _refreshBindings());
    listen(_bindings.querySelector('form')!, 'submit', _saveBinding);
    unawaited(
      _statusTask(() async {
        display((await workerRequest('session'))['did'] as String?);
      }),
    );
  }

  Future<void> _statusTask(Future<void> Function() action) async {
    try {
      await action();
    } catch (error) {
      _status.textContent = error.toString();
    }
  }

  void _button(String selector, Future<void> Function() action) {
    final button = _bindings.querySelector(selector);
    if (button != null) listen(button, 'click', (_) => _statusTask(action));
  }

  void display(String? did) {
    final scope = Uri.base.pathSegments[1];
    _guest?.toggleAttribute('hidden', did != null);
    _form.toggleAttribute('hidden', did != null);
    _logout.toggleAttribute('hidden', did == null);
    _bindings.toggleAttribute(
      'hidden',
      did == null || (did != scope && did != 'did:plc:$scope'),
    );
    _status.textContent = did == null ? 'Signed out.' : 'Signed in as $did';
  }

  Future<void> _device(web.HTMLButtonElement button) async {
    button.disabled = true;
    try {
      const key = 'livefire.worker.identity';
      final storage = web.window.localStorage;
      final saved = storage.getItem(key);
      final pair = saved == null
          ? Es256KeyPair.generate()
          : Es256KeyPair.fromPrivateJwk(jsonDecode(saved) as Message);
      if (saved == null) storage.setItem(key, jsonEncode(pair.privateJwk));
      final publicKey = pair.publicJwk;
      var response = await workerRequest('device', {'publicKey': publicKey});
      if (response['challenge'] case final Map challenge) {
        final nonce = challenge['nonce'] as String;
        response = await workerRequest('device', {
          'publicKey': publicKey,
          'nonce': nonce,
          'assertion': pair.signAssertion(
            did: challenge['did'] as String,
            nonce: nonce,
            now: DateTime.now(),
          ),
        });
      }
      display(response['did'] as String?);
    } catch (error) {
      _status.textContent = error.toString();
    } finally {
      button.disabled = false;
    }
  }

  Future<void> _login(web.Event event) async {
    event.preventDefault();
    final popup = web.window.open('about:blank', '_blank');
    if (popup == null) {
      _status.textContent = 'Allow a sign-in tab and try again.';
      return;
    }
    popup.opener = null;
    final button = _form.querySelector('button')! as web.HTMLButtonElement;
    button.disabled = true;
    try {
      final handle =
          _form.querySelector('[name="handle"]')! as web.HTMLInputElement;
      final result = await workerRequest('login', {
        'handle': handle.value.trim(),
      });
      popup.location.replace(result['authorizationUrl'] as String);
      _status.textContent = 'Complete sign-in in the other tab.';
      for (var i = 0; i < 180; i++) {
        await Future<void>.delayed(const Duration(seconds: 2));
        final status = await workerRequest('poll');
        if (status['did'] case final String did) {
          display(did);
          return;
        }
      }
      throw const GameFailure('Sign-in expired. Try again.');
    } catch (error) {
      _status.textContent = error.toString();
    } finally {
      button.disabled = false;
    }
  }

  Future<void> _refreshBindings() async {
    if (!_bindings.open || _bindings.hasAttribute('hidden')) return;
    await _statusTask(() async {
      final config = await workerRequest('profiles', {
        'production': _production,
      });
      for (final name in ['profiles', 'bindings']) {
        final list = panel.querySelector('#worker-$name')!..textContent = '';
        for (final value in config[name] as List) {
          list.appendChild(web.HTMLOptionElement()..value = value as String);
        }
      }
      final missing = config['missing'] as List? ?? const [];
      _status.textContent = missing.isEmpty
          ? 'All declared provider credentials are configured.'
          : 'Set up these provider credentials: ${missing.join(', ')}. Usage is billed to the account that owns each key.';
      if ((config['bindings'] as List).isNotEmpty &&
          (config['profiles'] as List).isEmpty) {
        _status.textContent = 'This host has no provider profiles configured.';
      }
    });
  }

  Future<void> _saveBinding(web.Event event) async {
    event.preventDefault();
    final form = event.target as web.HTMLFormElement;
    web.HTMLInputElement field(String name) =>
        form.querySelector('[name="$name"]')! as web.HTMLInputElement;
    final secret = field('secret');
    try {
      await workerRequest('binding', {
        'production': _production,
        'allApproved': field('allApproved').checked,
        'binding': field('binding').value,
        'profile': field('profile').value,
        'secret': secret.value,
      });
      _status.textContent = secret.value.isEmpty
          ? 'Binding removed.'
          : 'Credential saved for this release.';
    } catch (error) {
      _status.textContent = error.toString();
    } finally {
      secret.value = '';
    }
  }
}
