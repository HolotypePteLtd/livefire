import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';

import 'package:web/web.dart' as web;

import '../lib/player_browser.dart';

@JS('Object.defineProperty')
external void _define(JSObject object, String name, JSObject descriptor);

@JS('Object.freeze')
external JSObject _freeze(JSObject object);

@JS('String')
external String _string(JSAny? value);

@JS('parent')
external web.Window get _parent;

@JSExport()
class _GameStorage {
  _GameStorage(this._entries, this._notify);
  final Map<String, String> _entries;
  final void Function(String, [String?, String?]) _notify;

  int get length => _entries.length;
  String? key(int index) =>
      index >= 0 && index < length ? _entries.keys.elementAt(index) : null;
  String? getItem(JSAny? key) => _entries[_string(key)];

  void setItem(JSAny? key, JSAny? value) {
    final name = _string(key), content = _string(value);
    final previous = _entries[name];
    final used =
        storageSize(_entries) -
        (previous == null ? 0 : name.length + previous.length);
    if (name.length > 512 ||
        content.length > 32768 ||
        (previous == null && _entries.length >= 128) ||
        used + name.length + content.length > 65536) {
      throw web.DOMException('Game storage is full.', 'QuotaExceededError');
    }
    _entries[name] = content;
    _notify('set', name, content);
  }

  void removeItem(JSAny? key) {
    final name = _string(key);
    _entries.remove(name);
    _notify('remove', name);
  }

  void clear() {
    _entries.clear();
    _notify('clear');
  }
}

class _Frame {
  _Frame(this.options);
  final Message options;
  String get origin => options['origin'] as String;

  void _post(Message message, [web.MessagePort? port]) {
    _parent.postMessage(
      message.jsify(),
      origin.toJS,
      [if (port != null) port].toJS,
    );
  }

  Future<JSAny?> _workerCall(String route, Message params) async {
    final channel = web.MessageChannel(), port = channel.port1;
    final result = Completer<JSAny?>();
    port.onmessage = ((web.MessageEvent event) {
      final data = messageData(event.data) ?? {};
      if (data['error'] is String) {
        result.completeError(
          GameFailure(
            data['error'] as String,
            status: data['status'] as int?,
            requestId: params['requestId'] as String?,
          ),
        );
      } else {
        result.complete(data['result'].jsify());
      }
    }).toJS;
    try {
      _post({'type': 'game-invoke', 'route': route, ...params}, channel.port2);
      return await result.future.timeout(
        const Duration(seconds: 45),
        onTimeout: () => throw const GameFailure(
          'Worker response timed out. Retry with the same request ID.',
        ),
      );
    } finally {
      port.close();
    }
  }

  Future<JSAny?> _joinRoom(String room, [JSObject? settings]) {
    final channel = web.MessageChannel();
    final connection = _FrameRoom(channel.port1, settings);
    _post({'type': 'game-worker-room', 'room': room}, channel.port2);
    return connection.ready;
  }

