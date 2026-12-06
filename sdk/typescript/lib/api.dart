import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:livefire/admin.dart';
import 'package:livefire/livefire.dart' as lf;
import 'package:livefire/websocket_web.dart' as web_socket;
import 'package:web/web.dart' as web;

part 'admin.dart';
part 'identity.dart';
part 'room.dart';
part 'storage.dart';
part 'types.dart';

const _defaultHost = 'https://play.holotype.com.sg';

@JS('__livefireModule')
external set _module(JSObject value);

void main() => _module = createJSInteropWrapper(_Module());

/// The npm exports. The build reads these signatures to emit the ESM names
/// and their TypeScript declarations.
@JSExport()
class _Module {
  late final LivefireApiRef _livefire = LivefireApiRef(
    createJSInteropWrapper(LivefireApi(this)),
  );
  late final RoomFactoryRef _room = RoomFactoryRef(
    createJSInteropWrapper(RoomFactory()),
  );
  late final DeviceAccountApiRef _accounts = DeviceAccountApiRef(
    createJSInteropWrapper(DeviceAccountApi()),
  );

  LivefireApiRef get Livefire => _livefire;

  /// @deprecated Use Livefire.
  LivefireApiRef get Openfire => _livefire;

  RoomFactoryRef get Room => _room;
  DeviceAccountApiRef get deviceAccount => _accounts;

  SnapshotDecoderRef newSnapshotDecoder() =>
      SnapshotDecoderRef(createJSInteropWrapper(SnapshotDecoder()));

  JSObject applyDelta(JSObject base, StateDelta delta) =>
      _jsObject(lf.applyDelta(_map(base), _map(delta)));

  AdminApiRef admin(String apiKey, [String? host]) => AdminApiRef(
    createJSInteropWrapper(
      AdminApi(ControlPlaneClient(host ?? _defaultHost, apiKey)),
    ),
  );

  JSPromise<RecoveryKeyPair> generateRecoveryKeyPair() => _promise(() async {
    final keys = lf.Es256KeyPair.generate();
    return RecoveryKeyPair(
      _jsObject({'publicJwk': keys.publicJwk, 'privateJwk': keys.privateJwk}),
    );
  });

  JSPromise<JSString> signRecoveryAssertion(
    web.JsonWebKey privateJwk,
    String did,
    String nonce,
  ) => _promise(
    () async => lf.Es256KeyPair.fromPrivateJwk(
      _map(privateJwk),
    ).signAssertion(did: did, nonce: nonce, now: DateTime.now()).toJS,
  );

  KeystoreStorageRef memoryStorage() => _storageRef(_MemoryStorage());

  KeystoreStorageRef? indexedDbStorage([String? dbName]) =>
      _indexedDb == null ? null : _storageRef(_IndexedDbStorage(dbName));

  KeystoreRef openKeystore([KeystoreOptions? options]) {
    final storage = options?.storage ?? indexedDbStorage() ?? memoryStorage();
    return KeystoreRef(
      createJSInteropWrapper(
        _EncryptedKeystore(
          storage,
          options?.key ?? 'device-account',
          options?.passphrase,
        ),
      ),
    );
  }
}

@JSExport()
class LivefireApi {
  LivefireApi(this._api);
  final _Module _api;

  JSPromise<RoomRef> join(RoomOptions options) =>
      _promise(() => _join(options));
  AdminApiRef admin(String apiKey, [String? host]) => _api.admin(apiKey, host);
  DeviceAccountApiRef get deviceAccount => _api.deviceAccount;
}

@JSExport()
class SnapshotDecoder {
  final _decoder = lf.SnapshotDecoder();

  GameState? get baseline => _gameState(_decoder.baseline);

  void reset() => _decoder.reset();

  GameState? decode(JSObject packet) =>
      _gameState(_decoder.decode(_map(packet)));
}

Map<String, dynamic> _map(JSObject object) =>
    jsonDecode(_jsonStringify(object)) as Map<String, dynamic>;

JSObject _jsObject(Map<String, dynamic> value) {
  // JSON.parse treats arbitrary JSON keys (including "__proto__") as data.
  return _jsonParse(jsonEncode(value));
}

GameState? _gameState(Map<String, dynamic>? value) =>
    value == null ? null : GameState(_jsObject(value));

@JS('JSON.parse')
external JSObject _jsonParse(String text);

@JS('JSON.stringify')
external String _jsonStringify(JSObject value);

@JS('Error')
extension type _JsError._(JSObject _) implements JSObject {
  external _JsError(String message);
}

/// Expose ordinary JavaScript Error messages to callers of the npm SDK.
JSPromise<T> _promise<T extends JSAny?>(Future<T> Function() run) => JSPromise(
  ((JSFunction resolve, JSFunction reject) {
    Future.sync(run).then<void>(
      (result) {
        resolve.callAsFunction(null, result);
      },
      onError: (Object error, StackTrace stack) {
        reject.callAsFunction(null, _JsError(error.toString()));
      },
    );
  }).toJS,
);
