part of 'api.dart';

@JSExport()
class AdminApi {
  AdminApi(this._client);
  final ControlPlaneClient _client;

  JSPromise<AdminRoom> createRoom(CreateRoomOptions options) =>
      _promise(() => _createRoom(options));

  Future<AdminRoom> _createRoom(CreateRoomOptions options) async {
    final config = options.config;
    final template = options.template;
    if (config == null && template != 'relay') {
      throw ArgumentError('The $template template needs an explicit config');
    }
    final room = await _client.createRoom(template, {
      ...(config == null ? _relayDefaults : _map(config)),
      if (options.capacity case final capacity?) 'capacity': capacity,
    }, extra: options.extra == null ? const {} : _map(options.extra!));
    return AdminRoom(_jsObject(room));
  }

  JSPromise<MintedToken> mintToken(RoomId room, [String? playerName]) =>
      _promise(() => _mintToken(room));

  Future<MintedToken> _mintToken(RoomId room) async {
    final id = room.isA<JSString>() ? (room as JSString).toDart : room.roomId;
    return MintedToken(_jsObject(await _client.mintToken(id)));
  }

  JSPromise<RoomPage> listRooms() => _promise(() => _listRooms());

  Future<RoomPage> _listRooms() async =>
      RoomPage(_jsObject(await _client.listRooms()));

  JSPromise<JSAny?> deleteRoom(String roomId) => _promise(() async {
    await _client.deleteRoom(roomId);
    return null;
  });
}

const _relayDefaults = <String, dynamic>{
  'version': 1,
  'template': 'relay',
  'capacity': 16,
  'chat': true,
  'maxRows': 64,
  'totalBytes': 32768,
  'playerKeys': {
    'pose': {'maxBytes': 256, 'publishesPerSecond': 10},
  },
  'roomKeys': {
    'phase': {'maxBytes': 64, 'publishesPerSecond': 1},
  },
};
