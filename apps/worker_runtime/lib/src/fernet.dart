import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';

import 'common.dart';

/// Encode the same authenticated tokens already stored in the worker database.
class Fernet {
  Fernet(String encoded)
    : _key = base64Url.decode(base64Url.normalize(encoded)) {
    if (_key.length != 32)
      throw const FormatException('A Fernet key has 32 bytes');
  }

  final Uint8List _key;

  Uint8List seal(List<int> plain) {
    final iv = randomBytes(16);
    final timestamp = ByteData(8)..setUint64(0, nowSeconds());
    final cipher = _cipher(iv, true).process(Uint8List.fromList(plain));
    final message = <int>[
      0x80,
      ...timestamp.buffer.asUint8List(),
      ...iv,
      ...cipher,
    ];
    return Uint8List.fromList(
      ascii.encode(base64UrlEncode([...message, ..._tag(message)])),
    );
  }

  Uint8List open(Object? token) {
    final data = base64Url.decode(
      base64Url.normalize(ascii.decode(token as List<int>)),
    );
    if (data.length < 73 || data[0] != 0x80)
      throw const FormatException('Invalid token');
    final end = data.length - 32;
    if (!equalBytes(_tag(data.sublist(0, end)), data.sublist(end))) {
      throw const FormatException('Invalid token authentication');
    }
    return _cipher(data.sublist(9, 25), false).process(data.sublist(25, end));
  }

  List<int> _tag(List<int> value) =>
      Hmac(sha256, _key.sublist(0, 16)).convert(value).bytes;

  PaddedBlockCipher _cipher(Uint8List iv, bool encrypt) =>
      PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))..init(
        encrypt,
        PaddedBlockCipherParameters(
          ParametersWithIV(KeyParameter(_key.sublist(16)), iv),
          null,
        ),
      );
}
