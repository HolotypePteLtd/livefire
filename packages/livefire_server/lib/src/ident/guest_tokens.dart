import '../node_store.dart';
import 'credential_cipher.dart';
import 'guest_identity.dart' show GuestAccount, GuestAccountException, GuestIdentityApi;
import 'guest_repo.dart';

/// What one re-issue produced: fresh tokens for the browser, the rotated
/// refresh JWT to persist (encrypted by the caller), and — when the
/// password tier ran — the new password to persist in its place.
class GuestTokenReissue {
  const GuestTokenReissue({
    required this.tokens,
    required this.refreshToken,
    this.newPassword,
  });

  final GuestSessionTokens tokens;
  final String refreshToken;
  final String? newPassword;
}

/// Re-issues a guest its OWN PDS access token — the token-source ladder
/// verified against the reference PDS (`docs/identity.md`):
///
/// 1. `refreshSession` with the stored refresh JWT (rotates both tokens);
/// 2. `createSession` with the stored password;
/// 3. admin `updateAccountPassword` (basic `admin:<adminPassword>`) with a
///    fresh random password, then `createSession` with it.
///
/// The node never signs as the player: the PDS issues every token, the
/// browser writes its own records with it. Failures of tier 1 and 2 are
/// expected over a guest's lifetime (refresh JWTs lapse) and fall through;
/// a failure of the last available tier surfaces as a [GuestRepoException].
class GuestTokenIssuer {
  GuestTokenIssuer({
    required GuestRepoWriter repo,
    required this.cipher,
    this.adminPassword,
    this.log,
  }) : _repo = repo; // ignore: prefer_initializing_formals

  final GuestRepoWriter _repo;
  final CredentialCipher cipher;

  /// The PDS admin password (node.json `ident.serviceKey`): the last tier.
  final String? adminPassword;
  final void Function(String message)? log;

  /// The PDS origin the tokens are for (what `pdsUrl` the client gets).
  Uri get pdsUrl => _repo.pdsUrl;

  /// The tokens [account] was created with — no PDS call needed at mint;
  /// null for a host that created the account without handing back tokens.
  static GuestTokenReissue? fromCreation(GuestAccount account) =>
      account.accessJwt == null || account.refreshJwt == null
          ? null
          : GuestTokenReissue(
              tokens: GuestSessionTokens(
                  accessJwt: account.accessJwt!,
                  refreshJwt: account.refreshJwt!,
                  did: account.did),
              refreshToken: account.refreshJwt!,
            );

  Future<GuestTokenReissue> reissue(StoredGuestCredential credential) async {
    final did = credential.did, handle = credential.handle;
    if (credential.refreshToken.isNotEmpty) {
      try {
        final tokens = await _repo.refreshSession(did,
            refreshJwt: cipher.decrypt(did, credential.refreshToken));
        return GuestTokenReissue(tokens: tokens, refreshToken: tokens.refreshJwt);
      } on GuestRepoException catch (error) {
        _log('refresh refused for $did ($error); trying the password');
      } on CredentialCipherException catch (error) {
        _log('stored refresh token undecryptable for $did ($error)');
      }
    }
    try {
      final tokens = await _repo.createSession(
          handle: handle, password: cipher.decrypt(did, credential.password));
      return GuestTokenReissue(tokens: tokens, refreshToken: tokens.refreshJwt);
    } on GuestRepoException catch (error) {
      _log('password session refused for $did ($error)');
    } on CredentialCipherException catch (error) {
      _log('stored password undecryptable for $did ($error)');
    }
    final admin = adminPassword;
    if (admin == null || admin.isEmpty) {
      throw const GuestAccountException(
          'no PDS admin password configured: cannot reset the guest password');
    }
    final fresh = GuestIdentityApi.generateSecret(28);
    await _repo.adminResetPassword(
        did: did, newPassword: fresh, adminPassword: admin);
    final tokens =
        await _repo.createSession(handle: handle, password: fresh);
    return GuestTokenReissue(
        tokens: tokens, refreshToken: tokens.refreshJwt, newPassword: fresh);
  }

  void _log(String message) => log?.call(message);
}
