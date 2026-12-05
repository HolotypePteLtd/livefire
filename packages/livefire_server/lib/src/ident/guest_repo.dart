import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

/// Why a guest-repo write failed.
class GuestRepoException implements Exception {
  const GuestRepoException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// An app-password session against the PDS as the guest account.
class GuestSessionTokens {
  const GuestSessionTokens({
    required this.accessJwt,
    required this.refreshJwt,
    required this.did,
  });
  final String accessJwt;
  final String refreshJwt;
  final String did;
}

/// A blob the PDS accepted (`uploadBlob`'s `blob` ref).
class PdsBlobRef {
  const PdsBlobRef({required this.cid, required this.mimeType, required this.size});
  final String cid;
  final String mimeType;
  final int size;
}

/// A committed record (`at://did/collection/rkey` + its cid).
class PdsRecordRef {
  const PdsRecordRef({required this.uri, required this.cid});
  final String uri;
  final String cid;
}

/// Writes into a guest account's repo on the node's PDS, using the
/// credentials the platform store kept from account creation
/// (`guest_identity.dart` → the a07283d invite-code flow): session
/// with the stored handle + generated password, then blob upload /
/// record creation as that account. This is what makes the world's
/// creation replayable — every claim/object is an atproto record
/// (plus mesh blob) in the PLAYER's repo.
class GuestRepoWriter {
  GuestRepoWriter({
    required this.pdsUrl,
    http.Client? httpClient,
  }) : _httpClient = httpClient ?? http.Client();

  /// The PDS origin (the node's `ident.pdsUrl`).
  final Uri pdsUrl;

  final http.Client _httpClient;
  bool _closed = false;

  /// `POST /xrpc/com.atproto.server.createSession` with the stored
  /// handle + generated password.
  Future<GuestSessionTokens> createSession({
    required String handle,
    required String password,
  }) async {
    final body = await _post(
      '/xrpc/com.atproto.server.createSession',
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({'identifier': handle, 'password': password}),
      token: null,
    );
    return _tokens(body, '');
  }

