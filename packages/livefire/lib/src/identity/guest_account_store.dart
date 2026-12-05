import 'dart:convert';

import 'guest_account_client.dart';

/// Durable client-side storage for the device account: the DID, its
/// display handle, the current `gs_` session and — the actual
/// credential — the ES256 **private** recovery key. The node never sees
/// the private half; losing it loses the account (there is no server
/// side secret to restore from).
///
/// Implementations:
/// - [MemoryGuestAccountStore] — the VM default; volatile, for tests
///   and throwaway sessions;
/// - [WebGuestAccountStore] — the browser default (origin-scoped
///   storage, reached through a conditional import);
/// - supply your own for durable desktop/mobile storage (a file in the
///   app's documents dir, a keychain entry, …) — anything that survives
///   restarts keeps the same DID.
abstract interface class GuestAccountStore {
  Future<GuestDeviceAccount?> load();
  Future<void> save(GuestDeviceAccount account);
  Future<void> clear();
}

/// One stored device account: the identity (`did`/`handle`), the last
/// minted session (renewed on every [LivefireIdentity.ensureGuest]) and
/// the recovery keypair parameters.
final class GuestDeviceAccount {
  GuestDeviceAccount({
    required this.did,
    required this.handle,
    required this.recoveryKey,
    this.session,
    this.sessionExpiresAt,
  });

  final String did;

  /// Display handle; may be empty (the DID is the identity).
  final String handle;

  /// The private recovery JWK (`{kty, crv, x, y, d}`).
  final Map<String, dynamic> recoveryKey;

  /// The last `gs_` guest session, if one was stored.
  final String? session;
  final DateTime? sessionExpiresAt;

  Map<String, dynamic> toJson() => {
        'did': did,
        'handle': handle,
        'recoveryKey': recoveryKey,
        'session': ?session,
        'sessionExpiresAt': ?sessionExpiresAt?.toUtc().toIso8601String(),
      };

  static GuestDeviceAccount fromJson(Map<String, dynamic> json) =>
      GuestDeviceAccount(
        did: json['did'] as String,
        handle: (json['handle'] as String?) ?? '',
        recoveryKey:
            Map<String, dynamic>.from(json['recoveryKey'] as Map),
        session: json['session'] as String?,
        sessionExpiresAt: json['sessionExpiresAt'] is String
            ? DateTime.parse(json['sessionExpiresAt'] as String)
            : null,
      );

  String encode() => jsonEncode(toJson());

  static GuestDeviceAccount decode(String text) =>
      fromJson(jsonDecode(text) as Map<String, dynamic>);
}

/// Volatile in-process store (tests, throwaway sessions).
final class MemoryGuestAccountStore implements GuestAccountStore {
  GuestDeviceAccount? _account;

  @override
  Future<GuestDeviceAccount?> load() async => _account;

  @override
  Future<void> save(GuestDeviceAccount account) async => _account = account;

  @override
  Future<void> clear() async => _account = null;
}

/// The default store for the platform: browser storage on the web,
/// memory on the VM (bring your own durable store for desktop/mobile)
/// — selected by `guest_account_store_platform.dart`.
