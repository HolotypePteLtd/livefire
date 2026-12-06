import 'dart:convert';
import 'dart:typed_data';

import 'package:atproto/atproto.dart' as atp;
import 'package:atproto_core/atproto_core.dart' as core;
import 'package:http/http.dart' as http;

import 'catalog.dart';

export 'catalog.dart';

/// Why a hub write or read failed.
final class HubException implements Exception {
  const HubException(this.message, {this.status, this.code});
  final String message;
  final int? status;
  final String? code;
  @override
  String toString() => message;
}

/// The repository refused the token: re-issue it (a guest re-runs
/// `ensureGuest`, an account signs in again) and retry.
final class HubAuthRequired extends HubException {
  const HubAuthRequired([super.message = 'The repository refused this token.'])
    : super(status: 401);
}

/// The repository holds something this writer must not replace.
final class HubConflict extends HubException {
  const HubConflict([super.message = 'The record changed under this write.'])
    : super(status: 409);
}

/// Who publishes and where: a repository (the DID's own) on a PDS, with a
/// PDS access token for it. A guest device identity's session carries one
/// (`GuestPlayerSession`); any account session that can produce an access
/// token for its own repo fits the same shape.
final class HubCredentials {
  const HubCredentials({
    required this.did,
    required this.pdsUrl,
    required this.accessToken,
  });

  /// The injected HTTP client authorizes requests for this repo (e.g. DPoP).
  const HubCredentials.delegated({required this.did, required this.pdsUrl})
    : accessToken = '';

  final String did;
  final Uri pdsUrl;
  final String accessToken;
}

/// A record the developer's repository now holds.
final class PublishedRecord {
  const PublishedRecord({
    required this.uri,
    required this.cid,
    required this.rkey,
    required this.created,
  });

  final String uri, cid, rkey;

  /// Whether this call created the record (false: replaced it in place).
  final bool created;
}

/// Publishes games from the developer's own identity, in one call: every
/// image is uploaded as a blob to the developer's repository, then the
/// catalog record is written at [GameListing]'s key — created the first
/// time, swapped against its previous CID afterwards (re-publishing updates
/// in place), and deleted on unpublish. Plain atproto XRPC against the PDS
/// (`com.atproto.repo.uploadBlob`, `putRecord`, `deleteRecord`); no Livefire
/// node is involved in the write, which is the point: the network is the
/// catalog.
final class HubPublisher {
  HubPublisher({http.Client? client}) : _http = client ?? http.Client();

  final http.Client _http;
  static const _maxBody = 6 * 1024 * 1024;

  void close() => _http.close();

  /// Writes [listing] to the developer's repository. Without [rkey] a fresh
  /// TID is used (a new game); with one, that record is replaced in place
  /// unless [expectedCid] is given and no longer matches ([HubConflict]).
  Future<PublishedRecord> publish(
    HubCredentials who,
    GameListing listing, {
    Set<String>? updatedFields,
    String? rkey,
    String? expectedCid,
    bool createOnly = false,
  }) async {
    final key = rkey ?? tid();
    if (!isTid(key)) {
      throw const FormatException('A game record key must be a TID.');
    }
    final icon = listing.icon == null
        ? null
        : await _upload(who, listing.icon!);
    final shots = [
      for (final shot in listing.screenshots) await _upload(who, shot),
    ];
    final record = listing.toRecord(icon: icon, screenshots: shots);
    final existing = await _read(who, catalogCollection, key);
    final current = existing?['cid'] as String?;
    if (createOnly && current != null ||
        expectedCid != null && current != expectedCid) {
      throw const HubConflict('The listing changed since it was read.');
    }
    if (current != null) {
      final stored = existing?['value'];
      if (stored is Map && stored[r'$type'] != catalogCollection) {
        throw const HubConflict('Another record holds this key.');
      }
      // An editor can expose a subset of the catalog fields. Carry forward
      // the others, including blob references and future lexicon fields.
      if (updatedFields != null && stored is Map<String, dynamic>) {
        final edits = Map.of(record);
        record
          ..clear()
          ..addAll(stored);
        for (final field in updatedFields) {
          if (edits.containsKey(field)) {
            record[field] = edits[field];
          } else {
            record.remove(field);
          }
        }
      }
    }
    final body = {
      'repo': who.did,
      'collection': catalogCollection,
      'rkey': key,
      'record': record,
      'swapRecord': ?current,
    };
    final result = await _post(
      who,
      current == null
          ? 'com.atproto.repo.createRecord'
          : 'com.atproto.repo.putRecord',
      body,
    );
    final uri = result['uri'], cid = result['cid'];
    if (uri != 'at://${who.did}/$catalogCollection/$key' ||
        cid is! String ||
        cid.isEmpty) {
      throw const HubException(
        'The PDS returned an unexpected record address.',
      );
    }
    return PublishedRecord(
      uri: uri as String,
      cid: cid,
      rkey: key,
      created: current == null,
    );
  }

