import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:atproto/atproto.dart' as atp;
import 'package:atproto_core/atproto_core.dart' as core;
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
  const PdsBlobRef({
    required this.cid,
    required this.mimeType,
    required this.size,
  });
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

/// Writes into a guest account's repo on the node's PDS via `package:atproto`.
class GuestRepoWriter {
  GuestRepoWriter({
    required this.pdsUrl,
    http.Client? httpClient,
  }) : _httpClient = httpClient ?? http.Client();

  /// The PDS origin (the node's `ident.pdsUrl`).
  final Uri pdsUrl;

  final http.Client _httpClient;
  bool _closed = false;

  core.Protocol get _protocol =>
      pdsUrl.scheme == 'http' ? core.Protocol.http : core.Protocol.https;

  String get _service => pdsUrl.authority;

  Future<http.Response> _postClient(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) => _httpClient.post(url, headers: headers, body: body, encoding: encoding);

  Future<http.Response> _getClient(Uri url, {Map<String, String>? headers}) =>
      _httpClient.get(url, headers: headers);

  atp.ATProto _clientFor(String accessJwt, {String did = ''}) =>
      atp.ATProto.fromSession(
        core.Session(
          did: did,
          handle: '',
          accessJwt: accessJwt,
          refreshJwt: '',
        ),
        protocol: _protocol,
        service: _service,
        getClient: _getClient,
        postClient: _postClient,
      );

  atp.ATProto _anonymousClient({Map<String, String>? headers}) =>
      atp.ATProto.anonymous(
        protocol: _protocol,
        service: _service,
        headers: headers,
        getClient: _getClient,
        postClient: _postClient,
      );

  void _checkOpen() {
    if (_closed) throw StateError('guest repo writer is closed');
  }

  Future<T> _guard<T>(String op, Future<T> Function() run) async {
    _checkOpen();
    try {
      return await run();
    } on GuestRepoException {
      rethrow;
    } on core.XRPCException catch (error) {
      throw GuestRepoException(
        'PDS $op failed (${error.response.status.code} ${error.response.data.error})',
      );
    } on http.ClientException catch (error) {
      throw GuestRepoException('PDS $op unreachable ($error)');
    } on FormatException catch (error) {
      throw GuestRepoException('PDS $op returned malformed JSON ($error)');
    } catch (error) {
      throw GuestRepoException('PDS $op failed ($error)');
    }
  }

  /// `POST /xrpc/com.atproto.server.createSession` via `package:atproto`.
  Future<GuestSessionTokens> createSession({
    required String handle,
    required String password,
  }) => _guard('createSession', () async {
    final res = await atp.createSession(
      identifier: handle,
      password: password,
      protocol: _protocol,
      service: _service,
      client: _postClient,
    );
    final s = res.data;
    if (s.accessJwt.isEmpty || s.refreshJwt.isEmpty || !s.did.startsWith('did:')) {
      throw const GuestRepoException(
        'PDS returned no session tokens (wrong stored credentials?)',
      );
    }
    return GuestSessionTokens(
      accessJwt: s.accessJwt,
      refreshJwt: s.refreshJwt,
      did: s.did,
    );
  });

  /// `POST /xrpc/com.atproto.server.updatePassword` (PDS-specific extension
  /// not yet in the `com.atproto.server` lexicon).
  Future<void> updatePassword(
    String accessJwt, {
    required String oldPassword,
    required String newPassword,
  }) => _guard('updatePassword', () async {
    final response = await _httpClient.post(
      pdsUrl.replace(path: '/xrpc/com.atproto.server.updatePassword'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $accessJwt',
      },
      body: jsonEncode({
        'oldPassword': oldPassword,
        'newPassword': newPassword,
      }),
    );
    if (response.statusCode != 200) {
      throw GuestRepoException('PDS updatePassword failed (${response.statusCode})');
    }
  });

  /// `POST /xrpc/com.atproto.server.refreshSession` via `package:atproto`.
  Future<GuestSessionTokens> refreshSession(
    String did, {
    required String refreshJwt,
  }) => _guard('refreshSession', () async {
    final res = await atp.refreshSession(
      refreshJwt: refreshJwt,
      protocol: _protocol,
      service: _service,
      client: _postClient,
    );
    final s = res.data;
    if (s.accessJwt.isEmpty ||
        s.refreshJwt.isEmpty ||
        !s.did.startsWith('did:') ||
        (did.isNotEmpty && s.did != did)) {
      throw const GuestRepoException(
        'PDS returned no session tokens (wrong stored credentials?)',
      );
    }
    return GuestSessionTokens(
      accessJwt: s.accessJwt,
      refreshJwt: s.refreshJwt,
      did: s.did,
    );
  });

  /// `POST /xrpc/com.atproto.admin.updateAccountPassword` via `package:atproto`.
  Future<void> adminResetPassword({
    required String did,
    required String newPassword,
    required String adminPassword,
  }) => _guard('updateAccountPassword', () async {
    final auth = 'Basic ${base64.encode(utf8.encode('admin:$adminPassword'))}';
    await _anonymousClient(headers: {'Authorization': auth})
        .admin
        .updateAccountPassword(did: did, password: newPassword);
  });

  /// `POST /xrpc/com.atproto.repo.uploadBlob` via `package:atproto`.
  Future<PdsBlobRef> uploadBlob(
    String accessJwt,
    List<int> bytes, {
    String mimeType = 'application/octet-stream',
  }) => _guard('uploadBlob', () async {
    final res = await _clientFor(accessJwt).repo.uploadBlob(
      bytes: Uint8List.fromList(bytes),
      $headers: {'content-type': mimeType},
    );
    final blob = res.data.blob;
    final cid = blob.ref.link;
    if (cid.isEmpty) {
      throw const GuestRepoException('PDS uploadBlob returned no cid');
    }
    return PdsBlobRef(
      cid: cid,
      mimeType: blob.mimeType.isNotEmpty ? blob.mimeType : mimeType,
      size: blob.size > 0 ? blob.size : bytes.length,
    );
  });

  /// `POST /xrpc/com.atproto.repo.createRecord` / `putRecord` via `package:atproto`.
  Future<PdsRecordRef> createRecord(
    String accessJwt, {
    required String did,
    required String collection,
    required Map<String, dynamic> record,
    String? rkey,
    bool replace = false,
  }) => _guard(replace ? 'putRecord' : 'createRecord', () async {
    final client = _clientFor(accessJwt, did: did);
    if (replace && rkey != null && rkey.isNotEmpty) {
      final res = await client.repo.putRecord(
        repo: did,
        collection: collection,
        rkey: rkey,
        record: record,
      );
      return PdsRecordRef(uri: res.data.uri.toString(), cid: res.data.cid);
    }
    final res = await client.repo.createRecord(
      repo: did,
      collection: collection,
      rkey: rkey != null && rkey.isNotEmpty ? rkey : null,
      record: record,
    );
    return PdsRecordRef(uri: res.data.uri.toString(), cid: res.data.cid);
  });

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _httpClient.close();
  }
}
