import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'release_http.dart';
import 'release_manifest.dart';

/// Read, verify and reconstruct the uploadable folder for a pinned build.
Future<Map<String, Uint8List>> downloadBuild(
  http.Client client,
  Uri gateway,
  Json ref,
  void Function(String) note,
) async {
  final uri = ref['uri'];
  final address = uri is String ? uri.split('/') : const <String>[];
  if (address.length != 5 ||
      address[0] != 'at:' ||
      address[1].isNotEmpty ||
      address[3] != buildCollection ||
      !validRecordCid(ref['cid'])) {
    throw const PublishingException('Invalid release address.');
  }
  final base = gameUrl(gateway, 'b', address[2], address[4]);
  final inventory = (await readJson(client, base.resolve('release.json')))!;
  final list = inventory['files'];
  if (inventory['cid'] != ref['cid'] ||
      list is! List ||
      list.isEmpty ||
      list.length > maxFiles) {
    throw const PublishingException('Could not verify this release.');
  }
  final files = <String, Uint8List>{};
  var total = 0;
  for (final item in list) {
    final row = object(item);
    final path = row['path'], blob = object(row['blob']);
    if (path is! String ||
        !pathOK(path) ||
        path == 'livefire.json' ||
        files.containsKey(path) ||
        !validBlob(blob)) {
      throw const PublishingException('Invalid release file.');
    }
    final size = blob['size'] as int;
    total += size;
    if (total > maxBuild) {
      throw const PublishingException(
        'Release exceeds the total file size limit.',
      );
    }
    note(path);
    final uri = base.replace(
      pathSegments: [
        ...base.pathSegments.where((part) => part.isNotEmpty),
        'files',
        ...path.split('/'),
      ],
    );
    final reply = await response(
      client,
      request('GET', uri),
      max: size,
      timeout: const Duration(seconds: 60),
    );
    if (reply.statusCode != 200 ||
        reply.bodyBytes.length != size ||
        fileCid(reply.bodyBytes) != object(blob['ref'])[r'$link']) {
      throw PublishingException('Could not verify $path.');
    }
    files[path] = reply.bodyBytes;
  }
  const encoder = JsonEncoder.withIndent('  ');
  files['livefire.json'] = Uint8List.fromList(
    utf8.encode(
      encoder.convert({
        'format': 1,
        'entry': inventory['entry'],
        'services': inventory['services'],
        if (inventory.containsKey('agent')) 'agent': inventory['agent'],
        if (inventory.containsKey('worker')) 'worker': inventory['worker'],
      }),
    ),
  );
  return files;
}
