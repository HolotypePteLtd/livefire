part of 'api.dart';

@JSExport()
class RoomFactory {
  JSPromise<RoomRef> join(RoomOptions options) =>
      _promise(() => _join(options));
}

Future<RoomRef> _join(
  RoomOptions options, {
  Uri? invitedUrl,
  Future<Uri> Function()? refresh,
}) async {
  final url = invitedUrl ?? _target(options);
  final ttl = Duration(milliseconds: options.joinTimeoutMs ?? 5000);
  final factory = options.socketFactory;
  var latestUrl = url;
  if (options.refreshJoinToken case final callback?) {
    refresh = () async {
      final token = (await callback.call(null).toDart)?.toDart;
      if (token != null && token.isNotEmpty) {
        latestUrl = _withToken(latestUrl, token);
      }
      return latestUrl;
    };
  }
  final client = _RoomClient(
    uri: url,
    name: options.name,
    protocolVersion: options.protocol ?? 1,
    ticketRefresher: refresh,
    joinTimeout: ttl,
    reconnectWindow: const Duration(seconds: 12),
    transportConnector: factory == null
        ? null
        : (uri) => web_socket.WebSocketGameConnection.fromSocket(
            factory.call(
              null,
              uri.toString(),
              SocketOptions(_jsObject({'origin': ?options.origin})),
            ),
          ),
  );
  final room = Room(client);
  try {
    await client.connect().timeout(ttl);
  } catch (_) {
    await client.close();
    rethrow;
  }
  return RoomRef(createJSInteropWrapper(room));
}

Uri _target(RoomOptions options) {
  final url = options.url;
  if (url != null && (options.host != null || options.roomKey != null)) {
    throw ArgumentError('Provide either url or host and roomKey');
  }
  if (url == null && (options.host == null || options.roomKey == null)) {
    throw ArgumentError('Provide either url or host and roomKey');
  }
  final Uri target;
  if (url != null) {
    final parsed = Uri.parse(url);
    target = switch (parsed.scheme) {
      'http' => parsed.replace(scheme: 'ws'),
      'https' => parsed.replace(scheme: 'wss'),
      _ => parsed,
    };
  } else {
    target = lf.RoomInvite.forRoom(
      nodeUrl: Uri.parse(options.host!),
      roomKey: options.roomKey!,
    ).url;
  }
  if (!target.hasAuthority ||
      !const {'ws', 'wss'}.contains(target.scheme) ||
      lf.RoomInvite(url: target).roomKey.isEmpty) {
    throw ArgumentError('Expected a play URL with a valid room key');
  }
  final token = options.joinToken;
  return token == null ? target : _withToken(target, token);
}

Uri _withToken(Uri url, String token) =>
    url.replace(queryParameters: {...url.queryParameters, 'token': token});

class _RoomClient extends lf.RoomClient<lf.RoomSnapshot> {
  _RoomClient({
    required super.uri,
    required super.name,
    required super.protocolVersion,
    super.ticketRefresher,
    super.transportConnector,
    super.joinTimeout,
    super.reconnectWindow,
  });

  void Function(Map<String, dynamic>)? onEvent;
  @override
  void acceptEvent(Map<String, dynamic> message) => onEvent?.call(message);
  @override
  lf.RoomSnapshot decodeSnapshot(Map<String, dynamic> data) =>
      lf.RoomSnapshot(data);
}

@JSExport()
class Room {
  Room(this._client) {
    _client.onChanged = _changed;
    _client.onEvent = _received;
  }

  final _RoomClient _client;
  final _states = <StateListener>{};
  final _events = <RoomEventListener>{};
  final _chats = <ChatListener>{};
  final _outgoing = Queue<Map<String, dynamic>>();
  Timer? _sender;
  Future<void>? _closing;
  lf.RoomSnapshot? _lastSnapshot;
  int _attempt = 0;
  bool _disconnected = false;
  bool _terminalEvent = false;
  int? _lastChatId;

  String get playerId => _client.id ?? '';
  String? get resumeToken => _client.resumeToken;
  int get capacity => _client.capacity;
  GameState? get state => _gameState(_client.latest?.data);

  Roster get roster => Roster(
    _jsObject({
      'leaderId': _client.social.leaderId,
      'locked': _client.social.locked,
      'members': _client.social.members.map((m) => m.toJson()).toList(),
    }),
  );

