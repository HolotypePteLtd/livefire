import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:livefire_publishing/livefire_publishing.dart';

import 'livefire_hosting.dart';
import 'public_repository.dart';

typedef AssetToken = Future<String> Function(HostEnv, bool);

const assetUploadSchema = '''
CREATE TABLE IF NOT EXISTS asset_uploads (
  token_hash TEXT PRIMARY KEY, owner TEXT NOT NULL, plan TEXT NOT NULL, expires INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS asset_upload_expiry ON asset_uploads(expires);
CREATE INDEX IF NOT EXISTS asset_upload_owner ON asset_uploads(owner);
CREATE TABLE IF NOT EXISTS asset_storage (
  owner TEXT NOT NULL, key TEXT NOT NULL, charge INTEGER NOT NULL CHECK(charge >= 0),
  descriptor TEXT, PRIMARY KEY(owner,key)
);
CREATE TRIGGER IF NOT EXISTS asset_storage_quota BEFORE INSERT ON asset_storage
WHEN NOT EXISTS (SELECT 1 FROM asset_storage WHERE owner=NEW.owner AND key=NEW.key)
BEGIN
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage WHERE owner=NEW.owner)+NEW.charge>268435456
   THEN RAISE(ABORT,'publisher asset quota') END;
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage)+NEW.charge>4294967296
   THEN RAISE(ABORT,'service asset quota') END;
END;
''';

const _anchor = 'dev.livefire.game.assetBlob';
final _bearer = RegExp(r'^Bearer ([0-9a-f]{64})$');

int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;
HostResponse _reply(HostJson data, [int status = 200]) =>
    jsonResponse(data, status, {'cache-control': 'no-store'});
Never _reject(String message, [int status = 400]) =>
    throw PublishingException(message, status: status);

Future<HostJson> _json(
  Stream<List<int>>? stream,
  HostHeaders headers, [
  int limit = maxManifest + 16384,
]) async => hostObject(
  jsonDecode(utf8.decode(await publicBytes(stream, headers, limit))),
)!;

Future<HostJson?> _lookup(
  String pds,
  String did,
  String collection,
  String key, [
  HostTransport? transport,
]) async {
  final target = Uri.parse(pds)
      .resolve('/xrpc/com.atproto.repo.getRecord')
      .replace(
        queryParameters: {'repo': did, 'collection': collection, 'rkey': key},
      );
  final reply = await fetchWithoutRedirects(
    target,
    timeout: const Duration(seconds: 12),
    transport: transport,
  );
  if (reply.status == 404) return null;
  final row = await _json(reply.body, reply.headers);
  if (reply.status == 400 && row['error'] == 'RecordNotFound') return null;
  if (!reply.ok ||
      row['uri'] != 'at://$did/$collection/$key' ||
      !validRecordCid(row['cid']) ||
      hostObject(row['value'])?[r'$type'] != collection) {
    throw StateError('Unexpected record.');
  }
  return row;
}

class AssetUploads {
  AssetUploads(this._env, this._token);
  final HostEnv _env;
  final AssetToken _token;

  String get _did => _env.text('ASSET_DID')!;
  String get _pds => _env.text('ASSET_PDS_ORIGIN') ?? 'https://pds.example.com';
  HostDatabase get _db => _env.database!;

  Future<HostResponse> handle(HostRequest request, List<String> parts) async {
    try {
      if (!validDid(_env.text('ASSET_DID')) ||
          _env.text('ASSET_SIGNING_KEY')?.isNotEmpty != true ||
          _env.database == null) {
        _reject('Livefire asset hosting is unavailable.', 503);
      }
      final secret = _bearer.firstMatch(
        request.headers.get('authorization') ?? '',
      )?[1];
      if (secret == null) _reject('A publisher upload token is required.', 401);
      final hash = hashSecret(secret);
      if (parts.isEmpty && request.method == 'POST') {
        return await _open(request, hash);
      }
      final session = await _db
          .prepare(
            'SELECT owner,plan FROM asset_uploads WHERE token_hash=? AND expires>?',
          )
          .bind([hash, _now])
          .firstRow();
      if (session == null) {
        _reject('Upload expired. Select the folder again to resume.', 401);
      }
      final owner = session['owner'] as String;
      final plan = (jsonDecode(session['plan'] as String) as List).cast<Json>();
      if (parts.length == 1 &&
          parts.first == 'complete' &&
          request.method == 'POST') {
        return await _finish(owner, plan);
      }
      if (parts.length == 1 &&
          validBlobCid(parts.first) &&
          request.method == 'PUT') {
        return await _receive(request, owner, plan, parts.first);
      }
      return _reply({'error': 'Unknown upload operation.'}, 405);
    } on PublishingException catch (error) {
      return _reply({'error': error.message}, error.status ?? 503);
    } catch (_) {
      return _reply({
        'error': 'Livefire could not store the release. Retry the upload.',
      }, 503);
    }
  }

