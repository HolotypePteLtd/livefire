part of 'api.dart';

@JSExport()
class DeviceAccountApi {
  JSPromise<DeviceAccountRef> create(DeviceAccountOptions options) =>
      _promise(() => _create(options));

  Future<DeviceAccountRef> _create(DeviceAccountOptions options) async {
    final keystore =
        options.keystore ??
        _Module().openKeystore(
          KeystoreOptions(_jsObject({'passphrase': ?options.passphrase})),
        );
    final store = _GuestKeystore(keystore);
    final identity = lf.LivefireIdentity(
      nodeUrl: Uri.parse(options.host),
      store: store,
    );
    final cached = await store.load();
    final expiry = cached?.sessionExpiresAt;
    final lf.GuestPlayerSession session;
    if (cached != null &&
        cached.session != null &&
        expiry != null &&
        expiry.isAfter(DateTime.now())) {
      session = lf.GuestPlayerSession(
        did: cached.did,
        handle: cached.handle,
        session: cached.session!,
        sessionExpiresAt: expiry,
      );
    } else {
      session = await identity.ensureGuest(room: options.roomKey);
    }
    return _device(identity, session, keystore);
  }

  JSPromise<DeviceAccountRef> recover(RecoverAccountOptions options) =>
      _promise(() => _recover(options));

  Future<DeviceAccountRef> _recover(RecoverAccountOptions options) async {
    final keystore = options.keystore;
    final identity = lf.LivefireIdentity(
      nodeUrl: Uri.parse(options.host),
      store: _GuestKeystore(keystore),
    );
    final session = await _recoverIdentity(identity, options.roomKey);
    return _device(identity, session, keystore);
  }

  DeviceAccountRef _device(
    lf.LivefireIdentity identity,
    lf.GuestPlayerSession session,
    KeystoreRef keystore,
  ) => DeviceAccountRef(
    createJSInteropWrapper(DeviceAccount(identity, session, keystore)),
  );
}

@JSExport()
class DeviceAccount {
  DeviceAccount(this._identity, this._session, this._keystore)
    : _playUrl = _session.playUrl;

  final lf.LivefireIdentity _identity;
  final lf.GuestPlayerSession _session;
  final KeystoreRef _keystore;
  Uri? _playUrl;

  String get did => _session.did;
  String get handle => _session.handle;
  String get session => _session.session;
  String get sessionExpiresAt => _session.sessionExpiresAt.toIso8601String();
  String? get panelSession => _session.panelSession;
  KeystoreRef get keystore => _keystore;

  JSPromise<RoomRef> joinRoom(DeviceRoomOptions options) =>
      _promise(() => _joinRoom(options));

  Future<RoomRef> _joinRoom(DeviceRoomOptions options) async {
    final roomKey = options.roomKey;
    Future<Uri> refresh() => _identity.playUrl(roomKey);
    final Uri url;
    if ((_session.roomKey == roomKey ? _playUrl : null) case final initial?) {
      url = initial;
      _playUrl = null;
    } else {
      url = await refresh();
    }
    return _join(options, invitedUrl: url, refresh: refresh);
  }
}

class _GuestKeystore implements lf.GuestAccountStore {
  _GuestKeystore(this._keystore);
  final KeystoreRef _keystore;
  String? _createdAt;

  @override
  Future<lf.GuestDeviceAccount?> load() async {
    final entry = await _keystore.load().toDart;
    if (entry == null) return null;
    _createdAt = entry.createdAt;
    return lf.GuestDeviceAccount(
      did: entry.did,
      handle: entry.handle,
      recoveryKey: _map(entry.privateJwk),
      session: entry.session?.token,
      sessionExpiresAt: DateTime.tryParse(entry.session?.expiresAt ?? ''),
    );
  }

  @override
  Future<void> save(lf.GuestDeviceAccount account) async {
    final key = account.recoveryKey;
    await _keystore
        .save(
          KeystoreEntry(
            _jsObject({
              'did': account.did,
              'handle': account.handle,
              'privateJwk': key,
              'publicJwk': {
                for (final field in ['kty', 'crv', 'x', 'y']) field: key[field],
              },
              'createdAt': _createdAt ??= DateTime.now()
                  .toUtc()
                  .toIso8601String(),
              if (account.session != null && account.sessionExpiresAt != null)
                'session': {
                  'token': account.session,
                  'expiresAt': account.sessionExpiresAt!.toIso8601String(),
                },
            }),
          ),
        )
        .toDart;
  }

  @override
  Future<void> clear() async {
    await _keystore.clear().toDart;
  }
}

Future<lf.GuestPlayerSession> _recoverIdentity(
  lf.LivefireIdentity identity,
  String? room,
) async {
  try {
    return await identity.recover(room: room);
  } on lf.GuestIdentityException catch (error) {
    if (error.statusCode case final status?) {
      throw StateError('recovery failed ($status): ${error.message}');
    }
    rethrow;
  }
}
