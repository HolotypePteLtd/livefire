import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:multiformats/multiformats.dart';
import 'package:path/path.dart' as path;

const _mib = 1024 * 1024;
final _mime = RegExp(r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$');

class _Attachment {
  _Attachment(this.name, this.mime, this.bytes) : cid = fileCid(bytes);

  final String name, mime, cid;
  final Uint8List bytes;

  Json get blob => {
    r'$type': 'blob',
    'ref': {r'$link': cid},
    'mimeType': mime,
    'size': bytes.length,
  };
}

/// A game-defined record with its local files resolved into pinned AT blobs.
class AgentRecord {
  AgentRecord._(this.folder);

  final String folder;
  final _files = <_Attachment>[];
  var _bytes = 0;
  late final Json _value;
  late final String _cid;

  String get collection => _value[r'$type'] as String;

  List<String> get scopes {
    final types = _files.map((file) => file.mime).toSet().toList()..sort();
    return [
      'atproto',
      'repo:$collection?action=create',
      for (final mime in types) 'blob:$mime',
    ];
  }

  static Future<AgentRecord> read(String source) async {
    final root = await Directory(path.dirname(source)).resolveSymbolicLinks();
    final plan = AgentRecord._(root);
    final raw = await plan._readFile(path.basename(source), _mib);
    plan._value = object(await plan._resolve(jsonDecode(utf8.decode(raw)), 0));
    if (!validNsid(plan._value[r'$type'])) {
      throw const PublishingException(
        'Supply the game collection as the record type.',
      );
    }
    plan._cid = CID
        .createFromBytes(dagCborEncode(plan._value), Multicodec.dagCbor)
        .toString();
    return plan;
  }

  Future<Uint8List> _readFile(String name, int limit) async {
    final parts = name.split(RegExp(r'[/\\]'));
    if (parts.any(
      (part) =>
          part.isEmpty || part == '.' || part == '..' || part.contains(':'),
    )) {
      throw const PublishingException('File must be inside the record folder.');
    }
    final resolved = await File(
      path.joinAll([folder, ...parts]),
    ).resolveSymbolicLinks();
    if (!path.isWithin(folder, resolved)) {
      throw const PublishingException('File must be inside the record folder.');
    }
    final file = File(resolved);
    final info = await file.stat();
    if (info.type != FileSystemEntityType.file || info.size > limit) {
      throw const PublishingException('Invalid file or file size.');
    }
    final output = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, limit + 1)) {
      if (output.length + chunk.length > limit) {
        throw const PublishingException('File exceeds its size limit.');
      }
      output.add(chunk);
    }
    return output.takeBytes();
  }

  Future<Object?> _resolve(Object? value, int depth) async {
    if (depth > 32) {
      throw const PublishingException('Record nesting exceeds the limit.');
    }
    if (value is List) {
      return [for (final item in value) await _resolve(item, depth + 1)];
    }
    if (value is! Json) return value;
    if (!value.containsKey(r'$file')) {
      return {
        for (final entry in value.entries)
          entry.key: await _resolve(entry.value, depth + 1),
      };
    }
    final name = value[r'$file'], mime = value['mimeType'];
    if (name is! String ||
        mime is! String ||
        mime.length > 80 ||
        !_mime.hasMatch(mime) ||
        value.length != 2 ||
        _files.length >= 256) {
      throw const PublishingException('Invalid local blob reference.');
    }
    final remaining = 64 * _mib - _bytes;
    final bytes = await _readFile(name, remaining.clamp(0, 16 * _mib));
    _bytes += bytes.length;
    final asset = _Attachment(name, mime, bytes);
    _files.add(asset);
    return asset.blob;
  }

  Future<String> _recordKey(String owner) async {
    final edition = File(
      path.join(folder, '.livefire-${owner.replaceAll(':', '_')}-$_cid.json'),
    );
    // A separate lock lets this replace the intent atomically without
    // changing which file concurrent commands lock.
    final lock = File('${edition.path}.lock');
    if (await FileSystemEntity.type(lock.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const PublishingException('Invalid edition lock.');
    }
    final handle = await lock.open(mode: FileMode.append);
    try {
      await handle.lock(FileLock.blockingExclusive);
      final type = await FileSystemEntity.type(
        edition.path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.file) {
        final saved = object(
          jsonDecode(
            utf8.decode(await _readFile(path.basename(edition.path), 4096)),
          ),
        );
        final key = saved['Key'];
        if (key is String && isTid(key)) return key;
        throw const PublishingException('Invalid edition intent.');
      }
      if (type != FileSystemEntityType.notFound) {
        throw const PublishingException('Invalid edition intent.');
      }
      final key = tid();
      final staging = await Directory(folder).createTemp('.livefire-edition-');
      try {
        final file = File(path.join(staging.path, 'intent.json'));
        await file.writeAsString(
          jsonEncode({
            'Key': key,
            'Created': DateTime.now().toUtc().toIso8601String(),
          }),
          flush: true,
        );
        await file.rename(edition.path);
      } finally {
        await staging.delete(recursive: true);
      }
      return key;
    } finally {
      await handle.close();
    }
  }

  Future<Json> publish(http.Client client, Uri pds, String owner) async {
    if (!validDid(owner))
      throw const PublishingException('Unsupported repository DID.');
    final key = await _recordKey(owner);
    final uri = 'at://$owner/$collection/$key';
    final expected = {'uri': uri, 'cid': _cid};
    final params = {'repo': owner, 'collection': collection, 'rkey': key};
    Uri endpoint(String method) =>
        pds.resolve('/xrpc/com.atproto.repo.$method');
    Future<Json?> read() => readJson(
      client,
      endpoint('getRecord').replace(queryParameters: params),
      missing: true,
    );
    bool matches(Json? result) =>
        result?['uri'] == uri && result?['cid'] == _cid;

    final existing = await read();
    if (existing != null) {
      if (matches(existing)) return expected;
      throw const PublishingException(
        'The record key already belongs to another edition.',
      );
    }

    for (final file in _files) {
      final reply = await readJson(
        client,
        endpoint('uploadBlob'),
        method: 'POST',
        headers: {'content-type': file.mime},
        body: file.bytes,
        timeout: const Duration(seconds: 60),
      );
      final blob = object(reply?['blob']);
      if (blob[r'$type'] != 'blob' ||
          blob['size'] != file.bytes.length ||
          blob['mimeType'] != file.mime ||
          object(blob['ref'])[r'$link'] != file.cid) {
        throw PublishingException(
          'The PDS returned unexpected blob metadata for ${file.name}.',
        );
      }
    }
    final Json? result;
    try {
      result = await readJson(
        client,
        endpoint('createRecord'),
        method: 'POST',
        body: {...params, 'record': _value},
      );
    } catch (_) {
      if (matches(await read())) return expected;
      rethrow;
    }
    if (!matches(result))
      throw const PublishingException(
        'The PDS returned an unexpected record URI or CID.',
      );
    return expected;
  }
}
