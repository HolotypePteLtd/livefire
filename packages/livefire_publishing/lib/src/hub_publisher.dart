import 'dart:convert';
import 'dart:typed_data';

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
  Map<String, String> get _authHeaders => {
    if (accessToken.isNotEmpty) 'authorization': 'Bearer $accessToken',
  };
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

  /// Removes the game: deletes its catalog record (the hub tombstones it).
  /// The reference PDS answers an empty 200, so only the status is read.
  Future<void> unpublish(
    HubCredentials who,
    String rkey, {
    String? expectedCid,
  }) async {
    final response = await _send(
      http.Request(
          'POST',
          who.pdsUrl.resolve('/xrpc/com.atproto.repo.deleteRecord'),
        )
        ..headers.addAll({
          ...who._authHeaders,
          'content-type': 'application/json',
        })
        ..body = jsonEncode({
          'repo': who.did,
          'collection': catalogCollection,
          'rkey': rkey,
          'swapRecord': ?expectedCid,
        }),
    );
    if (response.statusCode != 200) _json(response);
  }

  /// Uploads one static file. The PDS can sniff a more specific media type.
  Future<Map<String, dynamic>> uploadBuildFile(
    HubCredentials who,
    Uint8List bytes,
  ) async {
    if (bytes.length > 16 * 1024 * 1024) {
      throw const FormatException('File exceeds 16 MiB.');
    }
    final response = await _send(
      http.Request(
          'POST',
          who.pdsUrl.resolve('/xrpc/com.atproto.repo.uploadBlob'),
        )
        ..headers.addAll({
          ...who._authHeaders,
          'content-type': 'application/octet-stream',
        })
        ..bodyBytes = bytes,
    );
    final blob = _json(response)['blob'];
    if (blob is! Map<String, dynamic> ||
        blob[r'$type'] != 'blob' ||
        blob['size'] != bytes.length ||
        blob['mimeType'] is! String ||
        blob['ref'] is! Map ||
        blob['ref'][r'$link'] is! String) {
      throw const HubException('Unexpected file upload response.');
    }
    return blob;
  }

  /// The client hashes the manifest to obtain the key. Existing builds are read back
  /// for verification by the caller, so a retry never overwrites a release.
  Future<Map<String, dynamic>> saveBuild(
    HubCredentials who,
    String key,
    Map<String, dynamic> manifest,
  ) async {
    const collection = 'sg.com.holotype.game.build';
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
    final response = await _send(
      http.Request(
          'POST',
          who.pdsUrl.resolve('/xrpc/com.atproto.repo.uploadBlob'),
        )
        ..headers.addAll({...who._authHeaders, 'content-type': image.mimeType})
        ..bodyBytes = image.bytes,
    );
    final blob = _json(response)['blob'];
    if (blob is! Map ||
        blob[r'$type'] != 'blob' ||
        blob['mimeType'] != image.mimeType ||
        blob['size'] != image.bytes.length) {
      throw const HubException(
        'The PDS returned an unexpected blob descriptor.',
      );
    }
    return image.descriptor(_link(blob));
  }

  Future<Map<String, dynamic>?> _read(
    HubCredentials who,
    String collection,
    String rkey,
  ) async {
    final response = await _send(
      http.Request(
        'GET',
        who.pdsUrl
            .resolve('/xrpc/com.atproto.repo.getRecord')
            .replace(
              queryParameters: {
                'repo': who.did,
                'collection': collection,
                'rkey': rkey,
              },
            ),
      ),
    );
    if (response.statusCode == 404) return null;
    Map<String, dynamic> body;
    try {
      body = _json(response);
    } on HubException catch (error) {
      // The reference PDS answers a missing record with 400 RecordNotFound.
      if (error.code == 'RecordNotFound') return null;
      rethrow;
    }
    final value = body['value'];
    if (value is! Map<String, dynamic> || body['cid'] is! String) {
      throw const HubException('The PDS returned an unexpected record.');
    }
    return {'cid': body['cid'], 'value': value};
  }

  Future<Map<String, dynamic>> _post(
    HubCredentials who,
    String method,
    Map<String, dynamic> body,
  ) async => _json(
    await _send(
      http.Request('POST', who.pdsUrl.resolve('/xrpc/$method'))
        ..headers.addAll({
          ...who._authHeaders,
          'content-type': 'application/json',
        })
        ..body = jsonEncode(body),
    ),
  );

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
    );
  }

  static Map<String, dynamic> _json(http.Response response) {
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(response.bodyBytes));
    } on FormatException {
      throw HubException(
        'The PDS returned malformed JSON.',
        status: response.statusCode,
      );
    }
    if (response.statusCode == 200) {
      return decoded is Map<String, dynamic> ? decoded : const {};
    }
    final error = decoded is Map ? decoded['error'] : null;
    final code = error is String ? error : null;
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw HubAuthRequired(
        code == null
            ? 'The repository refused this token.'
            : 'The repository refused this token ($code).',
      );
    }
    if (code == 'InvalidSwap' || code == 'RecordAlreadyExists') {
      throw const HubConflict();
    }
    throw HubException(
      'The PDS refused the request (${response.statusCode}${code == null ? '' : ', $code'}).',
      status: response.statusCode,
      code: code,
    );
  }

  static String _link(Map blob) => (blob['ref'] as Map)[r'$link'] as String;
}
