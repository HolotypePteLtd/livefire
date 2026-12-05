import 'dart:async';

import '../node_store.dart';
import '../platform_store.dart';
import 'credential_cipher.dart';
import 'guest_repo.dart';

/// Why a [GuestCredentialRotator.rotate] call failed. Codes:
/// `not_found` (no credential row for the DID), `credential_locked`
/// (the row cannot be decrypted with the operator key — rotate the key
/// or re-provision), `pds_unavailable` (the PDS refused the session or
/// the update).
final class GuestCredentialRotation {
  const GuestCredentialRotation({
    required this.ok,
    this.code,
    this.reason,
    this.did,
    this.handle,
  });
  final bool ok;
  final String? code;

  /// Operator-facing detail (never sent to players).
  final String? reason;
  final String? did;
  final String? handle;
}

/// Resets a guest's PDS password and re-stores it encrypted — the
/// internal admin operation of the custody model (docs/identity.md →
/// "Credential custody"): after a suspected leak, a key change, or a
/// row that predates encryption, an operator (or automation holding a
/// panel admin session — `POST /panel/api/ident/rotate-credential`)
/// moves the account onto a fresh generated password without touching
/// the player's DID, records or recovery key.
///
/// Order of operations (a half-finished rotation is recoverable):
/// 1. read + decrypt the stored credential;
/// 2. `createSession` as the guest with it;
/// 3. PDS `updatePassword` to a fresh generated password;
/// 4. re-store, encrypted with the operator key.
///
/// If the PDS accepts step 3 but step 4 fails, the stored row is stale
/// and the next rotation reports `credential_locked` — re-provision
/// that account. Rotations of the SAME DID serialize in-process
/// (concurrent calls queue), so the final stored password always
/// matches the PDS's.
class GuestCredentialRotator {
  GuestCredentialRotator({
    required this.platform,
    required this.repoWriter,
    required this.cipher,
    DateTime Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().toUtc());

  final PlatformStore platform;
  final GuestRepoWriter repoWriter;
  final CredentialCipher cipher;
  final DateTime Function() _clock;

  final _pending = <String, Future<GuestCredentialRotation>>{};

  /// Rotates [did]'s credential; concurrent calls for the same DID
  /// queue behind each other (different DIDs proceed in parallel).
  Future<GuestCredentialRotation> rotate(String did) {
    final previous = _pending[did] ??
        Future<GuestCredentialRotation>.value(
            const GuestCredentialRotation(ok: false, code: 'noop'));
    late final Future<GuestCredentialRotation> rotation;
    rotation = previous.then((_) => _rotateLocked(did)).whenComplete(() {
      if (identical(_pending[did], rotation)) _pending.remove(did);
    });
    _pending[did] = rotation;
    return rotation;
  }

  Future<GuestCredentialRotation> _rotateLocked(String did) async {
    final stored = await platform.guestCredentialFor(did);
    if (stored == null) {
      return const GuestCredentialRotation(ok: false, code: 'not_found');
    }
    final String oldPassword;
    try {
      oldPassword = cipher.decrypt(did, stored.password);
    } on CredentialCipherException catch (error) {
      return GuestCredentialRotation(
        ok: false,
        code: 'credential_locked',
        did: did,
        reason: error.toString(),
      );
    }
    final fresh = CredentialCipher.generatePassword();
    try {
      final session = await repoWriter.createSession(
        handle: stored.handle,
        password: oldPassword,
      );
      await repoWriter.updatePassword(
        session.accessJwt,
        oldPassword: oldPassword,
        newPassword: fresh,
      );
    } on GuestRepoException {
      return const GuestCredentialRotation(
          ok: false, code: 'pds_unavailable');
    }
    await platform.addGuestCredential(StoredGuestCredential(
      did: did,
      handle: stored.handle,
      password: cipher.encrypt(did, fresh),
      createdAt: _clock(),
    ));
    return GuestCredentialRotation(ok: true, did: did, handle: stored.handle);
  }
}