  Future<JSAny?> _room(String id, {int? version, JSAny? state}) async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(id)) {
      throw const GameFailure('Invalid room invitation.');
    }
    final response = await web.window
        .fetch(
          '${options['room']}$id'.toJS,
          web.RequestInit(
            method: version == null ? 'GET' : 'PUT',
            headers:
                {
                      if (version != null) 'content-type': 'application/json',
                    }.jsify()
                    as web.HeadersInit,
            body: version == null
                ? null
                : jsonEncode({
                    'version': version,
                    'state': state.dartify(),
                  }).toJS,
            credentials: 'omit',
            referrerPolicy: 'no-referrer',
          ),
        )
        .toDart;
    final value = await response.json().toDart;
    if (!response.ok) {
      final data = messageData(value) ?? {};
      throw GameFailure(
        data['error'] as String? ?? 'Room changed. Read it again.',
        status: response.status,
        current: data,
      );
    }
    return value;
  }

  void mount() {
    for (final area in storageAreas) {
      final store = _GameStorage(readEntries(options[area]), (
        op, [
        key,
        value,
      ]) {
        _post({
          'type': 'game-storage',
          'area': area,
          'op': op,
          'key': ?key,
          'value': ?value,
        });
      });
      final descriptor = JSObject();
      descriptor['value'] = createJSInteropWrapper(store);
      _define(web.window, area, descriptor);
    }
    listen(web.document, 'click', (raw) {
      final event = raw as web.MouseEvent;
      final target = event.target;
      if (!target.isA<web.Element>()) return;
      final link =
          (target as web.Element).closest('a[href]') as web.HTMLAnchorElement?;
      if (link == null ||
          event.defaultPrevented ||
          event.button != 0 ||
          link.hasAttribute('download') ||
          link.getAttribute('href')!.startsWith('#') ||
          (link.target.isNotEmpty && link.target != '_self'))
        return;
      final dest = Uri.parse(link.href);
      if (link.href.startsWith(options['assets'] as String) &&
          RegExp(r'\.html?$', caseSensitive: false).hasMatch(dest.path)) {
        event.preventDefault();
        _post({'type': 'game-navigate', 'url': link.href});
      }
    });
    listen(web.window, 'message', (raw) {
      final event = raw as web.MessageEvent;
      if (!sameWindow(event.source, _parent) || event.origin != origin) return;
      final data = messageData(event.data);
      if (data?['type'] == 'game-hash') {
        web.window.dispatchEvent(
          web.CustomEvent(
            'livefire-hash',
            web.CustomEventInit(detail: data?['hash'].jsify()),
          ),
        );
      }
    });

    JSObject call(String route, Message args) =>
        gamePromise(() => _workerCall(route, args));
    JSObject run(String route, String name, JSAny? input, JSObject? request) =>
        call(route, {
          'operation': name,
          'input': input.dartify(),
          'requestId':
              stringProperty(request, 'requestId') ??
              web.window.crypto.randomUUID(),
        });
    final api = JSObject();
    for (final key in ['url', 'scope']) {
      api[key] = (options[key] as String).toJS;
    }
    api['matchUrl'] = ((options['matchUrl'] ?? options['url']) as String).toJS;
    api['release'] = (options['worker'] as String?)?.toJS;
    if (options['agent'] case final String instructions)
      api['agentInstructions'] = instructions.toJS;
    if (options['roomWorker'] == true) {
      api['joinWorkerRoom'] =
          ((String room, [JSObject? settings]) => gamePromise(
            () => _joinRoom(room, settings),
          )).toJS;
    }
    if (options['worker'] != null) {
      if (options['identityOrigin'] case final String node) {
        api['guestIdentityOrigin'] = node.toJS;
        api['connectGuest'] = ((String session) => call('guest', {
          'session': session,
        })).toJS;
      }
      api['invoke'] = ((String op, JSAny? input, [JSObject? opts]) => run(
        'invoke',
        op,
        input,
        opts,
      )).toJS;
      api['startJob'] = ((String op, JSAny? input, [JSObject? opts]) => run(
        'jobs',
        op,
        input,
        opts,
      )).toJS;
      api['createMatch'] = ((JSAny? action) => call('create', {
        'action': action.dartify(),
      })).toJS;
      api['submitAction'] = ((JSAny? action) => call('transition', {
        'action': action.dartify(),
      })).toJS;
      api['readMatch'] = ((String match) => call('match', {
        'match': match,
      })).toJS;
      api['resumeJob'] = ((String id, JSAny? step) => call('resume', {
        'jobId': id,
        'step': step.dartify(),
      })).toJS;
      api['jobStatus'] = ((String id) => call('status', {'jobId': id})).toJS;
      api['cancelJob'] = ((String id) => call('cancel', {'jobId': id})).toJS;
    }
    api['setHash'] = ((JSAny? value) {
      if (!value.isA<JSString>()) return;
      final hash = (value as JSString).toDart;
      if (hash.length <= 4096) _post({'type': 'game-hash', 'hash': hash});
    }).toJS;
    api['newRoom'] = (() {
      final random = Random.secure();
      return List.generate(
        32,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join().toJS;
    }).toJS;
    api['readRoom'] = ((String id) => gamePromise(() => _room(id))).toJS;
    api['writeRoom'] = ((String id, int version, JSAny? state) => gamePromise(
      () => _room(id, version: version, state: state),
    )).toJS;
    globalContext['livefire'] = _freeze(api);
  }
}

class _FrameRoom {
  _FrameRoom(this.port, this.settings) {
    _timeout = Timer(
      const Duration(seconds: 30),
      () => _close(const GameFailure('Room join timed out.')),
    );
    port.onmessage = ((web.MessageEvent event) => _receive(
      messageData(event.data) ?? {},
    )).toJS;
  }
  final web.MessagePort port;
  final JSObject? settings;
  final _connected = Completer<JSObject>();
  late final Timer _timeout;
  Completer<JSAny?>? _pending;
  bool _closed = false;
  Future<JSObject> get ready => _connected.future;

  void _call(String name, JSAny? data) {
    settings?.getProperty<JSFunction?>(name.toJS)?.callAsFunction(null, data);
  }

  void _close([GameFailure? failure]) {
    if (_closed) return;
    _closed = true;
    _timeout.cancel();
    send(port, {'type': 'close'});
    port.close();
    final error = failure ?? const GameFailure('Room connection closed.');
    _pending?.completeError(error);
    _pending = null;
    if (_connected.isCompleted) {
      _call(
        'onClose',
        failure == null
            ? null
            : (PlayerError(failure.message)..status = failure.status),
      );
    } else {
      _connected.completeError(error);
    }
  }

  void _receive(Message data) {
    switch (data['type']) {
      case 'ready':
        if (_connected.isCompleted) return;
        _timeout.cancel();
        final connection = JSObject()
          ..['player'] = data['player'].jsify()
          ..['send'] = ((JSAny? input) => gamePromise(() => _input(input))).toJS
          ..['close'] = (() => _close()).toJS;
        _connected.complete(_freeze(connection));
      case 'snapshot':
        send(port, {'type': 'snapshot-received'});
        _call('onSnapshot', data['snapshot'].jsify());
      case 'ack':
        final pending = _pending;
        _pending = null;
        if (data['error'] case final String error) {
          pending?.completeError(
            GameFailure(error, status: data['status'] as int?),
          );
        } else {
          pending?.complete(null);
        }
      case 'closed':
        _close(
          data['error'] is String
              ? GameFailure(
                  data['error'] as String,
                  status: data['status'] as int?,
                )
              : null,
        );
    }
  }

  Future<JSAny?> _input(JSAny? input) async {
    if (_closed || _pending != null) {
      throw const GameFailure('Room closed or an input is pending.');
    }
    final pending = _pending = Completer<JSAny?>();
    try {
      send(port, {'type': 'input', 'input': input.dartify()});
    } catch (_) {
      _pending = null;
      rethrow;
    }
    return pending.future;
  }
}

void main() {
  final source = web.document.getElementById('livefire-frame-options')!;
  final options = Map<String, Object?>.from(
    jsonDecode(source.textContent!) as Map,
  );
  source.remove();
  _Frame(options).mount();
}
