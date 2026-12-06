import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// An EC P-256 (ES256) keypair for the guest identity ladder: the
/// public half registers with the node (`POST /ident/device-account`
/// `rotationPubJwk`), the private half never leaves the client's
/// keystore and signs the recovery assertions (`POST /ident/recover`).
///
/// Wire shapes match the node's verifier exactly (livefire_server
/// `guest_identity.dart`): JWK `{kty: 'EC', crv: 'P-256', x, y}` with
/// unpadded base64url coordinates, and compact JWS signatures as raw
/// `r||s` (64 bytes), not ASN.1.
final class Es256KeyPair {
  Es256KeyPair._(this._d, this._q);

  static final _domain = ECDomainParameters('secp256r1');

  final BigInt _d; // private scalar
  final BigInt _q; // public point as x||y would collide; see accessors

  /// The JWK private parameters (`d`, plus the public `x`/`y`).
  Map<String, dynamic> get privateJwk => {
        ...publicJwk,
        'd': _b64(_bytes(_d)),
      };

  /// The JWK public parameters, the exact `rotationPubJwk` shape.
  Map<String, dynamic> get publicJwk => {
        'kty': 'EC',
        'crv': 'P-256',
        'x': _b64(_bytes(_q >> 256)),
        'y': _b64(_bytes(_q & _mask256)),
      };

  /// Signs `{iss: did, sub: did, nonce, iat}` as a compact ES256 JWS
  /// (raw 64-byte signature), the recovery assertion the node expects.
  String signAssertion({
    required String did,
    required String nonce,
    required DateTime now,
  }) {
    final header = _b64(utf8.encode(jsonEncode({'alg': 'ES256'})));
    final payload = _b64(utf8.encode(jsonEncode({
      'iss': did,
      'sub': did,
      'nonce': nonce,
      'iat': now.millisecondsSinceEpoch ~/ 1000,
    })));
    // Deterministic ECDSA (RFC 6979): no RNG at signing time, identical
    // behavior on every platform; the node verifies with plain
    // SHA-256/ECDSA, which accepts it.
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter(ECPrivateKey(_d, _domain)));
    final signature =
        signer.generateSignature(utf8.encode('$header.$payload')) as ECSignature;
    final raw = Uint8List(64)
      ..setAll(0, _bytes(signature.r))
      ..setAll(32, _bytes(signature.s));
    return '$header.$payload.${_b64(raw)}';
  }

  /// Restores a keypair from a stored private JWK (`d` required).
  static Es256KeyPair fromPrivateJwk(Map<String, dynamic> jwk) {
    final d = _bigint(_unb64(jwk['d'] as String));
    final q = _domain.G * d;
    final encoded = q!.getEncoded(false);
    return Es256KeyPair._(
      d,
      _bigint(encoded.sublist(1, 33)) << 256 |
          _bigint(encoded.sublist(33)),
    );
  }

  /// Fresh keypair from the platform's secure random.
  static Es256KeyPair generate() {
    final secure = FortunaRandom()
      ..seed(KeyParameter(
          Uint8List.fromList(List.generate(32, (_) => Random.secure().nextInt(256)))));
    final generator = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(_domain), secure));
    final pair = generator.generateKeyPair();
    final d = pair.privateKey.d!;
    final encoded = (pair.publicKey.Q!).getEncoded(false);
    return Es256KeyPair._(
      d,
      _bigint(encoded.sublist(1, 33)) << 256 | _bigint(encoded.sublist(33)),
    );
  }

  static final _mask256 = (BigInt.one << 256) - BigInt.one;

  static String _b64(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static Uint8List _bytes(BigInt value, [int length = 32]) {
    final bytes = Uint8List(length);
    var v = value;
    for (var i = length - 1; i >= 0; i--) {
      bytes[i] = (v & BigInt.from(255)).toInt();
      v >>= 8;
    }
    return bytes;
  }

  static BigInt _bigint(List<int> bytes) {
    var result = BigInt.zero;
    for (final byte in bytes) {
      result = (result << 8) | BigInt.from(byte);
    }
    return result;
  }

  static List<int> _unb64(String value) =>
      base64Url.decode(value.padRight((value.length + 3) & ~3, '='));
}
