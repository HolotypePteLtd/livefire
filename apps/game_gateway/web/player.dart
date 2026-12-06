import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../lib/player_account.dart';
import '../lib/player_browser.dart';

class _Player {
  final main = web.document.querySelector('main')!;
  final frame = web.document.querySelector('iframe')! as web.HTMLIFrameElement;
  web.AbortController? _activeRoom;
  PlayerAccount? _account;
  String _info(String name) => main.getAttribute('data-$name') ?? '';
  late final _namespace =
      'livefire.game:${Uri.base.path.replaceFirst(RegExp(r'/at/[a-f0-9]{32}/$'), '/')}';
  static final _html = RegExp(r'\.html?$', caseSensitive: false);

  Future<Message> _worker(String route, [Message body = const {}]) async {
    final result = await web.window
        .fetch(
          Uri.base.resolve('worker/$route').toString().toJS,
          web.RequestInit(
            method: 'POST',
            credentials: 'same-origin',
            headers:
                {'Content-Type': 'application/json'}.jsify() as web.HeadersInit,
            body: jsonEncode({...body, 'release': _info('worker')}).toJS,
            signal: web.AbortSignal.timeout(40000),
          ),
        )
        .toDart;
    final data = jsonDecode((await result.text().toDart).toDart) as Message;
    if (!result.ok) {
      throw GameFailure(
        data['error'] as String? ?? 'Worker unavailable.',
        status: result.status,
      );
    }
    return data;
  }

  Future<web.Response> _roomRequest(
    String action,
    String ticket,
    web.AbortSignal signal, [
    Object? input,
  ]) async {
    final result = await web.window
        .fetch(
          '/api/room-worker/$action'.toJS,
          web.RequestInit(
            method: 'POST',
            signal: signal,
            headers:
                {'Content-Type': 'application/json'}.jsify() as web.HeadersInit,
            body: jsonEncode({'ticket': ticket, 'input': ?input}).toJS,
          ),
        )
        .toDart;
    if (!result.ok) {
      final data = messageData(await result.json().toDart);
      throw GameFailure(
        data?['error'] as String? ?? 'Room worker unavailable.',
        status: result.status,
      );
    }
    return result;
  }

  void _leaveRoom() => _activeRoom?.abort();

  Future<void> _openRoom(Object? room, web.MessagePort port) async {
    if (_activeRoom != null) {
      send(port, {
        'type': 'closed',
        'error': 'Close your current room before joining another.',
        'status': 409,
      });
      port.close();
      return;
    }
    final controller = _activeRoom = web.AbortController(),
        signal = controller.signal;
    String? ticket;
    var pending = false, awaiting = false, reading = false;
    Object? latest;
    void deliver() {
      if (!awaiting && latest != null) {
        awaiting = true;
        send(port, {'type': 'snapshot', 'snapshot': latest});
        latest = null;
      }
    }

    listen(port, 'message', (raw) async {
      final data = messageData((raw as web.MessageEvent).data);
      if (data?['type'] == 'close') controller.abort();
      if (data?['type'] == 'snapshot-received') {
        awaiting = false;
        deliver();
      }
      final key = ticket;
      if (data?['type'] != 'input' ||
          !reading ||
          key == null ||
          pending ||
          signal.aborted)
        return;
      pending = true;
      try {
        if (!data!.containsKey('input') ||
            utf8.encode(jsonEncode(data['input'])).length > 7000) {
          throw const GameFailure(
            'Room inputs must be JSON and at most 7000 bytes.',
            status: 413,
          );
        }
        final response = await _roomRequest(
          'input',
          key,
          signal,
          data['input'],
        );
        await response.json().toDart;
        send(port, {'type': 'ack'});
      } catch (error) {
        send(port, {
          'type': 'ack',
          'error': error.toString(),
          'status': _status(error),
        });
      } finally {
        pending = false;
      }
    });
    port.start();
    try {
      final joined =
          (await _worker('room-join', {'room': room}))['result'] as Message;
      final key = joined['ticket'] as String;
      ticket = key;
      final response = await _roomRequest('stream', key, signal);
      final decoder = web.TextDecoderStream();
      final reader =
          response.body!
                  .pipeThrough(
                    web.ReadableWritablePair(
                      readable: decoder.readable,
                      writable: decoder.writable,
                    ),
                  )
                  .getReader()
              as web.ReadableStreamDefaultReader;
      reading = true;
      send(port, {'type': 'ready', 'player': joined['player']});
      var buffer = '';
      try {
        while (!signal.aborted) {
          final chunk = await reader.read().toDart;
          if (chunk.done) break;
          buffer += (chunk.value as JSString).toDart;
          int end;
          while ((end = buffer.indexOf('\n')) >= 0) {
            final line = buffer.substring(0, end);
            buffer = buffer.substring(end + 1);
            if (line.isNotEmpty) {
              latest = jsonDecode(line);
              deliver();
            }
          }
          if (buffer.length > 65536)
            throw const GameFailure('Room snapshot exceeds the size limit.');
        }
      } finally {
        try {
          await reader.cancel().toDart;
        } catch (_) {
          // The response stream may already be closed.
        }
      }
      send(port, {'type': 'closed'});
    } catch (error) {
      send(port, {
        'type': 'closed',
        if (!signal.aborted) 'error': error.toString(),
        'status': _status(error),
      });
    } finally {
      final key = ticket;
      if (key != null) {
        try {
          final response = await _roomRequest(
            'leave',
            key,
            web.AbortSignal.timeout(3000),
          );
          await response.body?.cancel().toDart;
        } catch (_) {
          // The runtime expires its ticket independently.
        }
      }
      _activeRoom = null;
      port.close();
    }
  }