  JSArray<ChatMessage> get chatHistory => [
    for (final message in _client.social.messages)
      ChatMessage(_jsObject(message.toJson())),
  ].toJS;

  late final ChatRef _chat = ChatRef(createJSInteropWrapper(Chat(this)));
  ChatRef get chat => _chat;

  void command(JSObject frame) => _queue(_map(frame));

  void _queue(Map<String, dynamic> frame) {
    if (_client.closed) throw StateError('Room is closed');
    _outgoing.add(frame);
    _drain();
  }

  void _drain() {
    if (_sender != null || !_client.connected || _outgoing.isEmpty) return;
    _sender = Timer.periodic(const Duration(microseconds: 83333), (timer) {
      if (_client.connected && _outgoing.isNotEmpty) {
        _client.sendControl(_outgoing.removeFirst());
      }
      if (!_client.connected || _outgoing.isEmpty) {
        timer.cancel();
        _sender = null;
      }
    });
  }

  Unsubscribe onState(StateListener listener) => _subscribe(_states, listener);
  Unsubscribe onChat(ChatListener listener) => _subscribe(_chats, listener);
  Unsubscribe onEvent(RoomEventListener listener) =>
      _subscribe(_events, listener);

  void dropConnection() => _client.dropConnection();

  JSPromise<JSAny?> close() {
    _sender?.cancel();
    _sender = null;
    _outgoing.clear();
    return _promise(() async {
      await (_closing ??= _client.close());
      return null;
    });
  }

  void _changed() {
    if (_client.connected) {
      if (_disconnected) {
        _disconnected = false;
        _attempt = 0;
        _emit({'kind': ReconnectedEvent.kind, 'id': playerId});
      }
      _drain();
      final snapshot = _client.latest;
      if (snapshot != null && !identical(snapshot, _lastSnapshot)) {
        _lastSnapshot = snapshot;
        final state = GameState(_jsObject(snapshot.data));
        for (final listener in _states.toList()) {
          _notify(() => listener.call(null, state));
        }
      }
    } else if (_client.reconnecting) {
      _disconnected = true;
      final attempt = _client.reconnectAttempt;
      if (attempt > _attempt) {
        _attempt = attempt;
        _emit({'kind': ReconnectingEvent.kind, 'attempt': attempt});
      }
    } else if (_client.error case final message?) {
      _closed(CloseReason.error, message);
    }
  }

  void _received(Map<String, dynamic> frame) {
    switch (frame['type']) {
      case 'chat':
        final message = _client.social.messages.lastOrNull;
        final raw = frame['message'] as Map;
        if (message == null ||
            message.id != raw['id'] ||
            _lastChatId == message.id)
          return;
        _lastChatId = message.id;
        final js = ChatMessage(_jsObject(message.toJson()));
        for (final listener in _chats.toList()) {
          _notify(() => listener.call(null, js));
        }
      case 'socialNotice':
        _emit({'kind': NoticeEvent.kind, 'message': frame['message']});
      case 'left':
        _closed(CloseReason.leave);
      case 'removed':
        _closed(CloseReason.evicted, frame['message'] as String?);
      case 'error':
        _closed(CloseReason.error, frame['message'] as String?);
    }
  }

  void _closed(String reason, [String? message]) {
    if (_terminalEvent) return;
    _terminalEvent = true;
    _emit({'kind': ClosedEvent.kind, 'reason': reason, 'message': ?message});
  }

  void _emit(Map<String, dynamic> event) {
    final value = RoomEvent(_jsObject(event));
    for (final listener in _events.toList()) {
      _notify(() => listener.call(null, value));
    }
  }
}

@JSExport()
class Chat {
  Chat(this._room);
  final Room _room;

  void send(String text) => _room._queue({'type': 'chat', 'text': text});
  JSArray<ChatMessage> messages() => _room.chatHistory;
  Unsubscribe on(ChatListener listener) => _room.onChat(listener);
}

Unsubscribe _subscribe<T>(Set<T> listeners, T listener) {
  listeners.add(listener);
  return Unsubscribe(
    (() {
      listeners.remove(listener);
    }).toJS,
  );
}

@JS('console.error')
external void _logListenerError(String message);

void _notify(void Function() send) {
  try {
    send();
  } catch (error) {
    _logListenerError('Livefire listener failed: $error');
  }
}