  Future<HostJson> _write(String method, Object data) async {
    for (final retry in [false, true]) {
      final token = await _token(_env, retry);
      final binary = data is Uint8List;
      final reply = await fetchWithoutRedirects(
        Uri.parse(_pds).resolve('/xrpc/com.atproto.repo.$method'),
        method: 'POST',
        timeout: const Duration(seconds: 25),
        headers: {
          'authorization': 'Bearer $token',
          'content-type': binary
              ? 'application/octet-stream'
              : 'application/json',
        },
        bodyBytes: binary ? data : null,
        bodyText: binary ? null : jsonEncode(data),
        transport: _env.transport,
      );
      if (reply.ok) return _json(reply.body, reply.headers);
      await reply.drain();
      if (reply.status != 401 || retry) break;
    }
    throw StateError('Asset repository refused the write.');
  }

  Future<HostJson> _createOnce(
    String collection,
    String key,
    HostJson value,
    bool Function(HostJson) check,
  ) async {
    Future<HostJson?> read() =>
        _lookup(_pds, _did, collection, key, _env.transport);
    var stored = await read();
    if (stored == null) {
      try {
        final result = await _write('createRecord', {
          'repo': _did,
          'collection': collection,
          'rkey': key,
          'record': value,
        });
        final uri = 'at://$_did/$collection/$key';
        if (result['uri'] != uri || !validRecordCid(result['cid'])) {
          throw StateError('Unexpected write result.');
        }
        return {'uri': uri, 'cid': result['cid'], 'value': value};
      } catch (_) {
        stored = await read();
        if (stored == null) rethrow;
      }
    }
    if (!check(hostObject(stored['value'])!)) {
      throw StateError('Conflicting asset record.');
    }
    return stored;
  }

  Future<Map<String, HostJson>> _ready(String owner, List<Json> files) async {
    final rows = await _db
        .prepare(
          'SELECT key,descriptor FROM asset_storage WHERE owner=? AND descriptor IS NOT NULL '
          'AND key IN (SELECT value FROM json_each(?))',
        )
        .bind([owner, jsonEncode(files.map((file) => file['cid']).toList())])
        .rows();
    final known = {
      for (final row in rows)
        row['key'] as String: hostObject(
          jsonDecode(row['descriptor'] as String),
        )!,
    };
    for (final file in files) {
      final descriptor = known[file['cid']];
      if (descriptor != null && descriptor['size'] != file['size']) {
        _reject('File size differs from the stored blob.');
      }
    }
    return known;
  }

  Future<void> _reserve(String owner, String key, int size) async {
    try {
      await _db
          .prepare(
            'INSERT OR IGNORE INTO asset_storage(owner,key,charge) VALUES(?,?,?)',
          )
          .bind([owner, key, max(16384, size)])
          .execute();
    } catch (error) {
      if (error.toString().contains('asset quota')) {
        _reject('Livefire asset storage quota reached.', 413);
      }
      rethrow;
    }
  }