  int _status(Object error) => error is GameFailure ? error.status ?? 503 : 503;

  web.Storage _storage(String area) => area == 'localStorage'
      ? web.window.localStorage
      : web.window.sessionStorage;

  Map<String, String> _entries(String area) {
    try {
      return readEntries(
        jsonDecode(_storage(area).getItem(_namespace) ?? '[]'),
      );
    } catch (_) {
      return {};
    }
  }

  Future<void> _invoke(Message data, web.MessagePort port) async {
    final route = data['route'] ?? 'invoke';
    if (!{
      'invoke',
      'jobs',
      'status',
      'cancel',
      'resume',
      'create',
      'transition',
      'match',
      if (_info('identity-origin').isNotEmpty) 'guest',
    }.contains(route)) {
      port.close();
      return;
    }
    try {
      final reply = await _worker(route as String, {
        if (route == 'guest') 'session': data['session'],
        for (final key in [
          'jobId',
          'step',
          'match',
          'action',
          'operation',
          'input',
          'requestId',
        ])
          if (data.containsKey(key)) key: data[key],
      });
      if (route == 'guest') {
        _account?.display(reply['did'] as String?);
        send(port, {
          'result': {'did': reply['did']},
        });
      } else {
        send(port, reply);
      }
    } catch (error) {
      send(port, {'error': error.toString(), 'status': _status(error)});
    } finally {
      port.close();
    }
  }

  void _navigate(String url) {
    final assets = _info('assets');
    if (!url.startsWith(assets)) return;
    final target = Uri.parse(url), base = Uri.parse(assets);
    final path = Uri.decodeComponent(target.path.substring(base.path.length));
    if (!_html.hasMatch(path)) return;
    final next = Uri.base.replace(
      queryParameters: {...target.queryParameters, 'page': path},
      fragment: target.fragment,
    );
    web.window.location.assign(next.toString());
  }

