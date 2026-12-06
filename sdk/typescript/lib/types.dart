part of 'api.dart';

// A *Ref is a JavaScript wrapper created for the Dart class of the same name.
extension type AdminApiRef(JSObject _) implements JSObject {}
extension type ChatRef(JSObject _) implements JSObject {}
extension type DeviceAccountApiRef(JSObject _) implements JSObject {}
extension type DeviceAccountRef(JSObject _) implements JSObject {}
extension type LivefireApiRef(JSObject _) implements JSObject {}
extension type RoomFactoryRef(JSObject _) implements JSObject {}
extension type RoomRef(JSObject _) implements JSObject {}
extension type SnapshotDecoderRef(JSObject _) implements JSObject {}

extension type StateListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, GameState state);
}

extension type ChatListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, ChatMessage message);
}

extension type RoomEventListener(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver, RoomEvent event);
}

extension type Unsubscribe(JSFunction _) implements JSFunction {
  external void call(JSAny? receiver);
}

extension type RefreshJoinToken(JSFunction _) implements JSFunction {
  external JSPromise<JSString?> call(JSAny? receiver);
}

extension type SocketFactory(JSFunction _) implements JSFunction {
  external web.WebSocket call(
    JSAny? receiver,
    String url,
    SocketOptions options,
  );
}

extension type SocketOptions(JSObject _) implements JSObject {
  external String? get origin;
}

/// Provide either the play URL or the node origin and room key.
extension type RoomOptions(JSObject _) implements JSObject {
  external String? get url;
  external String? get host;
  external String? get roomKey;
  external String get name;
  external String? get joinToken;
  external String? get origin;
  external int? get protocol;
  external SocketFactory? get socketFactory;
  external int? get joinTimeoutMs;
  external RefreshJoinToken? get refreshJoinToken;
}

extension type GameState(JSObject _) implements JSObject {
  external String? get type;
  external int get tick;
  external int get epoch;
}

extension type StateDelta(JSObject _) implements JSObject {
  external JSArray<JSString>? get remove;
  external JSObject? get set;
}

extension type ChatMessage(JSObject _) implements JSObject {
  external int get id;
  external String get playerId;
  external String get playerName;
  external String get text;
  external bool get system;
}

extension type RoomMember(JSObject _) implements JSObject {
  external String get id;
  external String get name;
  external bool get connected;
  external bool get canBan;
  external JSObject? get profile;
}

extension type Roster(JSObject _) implements JSObject {
  external _NullableString get leaderId;
  external bool get locked;
  external JSArray<RoomMember> get members;
}

typedef _NullableString = JSString?;

class _Union {
  const _Union(this.variants);
  final List<Type> variants;
}

@_Union([ReconnectingEvent, ReconnectedEvent, NoticeEvent, ClosedEvent])
extension type RoomEvent(JSObject _) implements JSObject {}

extension type ReconnectingEvent(JSObject _) implements JSObject {
  static const kind = 'reconnecting';
  external int get attempt;
}

extension type ReconnectedEvent(JSObject _) implements JSObject {
  static const kind = 'reconnected';
  external String get id;
}

extension type NoticeEvent(JSObject _) implements JSObject {
  static const kind = 'notice';
  external String get message;
}

extension type ClosedEvent(JSObject _) implements JSObject {
  static const kind = 'closed';
  external CloseReason get reason;
  external String? get message;
}

extension type CloseReason(JSString _) implements JSString {
  static const leave = 'leave';
  static const evicted = 'evicted';
  static const error = 'error';
}

extension type CreateRoomOptions(JSObject _) implements JSObject {
  external String get template;
  external int? get capacity;
  external JSObject? get config;
  external JSObject? get extra;
}

extension type AdminRoom(JSObject _) implements JSObject {
  external String get roomId;
  external String get roomKey;
  external String get template;
  external String get url;
  external String get joinToken;
  external String get joinTokenExpiresAt;
  external String get creatorToken;
  external String get createdAt;
  external String get status;
}

extension type MintedToken(JSObject _) implements JSObject {
  external String get joinToken;
  external String get joinTokenExpiresAt;
  external String? get creatorToken;
}

extension type RoomListing(JSObject _) implements JSObject {
  external String get roomId;
  external String get roomKey;
  external String get template;
  external String get status;
  external String get createdAt;
  external int get peers;
  external int get capacity;
  external String get url;
}

extension type RoomPage(JSObject _) implements JSObject {
  external JSArray<RoomListing> get rooms;
  external String? get nextCursor;
}

extension type RecoveryKeyPair(JSObject _) implements JSObject {
  external web.JsonWebKey get publicJwk;
  external web.JsonWebKey get privateJwk;
}

extension type StoredSession(JSObject _) implements JSObject {
  external String get token;
  external String get expiresAt;
}

extension type KeystoreEntry(JSObject _) implements JSObject {
  external String get did;
  external String get handle;
  external web.JsonWebKey get publicJwk;
  external web.JsonWebKey get privateJwk;
  external String get createdAt;
  external StoredSession? get session;
}

extension type KeystoreRef(JSObject _) implements JSObject {
  external JSPromise<KeystoreEntry?> load();
  external JSPromise<JSAny?> save(KeystoreEntry entry);
  external JSPromise<JSAny?> clear();
}

extension type KeystoreStorageRef(JSObject _) implements JSObject {
  external JSPromise<JSString?> get(String key);
  external JSPromise<JSAny?> set(String key, String value);
}

extension type KeystoreOptions(JSObject _) implements JSObject {
  external KeystoreStorageRef? get storage;
  external String? get passphrase;
  external String? get key;
}

extension type DeviceAccountOptions(JSObject _) implements JSObject {
  external String get host;
  external String? get roomKey;
  external KeystoreRef? get keystore;
  external String? get passphrase;
}

extension type RecoverAccountOptions(JSObject _) implements JSObject {
  external String get host;
  external String? get roomKey;
  external KeystoreRef get keystore;
}

extension type DeviceRoomOptions(JSObject _) implements RoomOptions {
  external String get roomKey;
}

/// A room ID or an object carrying it.
extension type RoomId(JSAny _) implements JSAny {
  external String get roomId;
}