  Future<HostResponse> _open(HostRequest request, String hash) async {
    final HostJson data;
    try {
      data = await _json(request.body, request.headers);
    } catch (_) {
      _reject('Invalid upload plan.');
    }
    final did = data['did'], key = data['rkey'];
    if (did is! String || !validDid(did) || key is! String || !isTid(key)) {
      _reject('Invalid publisher grant.');
    }
    final List<Json> plan;
    try {
      plan = assetPlan(data['files']);
    } catch (_) {
      _reject('Invalid asset files.');
    }
    final planKey = assetPlanKey(did, plan), planJson = jsonEncode(plan);
    final now = _now;
    final existing = await _db
        .prepare(
          'SELECT owner,plan FROM asset_uploads WHERE token_hash=? AND expires>?',
        )
        .bind([hash, now])
        .firstRow();
    if (existing != null) {
      if (existing['owner'] != did || existing['plan'] != planJson) {
        _reject('This upload belongs to another release.', 403);
      }
    } else {
      final pds = await publisherPds(did, _env.publicTransport);
      final grant = hostObject(
        (await _lookup(
          pds,
          did,
          grantCollection,
          key,
          _env.publicTransport,
        ))?['value'],
      );
      final rawExpiry = grant?['expiresAt'];
      final expiry = rawExpiry is String
          ? DateTime.tryParse(rawExpiry)?.millisecondsSinceEpoch
          : null;
      final expires = expiry == null ? null : expiry ~/ 1000;
      if (grant?['tokenHash'] != hash ||
          grant?['planKey'] != planKey ||
          expires == null ||
          expires <= now ||
          expires > now + 3900) {
        _reject('Publishing account did not authorize this upload.', 403);
      }
      await _db.prepare('DELETE FROM asset_uploads WHERE expires<=?').bind([
        now,
      ]).execute();
      final result = await _db
          .prepare(
            'INSERT OR IGNORE INTO asset_uploads(token_hash,owner,plan,expires) SELECT ?,?,?,? '
            'WHERE (SELECT count(*) FROM asset_uploads WHERE owner=?)<16 AND (SELECT count(*) FROM asset_uploads)<4096',
          )
          .bind([hash, did, planJson, expires, did])
          .execute();
      if (result.changes == 0 &&
          await _db
                  .prepare(
                    'SELECT 1 AS ok FROM asset_uploads WHERE token_hash=? AND owner=? AND plan=? AND expires>?',
                  )
                  .bind([hash, did, planJson, now])
                  .firstRow() ==
              null) {
        _reject('Too many active uploads. Retry later.', 429);
      }
    }
    final known = await _ready(did, plan);
    return _reply({
      'missing': {
        for (final file in plan)
          if (!known.containsKey(file['cid'])) file['cid'],
      }.toList(),
    });
  }

  Future<HostResponse> _receive(
    HostRequest request,
    String owner,
    List<Json> plan,
    String cid,
  ) async {
    final file = plan.where((file) => file['cid'] == cid).firstOrNull;
    if (file == null) _reject('File is outside the approved release.', 403);
    if ((await _ready(owner, [file])).containsKey(cid)) {
      return _reply({'ok': true});
    }
    final size = file['size'] as int;
    final Uint8List bytes;
    try {
      bytes = await publicBytes(request.body, request.headers, size);
    } catch (_) {
      _reject('File exceeds its declared size.', 413);
    }
    if (bytes.length != size || fileCid(bytes) != cid) {
      _reject('File differs from the approved release.');
    }
    await _reserve(owner, cid, size);
    bool matches(Object? raw) {
      final blob = hostObject(raw);
      return blob?[r'$type'] == 'blob' &&
          hostObject(blob?['ref'])?[r'$link'] == cid &&
          blob?['size'] == size &&
          blob?['mimeType'] is String;
    }

    // An immutable anchor preserves the uploaded blob if finalization stops.
    var stored = await _lookup(_pds, _did, _anchor, cid, _env.transport);
    if (stored == null) {
      final blob = (await _write('uploadBlob', bytes))['blob'];
      if (!matches(blob)) {
        throw StateError('PDS returned different asset bytes.');
      }
      stored = await _createOnce(_anchor, cid, {
        r'$type': _anchor,
        'blob': blob,
      }, (value) => matches(value['blob']));
    }
    final blob = hostObject(stored['value'])?['blob'];
    if (!matches(blob)) throw StateError('Invalid stored asset.');
    await _db
        .prepare(
          'UPDATE asset_storage SET descriptor=? WHERE owner=? AND key=?',
        )
        .bind([jsonEncode(blob), owner, cid])
        .execute();
    return _reply({'ok': true});
  }

  Future<HostResponse> _finish(String owner, List<Json> plan) async {
    final known = await _ready(owner, plan);
    if (plan.any((file) => !known.containsKey(file['cid']))) {
      _reject('Upload the missing files before completing this release.', 409);
    }
    final key = assetPlanKey(owner, plan);
    final value = {
      r'$type': assetCollection,
      'publisher': owner,
      'files': [
        for (final file in plan)
          {'path': file['path'], 'blob': known[file['cid']]},
      ],
    };
    final size = utf8.encode(jsonEncode(value)).length;
    if (size > maxManifest) {
      _reject('The asset record exceeds the release metadata limit.', 413);
    }
    await _reserve(owner, key, size);
    final stored = await _createOnce(
      assetCollection,
      key,
      value,
      (record) =>
          record['publisher'] == owner &&
          record['files'] is List &&
          assetPlanKey(owner, [
                for (final file in (record['files'] as List).cast<Json>())
                  {
                    'path': file['path'],
                    'cid': file['blob']['ref'][r'$link'],
                    'size': file['blob']['size'],
                  },
              ]) ==
              key,
    );
    return _reply({'uri': stored['uri'], 'cid': stored['cid']});
  }
}
