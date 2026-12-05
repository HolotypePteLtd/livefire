import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

/// The guest-credential custody key is missing or unusable — the node
/// cannot start its identity/world surfaces (fail closed, never store
/// plaintext). The message is operator-facing.
final class CredentialKeyException implements Exception {
  const CredentialKeyException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A stored credential could not be decrypted: wrong
/// `LIVEFIRE_CREDENTIALS_KEY`, a tampered row, or a row written before
/// encryption was enabled. The message names the DID so an operator can
/// rotate or re-provision that account.
final class CredentialCipherException implements Exception {
  const CredentialCipherException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Encrypts guest PDS app passwords at rest (docs/identity.md →
/// "Credential custody").
///
/// - AES-256-GCM, a fresh 96-bit nonce per record, 128-bit tag;
/// - the DID is the AAD, so a ciphertext row cannot be swapped between
///   accounts;
/// - stored form `v1.<base64url nonce>.<base64url ciphertext+tag>`;
/// - the key comes from `LIVEFIRE_CREDENTIALS_KEY` in the node's
///   environment — base64 (or base64url) of exactly 32 bytes, e.g.
///   `openssl rand -base64 32`. It lives OUTSIDE the database: leaking
///   a database dump or backup does not leak guest credentials, and
///   rotating the operator key is a deliberate re-encryption operation.
///
/// Reads fail closed with [CredentialCipherException] on anything that
/// is not a `v1.` record the key can authenticate — including rows
/// written before encryption existed (re-provision or rotate those).
final class CredentialCipher {
  CredentialCipher(Uint8List key) {
    if (key.length != 32) {
      throw const CredentialKeyException(
          'LIVEFIRE_CREDENTIALS_KEY must be exactly 32 bytes of base64 '
          '(generate with: openssl rand -base64 32)');
    }
    _key = key;
  }

  /// The operator key from the environment. Throws
  /// [CredentialKeyException] with an operator-facing message when
  /// `LIVEFIRE_CREDENTIALS_KEY` is missing, not base64, or not 32
  /// bytes — callers treat that as fatal (fail closed).
  factory CredentialCipher.fromEnvironment(
      {Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final raw = env['LIVEFIRE_CREDENTIALS_KEY']?.trim() ?? '';
    if (raw.isEmpty) {
      throw const CredentialKeyException(
          'LIVEFIRE_CREDENTIALS_KEY is not set, but guest credentials '
          'would be persisted. Livefire fails closed instead of storing '
          'PDS passwords in plaintext. Set it to 32 bytes of base64 in '
          'the node\'s environment, e.g. '
          'LIVEFIRE_CREDENTIALS_KEY="\$(openssl rand -base64 32)"');
    }
    Uint8List decoded;
    try {
      final normalized = raw.replaceAll('-', '+').replaceAll('_', '/');
      decoded = base64.decode(
          normalized.padRight((normalized.length + 3) & ~3, '='));
    } on FormatException {
      throw CredentialKeyException(
          'LIVEFIRE_CREDENTIALS_KEY is not valid base64 (expected 32 '
          'bytes, e.g. openssl rand -base64 32)');
    }
    return CredentialCipher(decoded);
  }

  /// A fixed test key — never use in production.
  factory CredentialCipher.testKey() => CredentialCipher(
      Uint8List.fromList(List.generate(32, (i) => i * 7 + 1)));

  late final Uint8List _key;
  final _random = Random.secure();

  static const _version = 'v1';

  /// True when [stored] is a ciphertext record this cipher wrote.
  static bool isEncrypted(String stored) => stored.startsWith('$_version.');

  String encrypt(String did, String plaintext) {
    final nonce = Uint8List(12);
    for (var i = 0; i < nonce.length; i++) {
      nonce[i] = _random.nextInt(256);
    }
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        true,
        AEADParameters(
          KeyParameter(_key),
          128,
          nonce,
          utf8.encode(did),
        ),
      );
    final encrypted =
        cipher.process(Uint8List.fromList(utf8.encode(plaintext)));
    return '$_version.${_b64(nonce)}.${_b64(encrypted)}';
  }

  String decrypt(String did, String stored) {
    final parts = stored.split('.');
    if (parts.length != 3 || parts[0] != _version) {
      throw CredentialCipherException(
          'guest credential for $did is not an encrypted v1 record '
          '(pre-encryption or corrupt row): rotate or re-provision the '
          'account (POST /panel/api/ident/rotate-credential)');
    }
    final Uint8List nonce;
    final Uint8List ciphertext;
    try {
      nonce = _unb64(parts[1]);
      ciphertext = _unb64(parts[2]);
    } on FormatException {
      throw CredentialCipherException(
          'guest credential for $did is corrupt (malformed ciphertext)');
    }
    if (nonce.length != 12 || ciphertext.length < 16) {
      throw CredentialCipherException(
          'guest credential for $did is corrupt (bad lengths)');
    }
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
        false,
        AEADParameters(
          KeyParameter(_key),
          128,
          nonce,
          utf8.encode(did),
        ),
      );
    final Uint8List plain;
    try {
      plain = cipher.process(ciphertext);
    } on InvalidCipherTextException {
      throw CredentialCipherException(
          'guest credential for $did could not be decrypted: '
          'LIVEFIRE_CREDENTIALS_KEY does not match the key that '
          'encrypted this row (or the row was tampered with)');
    }
    return utf8.decode(plain);
  }

  /// Generates a fresh guest PDS password (same alphabet/length as the
  /// account host's generator — used by rotation).
  static String generatePassword() {
    const alphabet = 'abcdefghjkmnpqrstuvwxyz23456789';
    final random = Random.secure();
    return String.fromCharCodes([
      for (var i = 0; i < 28; i++)
        alphabet.codeUnitAt(random.nextInt(alphabet.length)),
    ]);
  }

  static String _b64(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  static Uint8List _unb64(String value) =>
      base64Url.decode(value.padRight((value.length + 3) & ~3, '='));
}