  /// `POST /xrpc/com.atproto.server.updatePassword` with the account's
  /// current session — the PDS-side half of credential rotation: the
  /// old app password stops working as soon as the PDS accepts this.
  Future<void> updatePassword(
    String accessJwt, {
    required String oldPassword,
    required String newPassword,
  }) async {
    await _post(
      '/xrpc/com.atproto.server.updatePassword',
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'oldPassword': oldPassword,
        'newPassword': newPassword,
      }),
      token: accessJwt,
    );
  }

  /// `POST /xrpc/com.atproto.server.refreshSession` with the refresh JWT
  /// as bearer and NO body (the reference PDS refuses one): the PDS
  /// rotates both tokens. This is how the node re-issues a returning guest
  /// its own access token without touching the password.
  Future<GuestSessionTokens> refreshSession(
    String did, {
    required String refreshJwt,
  }) async {
    if (_closed) throw StateError('guest repo writer is closed');
    http.Response response;
    try {
      response = await _httpClient.post(
        pdsUrl.replace(path: '/xrpc/com.atproto.server.refreshSession'),
        headers: {'Authorization': 'Bearer $refreshJwt'},
      );
    } on http.ClientException catch (error) {
      throw GuestRepoException('PDS refreshSession unreachable ($error)');
    }
    if (response.statusCode != 200) {
      throw GuestRepoException(
          'PDS refreshSession failed (${response.statusCode})');
    }
    return _tokens(_decode(response.body, 'refreshSession'), did);
  }

  /// Admin `POST /xrpc/com.atproto.admin.updateAccountPassword` (basic auth
  /// `admin:<adminPassword>`; the reference PDS answers 200 with an empty
  /// body), the last-resort fallback when a guest's refresh JWT lapsed and
  /// the stored password no longer works. The caller follows with
  /// [createSession] using [newPassword].
  Future<void> adminResetPassword({
    required String did,
    required String newPassword,
    required String adminPassword,
  }) async {
    if (_closed) throw StateError('guest repo writer is closed');
    http.Response response;
    try {
      response = await _httpClient.post(
        pdsUrl.replace(
            path: '/xrpc/com.atproto.admin.updateAccountPassword'),
        headers: {
          'Content-Type': 'application/json',
          'Authorization': 'Basic '
              '${base64.encode(utf8.encode('admin:$adminPassword'))}',
        },
        body: jsonEncode({'did': did, 'password': newPassword}),
      );
    } on http.ClientException catch (error) {
      throw GuestRepoException(
          'PDS updateAccountPassword unreachable ($error)');
    }
    if (response.statusCode != 200) {
      throw GuestRepoException(
          'PDS updateAccountPassword failed (${response.statusCode})');
    }
  }

  /// Decodes a session answer's JSON object.
  Map<String, dynamic> _decode(String body, String what) {
    try {
      final parsed = jsonDecode(body);
      return parsed is Map<String, dynamic> ? parsed : <String, dynamic>{};
    } on FormatException {
      throw GuestRepoException('PDS $what returned malformed JSON');
    }
  }

  /// Parses a session answer into tokens, requiring a usable triple.
  GuestSessionTokens _tokens(
      Map<String, dynamic> decoded, String expectedDid) {
    final access = decoded['accessJwt'];
    final refresh = decoded['refreshJwt'];
    final did = decoded['did'];
    if (access is! String ||
        refresh is! String ||
        did is! String ||
        !did.startsWith('did:') ||
        (expectedDid.isNotEmpty && did != expectedDid)) {
      throw const GuestRepoException(
          'PDS returned no session tokens (wrong stored credentials?)');
    }
    return GuestSessionTokens(accessJwt: access, refreshJwt: refresh, did: did);
  }

  /// `POST /xrpc/com.atproto.repo.uploadBlob` (raw bytes).
  Future<PdsBlobRef> uploadBlob(
    String accessJwt,
    List<int> bytes, {
    String mimeType = 'application/octet-stream',
  }) async {
    final body = await _post(
      '/xrpc/com.atproto.repo.uploadBlob',
      headers: {'Content-Type': mimeType},
      body: bytes,
      token: accessJwt,
    );
    final blob = body['blob'];
    if (blob is! Map<String, dynamic>) {
      throw const GuestRepoException('PDS uploadBlob returned no blob ref');
    }
    // Live-verified reference PDS 0.4.x shape (an atproto BlobRef):
    //   {"blob": {"$type": "blob", "ref": {"$link": "bafkrei..."},
    //             "mimeType": ..., "size": ...}}
    // — no top-level cid. The legacy "cid" sibling is kept as a
    // fallback so older/dev PDS builds still work.
    final ref = blob['ref'];
    final cid = ref is Map && ref[r'$link'] is String
        ? ref[r'$link'] as String
        : blob['cid'];
    if (cid is! String || cid.isEmpty) {
      throw const GuestRepoException(
          'PDS uploadBlob returned no cid (neither ref.\$link nor cid)');
    }
    return PdsBlobRef(
      cid: cid,
      mimeType: blob['mimeType'] is String ? blob['mimeType'] as String : mimeType,
      size: blob['size'] is int ? blob['size'] as int : bytes.length,
    );
  }

  /// `POST /xrpc/com.atproto.repo.createRecord`. [rkey] is the
  /// DETERMINISTIC record key: with one derived from a durable
  /// operation ID, a retry re-writes the SAME record instead of
  /// duplicating it (the reconciliation path for a PDS-success /
  /// index-failure split).
  Future<PdsRecordRef> createRecord(
    String accessJwt, {
    required String did,
    required String collection,
    required Map<String, dynamic> record,
    String? rkey,
    bool replace = false,
  }) async {
    final body = await _post(
      replace ? '/xrpc/com.atproto.repo.putRecord' : '/xrpc/com.atproto.repo.createRecord',
      headers: {'Content-Type': 'application/json'},
      body: jsonEncode({
        'repo': did,
        'collection': collection,
        'record': record,
        if (rkey != null && rkey.isNotEmpty) 'rkey': rkey,
      }),
      token: accessJwt,
    );
    final uri = body['uri'];
    final cid = body['cid'];
    if (uri is! String || !uri.startsWith('at://') || cid is! String) {
      throw const GuestRepoException('PDS createRecord returned no ref');
    }
    return PdsRecordRef(uri: uri, cid: cid);
  }

  Future<Map<String, dynamic>> _post(
    String path, {
    required Map<String, String> headers,
    required Object body,
    required String? token,
  }) async {
    if (_closed) throw StateError('guest repo writer is closed');
    final http.Response response;
    try {
      response = await _httpClient.post(
      pdsUrl.replace(path: path),
      headers: {
        ...headers,
        if (token != null) 'Authorization': 'Bearer $token',
      },
        body: body,
      );
    } on http.ClientException catch (error) {
      // Transport failure (PDS down, DNS, refused): a repo-write
      // problem, not a caller bug — surface it as one.
      throw GuestRepoException('PDS $path unreachable ($error)');
    }
    Map<String, dynamic> decoded;
    try {
      final parsed = jsonDecode(response.body);
      decoded =
          parsed is Map<String, dynamic> ? parsed : <String, dynamic>{};
    } on FormatException {
      decoded = const {};
    }
    if (response.statusCode != 200) {
      final error = decoded['error'] is String ? decoded['error'] as String : '?';
      throw GuestRepoException(
          'PDS $path failed (${response.statusCode} $error)');
    }
    return decoded;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _httpClient.close();
  }
}
