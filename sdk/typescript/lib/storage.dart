part of 'api.dart';

@JS('indexedDB')
external web.IDBFactory? get _indexedDb;

@JS('crypto')
external web.Crypto get _crypto;

abstract class _Storage {
  Future<JSString?> read(String key);
  Future<void> write(String key, String value);
}

@JSExport()
class _StorageApi {
  _StorageApi(this._storage);
  final _Storage _storage;

  JSPromise<JSString?> get(String key) => _promise(() => _storage.read(key));
  JSPromise<JSAny?> set(String key, String value) => _promise(() async {
    await _storage.write(key, value);
    return null;
  });
}

KeystoreStorageRef _storageRef(_Storage storage) =>
    KeystoreStorageRef(createJSInteropWrapper(_StorageApi(storage)));

class _MemoryStorage implements _Storage {
  final _data = <String, String>{};

  @override
  Future<JSString?> read(String key) async => _data[key]?.toJS;

  @override
  Future<void> write(String key, String value) async => _data[key] = value;
}

class _IndexedDbStorage implements _Storage {
  _IndexedDbStorage(String? name) : _name = name ?? 'openfire-keystore';
  static const _store = 'identities';
  final String _name;

  Future<web.IDBDatabase> _open() {
    final request = _indexedDb!.open(_name, 1);
    final result = Completer<web.IDBDatabase>();
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_store);
    }).toJS;
    request.onsuccess = ((web.Event _) {
      result.complete(request.result as web.IDBDatabase);
    }).toJS;
    request.onerror = ((web.Event _) {
      result.completeError(
        StateError(request.error?.message ?? 'IndexedDB open failed'),
      );
    }).toJS;
    return result.future;
  }

  Future<JSAny?> _transaction(
    String mode,
    web.IDBRequest Function(web.IDBObjectStore) operation,
  ) async {
    final db = await _open();
    try {
      final tx = db.transaction(_store.toJS, mode);
      final request = operation(tx.objectStore(_store));
      final result = Completer<JSAny?>();
      tx.oncomplete = ((web.Event _) => result.complete(request.result)).toJS;
      tx.onabort = ((web.Event _) => result.completeError(
        StateError(tx.error?.message ?? 'IndexedDB transaction aborted'),
      )).toJS;
      return await result.future;
    } finally {
      db.close();
    }
  }

  @override
  Future<JSString?> read(String key) async =>
      await _transaction('readonly', (store) => store.get(key.toJS))
          as JSString?;

  @override
  Future<void> write(String key, String value) async {
    await _transaction('readwrite', (store) => store.put(value.toJS, key.toJS));
  }
}

/// Reads and writes the version-1 npm keystore envelope. The browser's
/// WebCrypto API performs key derivation and authenticated encryption.
@JSExport()
class _EncryptedKeystore {
  _EncryptedKeystore(this._storage, this._key, this._passphrase);
  final KeystoreStorageRef _storage;
  final String _key;
  final String? _passphrase;

  JSPromise<KeystoreEntry?> load() => _promise(_load);

  Future<KeystoreEntry?> _load() async {
    final stored = (await _storage.get(_key).toDart)?.toDart;
    if (stored == null || stored.isEmpty) return null;
    try {
      final envelope = jsonDecode(stored) as Map<String, dynamic>;
      if (envelope['v'] != 1) return null;
      final key = switch (envelope['mode']) {
        'passphrase' => await _derive(
          _passphrase ?? '',
          _decode(envelope['salt']),
        ),
        'device' => await _importAes(_decode(envelope['key'])),
        _ => throw const FormatException('Invalid keystore mode'),
      };
      final bytes =
          await _crypto.subtle
                  .decrypt(
                    _gcm(_decode(envelope['iv'])),
                    key,
                    _decode(envelope['blob']).toJS,
                  )
                  .toDart
              as JSArrayBuffer;
      return KeystoreEntry(_jsonParse(utf8.decode(bytes.toDart.asUint8List())));
    } catch (_) {
      return null;
    }
  }

  JSPromise<JSAny?> save(KeystoreEntry entry) => _promise(() => _save(entry));

  Future<JSAny?> _save(KeystoreEntry entry) async {
    final passphrase = _passphrase;
    final salt = passphrase == null ? Uint8List(0) : _random(16);
    final raw = passphrase == null ? _random(32) : null;
    final key = raw == null
        ? await _derive(passphrase!, salt)
        : await _importAes(raw);
    final iv = _random(12);
    final ciphertext =
        await _crypto.subtle
                .encrypt(
                  _gcm(iv),
                  key,
                  utf8.encode(jsonEncode(_map(entry))).toJS,
                )
                .toDart
            as JSArrayBuffer;
    await _storage
        .set(
          _key,
          jsonEncode({
            'v': 1,
            'mode': raw == null ? 'passphrase' : 'device',
            'salt': _encode(salt),
            'iv': _encode(iv),
            'blob': _encode(ciphertext.toDart.asUint8List()),
            if (raw != null) 'key': _encode(raw),
          }),
        )
        .toDart;
    return null;
  }

  JSPromise<JSAny?> clear() => _storage.set(_key, '');
}

JSObject _gcm(Uint8List iv) => JSObject()
  ..['name'] = 'AES-GCM'.toJS
  ..['iv'] = iv.toJS;

JSArray<JSString> get _keyUsage => ['encrypt'.toJS, 'decrypt'.toJS].toJS;

Future<web.CryptoKey> _importAes(Uint8List bytes) => _crypto.subtle
    .importKey('raw', bytes.toJS, 'AES-GCM'.toJS, false, _keyUsage)
    .toDart;

Future<web.CryptoKey> _derive(String passphrase, Uint8List salt) async {
  final subtle = _crypto.subtle;
  final material = await subtle
      .importKey(
        'raw',
        utf8.encode(passphrase).toJS,
        'PBKDF2'.toJS,
        false,
        ['deriveKey'.toJS].toJS,
      )
      .toDart;
  final pbkdf2 = JSObject()
    ..['name'] = 'PBKDF2'.toJS
    ..['salt'] = salt.toJS
    ..['iterations'] = 150000.toJS
    ..['hash'] = 'SHA-256'.toJS;
  return await subtle
          .deriveKey(
            pbkdf2,
            material,
            _jsObject({'name': 'AES-GCM', 'length': 256}),
            false,
            _keyUsage,
          )
          .toDart
      as web.CryptoKey;
}

Uint8List _random(int length) =>
    (_crypto.getRandomValues(Uint8List(length).toJS) as JSUint8Array).toDart;

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
Uint8List _decode(String text) => base64Url.decode(base64Url.normalize(text));