  atp.ATProto _atp(HubCredentials who) {
    final protocol = who.pdsUrl.scheme == 'http'
        ? core.Protocol.http
        : core.Protocol.https;
    Future<http.Response> getClient(
      Uri url, {
      Map<String, String>? headers,
    }) => _send(
      http.Request('GET', url)..headers.addAll(headers ?? const {}),
    );
    Future<http.Response> postClient(
      Uri url, {
      Map<String, String>? headers,
      Object? body,
      Encoding? encoding,
    }) {
      final req = http.Request('POST', url)
        ..headers.addAll(headers ?? const {});
      if (body is List<int>) {
        req.bodyBytes = body;
      } else if (body is String) {
        req.body = body;
      }
      return _send(req);
    }

    if (who.accessToken.isNotEmpty) {
      return atp.ATProto.fromSession(
        core.Session(
          did: who.did,
          handle: '',
          accessJwt: who.accessToken,
          refreshJwt: '',
        ),
        protocol: protocol,
        service: who.pdsUrl.authority,
        getClient: getClient,
        postClient: postClient,
      );
    }
    return atp.ATProto.anonymous(
      protocol: protocol,
      service: who.pdsUrl.authority,
      getClient: getClient,
      postClient: postClient,
    );
  }

  Never _rethrowXrpc(core.XRPCException error) {
    final status = error.response.status.code;
    final code = error.response.data.error;
    if (status == 401 || status == 403) {
      throw HubAuthRequired(
        code.isEmpty
            ? 'The repository refused this token.'
            : 'The repository refused this token ($code).',
      );
    }
    if (code == 'InvalidSwap' || code == 'RecordAlreadyExists') {
      throw const HubConflict();
    }
    throw HubException(
      'The PDS refused the request ($status${code.isEmpty ? '' : ', $code'}).',
      status: status,
      code: code.isEmpty ? null : code,
    );
  }

  /// Removes the game: deletes its catalog record via `package:atproto`.
  Future<void> unpublish(
    HubCredentials who,
    String rkey, {
    String? expectedCid,
  }) async {
    try {
      await _atp(who).repo.deleteRecord(
        repo: who.did,
        collection: catalogCollection,
        rkey: rkey,
        swapRecord: expectedCid,
      );
    } on core.XRPCException catch (error) {
      _rethrowXrpc(error);
    }
  }

  /// Uploads one static file via `package:atproto`.
  Future<Map<String, dynamic>> uploadBuildFile(
    HubCredentials who,
    Uint8List bytes,
  ) async {
    if (bytes.length > 16 * 1024 * 1024) {
      throw const FormatException('File exceeds 16 MiB.');
    }
    try {
      final res = await _atp(who).repo.uploadBlob(
        bytes: bytes,
        $headers: {'content-type': 'application/octet-stream'},
      );
      final blob = res.data.blob.toJson();
      if (blob['size'] != bytes.length ||
          blob['mimeType'] is! String ||
          blob['ref'] is! Map ||
          (blob['ref'] as Map)[r'$link'] is! String) {
        throw const HubException('Unexpected file upload response.');
      }
      return blob;
    } on core.XRPCException catch (error) {
      _rethrowXrpc(error);
    }
  }