  Future<void> _message(web.Event raw) async {
    final event = raw as web.MessageEvent;
    if (!sameWindow(event.source, frame.contentWindow) ||
        event.origin != 'null')
      return;
    final data = messageData(event.data);
    if (data == null) return;
    final ports = event.ports.toDart;
    switch (data['type']) {
      case 'game-worker-room'
          when _info('room-worker').isNotEmpty && ports.isNotEmpty:
        await _openRoom(data['room'], ports.first);
      case 'game-invoke' when _info('worker').isNotEmpty && ports.isNotEmpty:
        await _invoke(data, ports.first);
      case 'game-hash' when data['hash'] is String:
        final hash = data['hash'] as String;
        if (hash.length <= 4096) {
          final next = Uri.base.replace(
            fragment: hash.startsWith('#') ? hash.substring(1) : hash,
          );
          if (next != Uri.base)
            web.window.history.pushState(null, '', next.toString());
        }
      case 'game-navigate' when data['url'] is String:
        _navigate(data['url'] as String);
      case 'game-storage':
        final area = data['area'];
        if (area is! String || !storageAreas.contains(area)) return;
        final entries = _entries(area),
            key = data['key'],
            value = data['value'];
        if (data['op'] == 'clear') {
          entries.clear();
        } else if (key is! String || key.length > 512) {
          return;
        } else if (data['op'] == 'remove') {
          entries.remove(key);
        } else if (data['op'] == 'set' &&
            value is String &&
            value.length <= 32768) {
          entries[key] = value;
        } else {
          return;
        }
        if (entries.length > 128 || storageSize(entries) > 65536) return;
        try {
          _storage(area).setItem(
            _namespace,
            jsonEncode([
              for (final entry in entries.entries) [entry.key, entry.value],
            ]),
          );
        } catch (_) {
          // A blocked browser storage area does not prevent play.
        }
    }
  }

  void _agent() {
    final panel = web.document.querySelector('details')!;
    final field = panel.querySelector('textarea')! as web.HTMLTextAreaElement;
    final status = panel.querySelector('output')!;
    field.value =
        'Follow the game developer’s instructions at ${_info('agent')} and ask me to approve publication in my browser.';
    listen(panel.querySelector('button')!, 'click', (_) async {
      try {
        await web.window.navigator.clipboard.writeText(field.value).toDart;
        status.textContent = 'Copied.';
      } catch (_) {
        field.focus();
        field.select();
        status.textContent =
            'Instructions selected. Use your device’s Copy command.';
      }
    });
  }

  Future<void> mount() async {
    if (_info('agent').isNotEmpty) _agent();
    if (_info('worker').isNotEmpty) {
      _account = PlayerAccount(
        web.document.getElementById('worker-account')! as web.HTMLElement,
        _worker,
        _leaveRoom,
      )..mount();
    }
    listen(web.window, 'pagehide', (_) => _leaveRoom());
    listen(web.window, 'message', _message);
    listen(web.window, 'popstate', (_) {
      frame.contentWindow?.postMessage(
        {'type': 'game-hash', 'hash': web.window.location.hash}.jsify(),
        '*'.toJS,
      );
    });
    try {
      final entry = _info('entry');
      final response = await web.window
          .fetch(entry.toJS, web.RequestInit(credentials: 'omit'))
          .toDart;
      if (!response.ok)
        throw const GameFailure('The entry page could not be loaded.');
      final html = (await response.text().toDart).toDart;
      final template = web.HTMLTemplateElement();
      final base = web.HTMLBaseElement()..href = entry;
      final options = web.HTMLScriptElement()
        ..id = 'livefire-frame-options'
        ..type = 'application/json'
        ..textContent = jsonEncode({
          'origin': Uri.base.origin,
          'url': Uri.base.toString(),
          'assets': _info('assets'),
          'scope': _info('scope'),
          'room': Uri.base.resolve('room/').toString(),
          'roomWorker': _info('room-worker').isNotEmpty,
          for (final (key, attribute) in [
            ('matchUrl', 'match-url'),
            ('agent', 'agent'),
            ('worker', 'worker'),
            ('identityOrigin', 'identity-origin'),
          ])
            if (_info(attribute).isNotEmpty) key: _info(attribute),
          for (final area in storageAreas)
            area: [
              for (final entry in _entries(area).entries)
                [entry.key, entry.value],
            ],
        }).replaceAll('<', r'\u003c');
      final bootstrap = web.HTMLScriptElement()
        ..src = Uri.base.resolve('/player-frame.js').toString()
        ..crossOrigin = 'anonymous';
      template.content
        ..appendChild(base)
        ..appendChild(options)
        ..appendChild(bootstrap);
      // The parser runs the frame setup before any game scripts.
      frame.srcdoc = '<!doctype html>${template.innerHTML}$html'.toJS;
    } catch (error) {
      web.document.querySelector('main > output')!.textContent = error
          .toString();
    }
  }
}

void main() => unawaited(_Player().mount());