  /// The client hashes the manifest to obtain the key. Existing builds are read back
  /// for verification by the caller, so a retry never overwrites a release.
  Future<Map<String, dynamic>> saveBuild(
    HubCredentials who,
    String key,
    Map<String, dynamic> manifest,
  ) async {
    const collection = 'dev.livefire.game.build';
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(key) ||
        manifest[r'$type'] != collection ||
        utf8.encode(jsonEncode(manifest)).length > 80 * 1024) {
      throw const FormatException('Invalid build.');
    }
    final existing = await _read(who, collection, key);
    if (existing != null) {
      return {...existing, 'uri': 'at://${who.did}/$collection/$key'};
    }
    try {
      final created = await _post(who, 'com.atproto.repo.createRecord', {
        'repo': who.did,
        'collection': collection,
        'rkey': key,
        'record': manifest,
      });
      return {...created, 'value': manifest};
    } on HubException {
      final raced = await _read(who, collection, key);
      if (raced == null) rethrow;
      return {...raced, 'uri': 'at://${who.did}/$collection/$key'};
    }
  }

  /// Publishes one activity event from the game's service account.
  Future<PublishedRecord> publishActivity(
    HubCredentials who,
    ActivityEvent event, {
    String? rkey,
  }) async {
    final key = rkey ?? tid();
    if (!isTid(key)) {
      throw const FormatException('An activity record key must be a TID.');
    }
    final result = await _post(who, 'com.atproto.repo.createRecord', {
      'repo': who.did,
      'collection': activityCollection,
      'rkey': key,
      'record': event.toRecord(),
    });
    final uri = result['uri'], cid = result['cid'];
    if (uri != 'at://${who.did}/$activityCollection/$key' || cid is! String) {
      throw const HubException(
        'The PDS returned an unexpected record address.',
      );
    }
    return PublishedRecord(
      uri: uri as String,
      cid: cid,
      rkey: key,
      created: true,
    );
  }

  Future<Map<String, dynamic>> _upload(
    HubCredentials who,
    HubImage image,
  ) async {
    if (!catalogImageTypes.contains(image.mimeType)) {
      throw FormatException(
        'Images are PNG, WebP or JPEG, not ${image.mimeType}.',
      );
    }
    try {
      final res = await _atp(who).repo.uploadBlob(
        bytes: Uint8List.fromList(image.bytes),
        $headers: {'content-type': image.mimeType},
      );
      final blob = res.data.blob;
      if (blob.mimeType != image.mimeType || blob.size != image.bytes.length) {
        throw const HubException(
          'The PDS returned an unexpected blob descriptor.',
        );
      }
      return image.descriptor(blob.ref.link);
    } on core.XRPCException catch (error) {
      _rethrowXrpc(error);
    }
  }

  Future<Map<String, dynamic>?> _read(
    HubCredentials who,
    String collection,
    String rkey,
  ) async {
    try {
      final res = await _atp(who).repo.getRecord(
        repo: who.did,
        collection: collection,
        rkey: rkey,
      );
      final cid = res.data.cid;
      if (cid == null || cid.isEmpty) {
        throw const HubException('The PDS returned an unexpected record.');
      }
      return {'cid': cid, 'value': res.data.value};
    } on core.XRPCException catch (error) {
      if (error.response.status.code == 404 ||
          error.response.data.error == 'RecordNotFound') {
        return null;
      }
      _rethrowXrpc(error);
    }
  }

  Future<Map<String, dynamic>> _post(
    HubCredentials who,
    String method,
    Map<String, dynamic> body,
  ) async {
    try {
      if (method == 'com.atproto.repo.createRecord') {
        final res = await _atp(who).repo.createRecord(
          repo: body['repo'] as String,
          collection: body['collection'] as String,
          rkey: body['rkey'] as String?,
          record: Map<String, dynamic>.from(body['record'] as Map),
        );
        return {'uri': res.data.uri.toString(), 'cid': res.data.cid};
      }
      if (method == 'com.atproto.repo.putRecord') {
        final res = await _atp(who).repo.putRecord(
          repo: body['repo'] as String,
          collection: body['collection'] as String,
          rkey: body['rkey'] as String,
          record: Map<String, dynamic>.from(body['record'] as Map),
          swapRecord: body['swapRecord'] as String?,
        );
        return {'uri': res.data.uri.toString(), 'cid': res.data.cid};
      }
      throw HubException('Unsupported XRPC method: $method');
    } on core.XRPCException catch (error) {
      _rethrowXrpc(error);
    }
  }

  Future<http.Response> _send(http.Request request) async {
    request.followRedirects = false;
    final streamed = await _http
        .send(request)
        .timeout(const Duration(seconds: 30));
    final builder = BytesBuilder(copy: false);
    await for (final chunk in streamed.stream) {
      if (builder.length + chunk.length > _maxBody) {
        throw const HubException('The PDS response was too large.');
      }
      builder.add(chunk);
    }
    return http.Response.bytes(
      builder.takeBytes(),
      streamed.statusCode,
      headers: streamed.headers,
      request: request,
    );
  }
}
