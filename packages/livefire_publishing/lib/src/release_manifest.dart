import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:multiformats/multiformats.dart';

import 'catalog.dart' show isTid;
import 'release_wasm.dart';

typedef Json = Map<String, dynamic>;

const buildCollection = 'sg.com.holotype.game.build';
const assetCollection = 'sg.com.holotype.game.assetSet';
const grantCollection = 'sg.com.holotype.game.assetGrant';
const publisherOAuthScope =
    'atproto repo:sg.com.holotype.game.catalog '
    'repo:sg.com.holotype.game.build?action=create blob:*/* '
    'repo:sg.com.holotype.game.assetGrant?action=create&action=delete';
const defaultAssetDid = 'did:plc:aaaaaaaaaaaaaaaaaaaaaaaa';
const defaultGateway = 'https://games.example.com';
const maxFile = 16 * 1024 * 1024;
const maxBuild = 64 * 1024 * 1024;
const maxWorker = 512 * 1024;
const maxFiles = 256;
const maxManifest = 80 * 1024;

final buildKey = RegExp(r'^[0-9a-f]{32}$');
final _assetKey = RegExp(r'^[0-9a-f]{64}$');
final _recordCid = RegExp(r'^bafyre[i][a-z2-7]{52}$');
final _blobCid = RegExp(r'^bafkrei[a-z2-7]{52}$');
final _plc = RegExp(r'^did:plc:[a-z2-7]{24}$');
final _web = RegExp(
  r'^did:web:(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _internal = RegExp(
  r'\.(local|localhost|internal|arpa|onion|test|invalid)$',
);
final _pathSegment = RegExp(r'^[a-zA-Z0-9_~-][a-zA-Z0-9_~. -]*$');
final _html = RegExp(r'\.html?$', caseSensitive: false);
final _code = RegExp(r'\.(?:html?|[cm]?js|css|wasm)$', caseSensitive: false);
final _ignored = RegExp(r'\.(map|deps)$', caseSensitive: false);
final _private = RegExp(
  r'(^|/)(node_modules|pubspec\.yaml|package\.json|Dockerfile|server\.dart|credentials\.json)(/|$)|(?:jwk[s]?\.json|\.(?:pem|key|p12|db|sqlite|sqlite3|env|dart))$',
  caseSensitive: false,
);
final _nsid = RegExp(
  r'^(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}$',
);
final _restricted = RegExp(
  r'^(com\.atproto|app\.bsky|sg\.com\.holotype\.game)\.',
);
final _method = RegExp(r'^[a-z][a-zA-Z0-9_]{0,47}$');
bool _reservedOperation(String name) => switch (name) {
  'constructor' ||
  'hasOwnProperty' ||
  'isPrototypeOf' ||
  'propertyIsEnumerable' ||
  'toLocaleString' ||
  'toString' ||
  'valueOf' => true,
  _ => false,
};

bool validDid(Object? did) =>
    did is String &&
    (_plc.hasMatch(did) ||
        (_web.hasMatch(did) && did.length <= 261 && !_internal.hasMatch(did)));
bool validNsid(Object? value) =>
    value is String && value.length <= 317 && _nsid.hasMatch(value);

bool validRecordCid(Object? cid) => cid is String && _recordCid.hasMatch(cid);
bool validBlobCid(Object? cid) => cid is String && _blobCid.hasMatch(cid);
bool validOperationName(String name) =>
    _method.hasMatch(name) && !_reservedOperation(name);
bool pathOK(Object? name) =>
    name is String &&
    name.length <= 220 &&
    name
        .split('/')
        .every(
          (part) =>
              _pathSegment.hasMatch(part) &&
              !part.endsWith('.') &&
              !part.endsWith(' '),
        );
bool codeFile(String path, Json? agent) =>
    path == agent?['instructions'] || _code.hasMatch(path);
String hashSecret(String value) =>
    sha256.convert(utf8.encode(value)).toString();
String hashJson(Object? value) => hashSecret(jsonEncode(value));
String fileCid(List<int> bytes) =>
    fileCidFromDigest(sha256.convert(bytes).bytes);

/// Encodes a SHA-256 digest as a CIDv1 for raw blob bytes.
String fileCidFromDigest(List<int> digest) {
  if (digest.length != 32) {
    throw const FormatException('Invalid SHA-256 digest.');
  }
  return CID.fromList([1, 0x55, 0x12, 0x20, ...digest]).toString();
}

Json object(Object? value) {
  if (value is! Json) throw const FormatException('Expected a JSON object.');
  return value;
}

List<String> stringList(Object? raw, int count) {
  if (raw is! List ||
      raw.length > count ||
      raw.any((value) => value is! String) ||
      raw.toSet().length != raw.length) {
    throw const FormatException('Expected a list of distinct strings.');
  }
  return raw.cast<String>().toList()..sort();
}

List<String> services(Object? value) {
  final list = stringList(value, 3);
  if (list.any(
    (value) => !{'room-state', 'worker', 'room-worker'}.contains(value),
  )) {
    throw const FormatException('Unsupported game services.');
  }
  return list;
}

bool _collection(Object? value, int limit) =>
    value is String &&
    value.length <= limit &&
    _nsid.hasMatch(value) &&
    !_restricted.hasMatch(value);

Json agentDescriptor(Object? raw) {
  final value = object(raw);
  final label = value['label'],
      instructions = value['instructions'],
      collection = value['collection'];
  final types = stringList(value['blobTypes'], 12);
  final mime = RegExp(r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$');
  if (value.keys.any(
        (key) =>
            !{'label', 'instructions', 'collection', 'blobTypes'}.contains(key),
      ) ||
      label is! String ||
      label.trim().isEmpty ||
      label.length > 64 ||
      !pathOK(instructions) ||
      !RegExp(
        r'\.(md|txt)$',
        caseSensitive: false,
      ).hasMatch(instructions as String) ||
      !_collection(collection, 317) ||
      types.any((type) => type.length > 80 || !mime.hasMatch(type))) {
    throw const FormatException('Invalid agent action in livefire.json.');
  }
  return {
    'label': label.trim(),
    'instructions': instructions,
    'collection': collection,
    'blobTypes': types,
  };
}

const _createRecordPrefix = 'repo.create:';

String? _writeCollection(String capability) {
  if (!capability.startsWith(_createRecordPrefix)) return null;
  final collection = capability.substring(_createRecordPrefix.length);
  return _collection(collection, 240) ? collection : null;
}

List<String> releaseCollections(Json? worker) {
  if (worker == null) return [];
  final operations = object(worker['operations']);
  return {
    for (final policy in operations.values)
      for (final capability in object(policy)['capabilities'] as List)
        ?_writeCollection(capability as String),
  }.toList()..sort();
}

bool _capability(String value) =>
    {
      'state.read',
      'state.write',
      'match.create',
      'match.transition',
    }.contains(value) ||
    RegExp(r'^provider:[a-z][a-z0-9_]{0,39}$').hasMatch(value) ||
    _writeCollection(value) != null;

bool hasRules(Json worker) => object(worker['operations']).values.any(
  (operation) => (object(operation)['capabilities'] as List).any(
    (capability) => (capability as String).startsWith('match.'),
  ),
);

Json workerDescriptor(Object? raw) {
  final value = object(raw), operations = object(object(raw)['operations']);
  Never fail() => throw const FormatException(
    'Invalid worker descriptor or operation policy.',
  );
  bool module(Object? path) =>
      pathOK(path) && (path as String).endsWith('.wasm');
  if (value['abi'] != 1 ||
      !module(value['module']) ||
      (value.containsKey('rules') && !module(value['rules'])) ||
      value.keys.any(
        (key) =>
            !{'abi', 'module', 'rules', 'operations', 'room'}.contains(key),
      ) ||
      (operations.isEmpty && !value.containsKey('room')) ||
      operations.length > 32) {
    fail();
  }
  final ordered = <String, dynamic>{};
  for (final name in operations.keys.toList()..sort()) {
    final policy = object(operations[name]);
    final callers = stringList(policy['callers'], 32),
        caps = stringList(policy['capabilities'], 8);
    if (!validOperationName(name) ||
        policy.keys.any((key) => !{'callers', 'capabilities'}.contains(key)) ||
        callers.isEmpty ||
        callers.any(
          (caller) =>
              !{
                'public',
                'player',
                'publisher',
                'participant',
                'guest',
              }.contains(caller) &&
              !validDid(caller),
        ) ||
        caps.any((cap) => !_capability(cap)) ||
        (caps.any((cap) => cap.startsWith('match.')) &&
            (caps.length != 1 || callers.contains('public')))) {
      fail();
    }
    ordered[name] = {'callers': callers, 'capabilities': caps};
  }
  Json? room;
  if (value.containsKey('room')) {
    final policy = object(value['room']);
    final callers = stringList(policy['callers'], 32);
    final tickHz = policy['tickHz'], capacity = policy['capacity'];
    if (policy.length != 3 ||
        callers.isEmpty ||
        callers.any(
          (caller) =>
              !{'player', 'publisher', 'guest'}.contains(caller) &&
              !validDid(caller),
        ) ||
        tickHz is! int ||
        tickHz < 1 ||
        tickHz > 30 ||
        capacity is! int ||
        capacity < 1 ||
        capacity > 8) {
      fail();
    }
    room = {'callers': callers, 'tickHz': tickHz, 'capacity': capacity};
  }
  final normalized = <String, dynamic>{
    'module': value['module'],
    if (value.containsKey('rules')) 'rules': value['rules'],
    'abi': 1,
    'operations': ordered,
    'room': ?room,
  };
  if (value.containsKey('rules') && !hasRules(normalized)) fail();
  return normalized;
}

bool assetReference(Json ref, String did) {
  final prefix = 'at://$did/$assetCollection/';
  final uri = ref['uri'];
  return uri is String &&
      uri.startsWith(prefix) &&
      _assetKey.hasMatch(uri.substring(prefix.length)) &&
      validRecordCid(ref['cid']);
}

bool validBlob(Json blob, {String? cid, int? size}) {
  final ref = blob['ref'];
  final link = ref is Json ? ref[r'$link'] : null;
  final length = blob['size'], mime = blob['mimeType'];
  return blob[r'$type'] == 'blob' &&
      validBlobCid(link) &&
      (cid == null || cid == link) &&
      length is int &&
      length >= 0 &&
      length <= maxFile &&
      (size == null || length == size) &&
      mime is String &&
      mime.length <= 128;
}

List<Json> _releaseFiles(Object? raw) {
  if (raw is! List || raw.isEmpty || raw.length > maxFiles) {
    throw const FormatException('Invalid build file list.');
  }
  final files = <Json>[];
  final paths = <String>{};
  var total = 0;
  for (final item in raw) {
    final file = object(item);
    final path = file['path'], blob = object(file['blob']);
    if (path is! String ||
        !pathOK(path) ||
        !paths.add(path) ||
        !validBlob(blob)) {
      throw const FormatException('Invalid release file.');
    }
    total += blob['size'] as int;
    files.add(file);
  }
  if (total > maxBuild) {
    throw const FormatException('Build exceeds the release size limit.');
  }
  return files;
}

List<Json> checkSplitFiles(Json manifest, Json set, String owner) {
  final assets = set['files'];
  if (set[r'$type'] != assetCollection ||
      set['publisher'] != owner ||
      assets is! List ||
      assets.isEmpty ||
      assets.length > maxFiles) {
    throw const FormatException('Invalid asset set for this publisher.');
  }
  final agent = manifest['agent'] as Json?;
  final files = _releaseFiles([...(manifest['files'] as List), ...assets]);
  if (assets.any((asset) => codeFile(object(asset)['path'] as String, agent))) {
    throw const FormatException('Invalid asset set for this publisher.');
  }
  return files;
}

List<Json> assetPlan(Object? raw) {
  if (raw is! List || raw.isEmpty || raw.length > maxFiles) {
    throw const FormatException('Invalid asset count.');
  }
  final plan = <Json>[];
  final paths = <String>{};
  final sizes = <String, int>{};
  var total = 0;
  for (final item in raw) {
    final file = object(item);
    final path = file['path'], cid = file['cid'], size = file['size'];
    if (path is! String ||
        !pathOK(path) ||
        codeFile(path, null) ||
        !paths.add(path) ||
        cid is! String ||
        !validBlobCid(cid) ||
        size is! int ||
        size < 0 ||
        size > maxFile ||
        (sizes.containsKey(cid) && sizes[cid] != size)) {
      throw const FormatException('Invalid asset path, size or CID.');
    }
    sizes[cid] = size;
    total += size;
    plan.add({'path': path, 'cid': cid, 'size': size});
  }
  if (total > maxBuild) {
    throw const FormatException('Assets exceed the release size limit.');
  }
  return plan
    ..sort((a, b) => (a['path'] as String).compareTo(b['path'] as String));
}

String assetPlanKey(String owner, Object? plan) =>
    hashJson([owner, assetPlan(plan)]);

// JSON ordering is part of the platform's release-address contract.
String manifestKey(Json record, String assetDid) {
  if (record[r'$type'] != buildCollection ||
      !pathOK(record['entry']) ||
      !_html.hasMatch(record['entry'] as String) ||
      utf8.encode(jsonEncode(record)).length > maxManifest) {
    throw const FormatException('Invalid build manifest.');
  }
  final files = _releaseFiles(record['files']);
  final serviceList = services(
    record.containsKey('services') ? record['services'] : const [],
  );
  final agent = record.containsKey('agent')
      ? agentDescriptor(record['agent'])
      : null;
  final worker = record.containsKey('worker')
      ? workerDescriptor(record['worker'])
      : null;
  final assets = record.containsKey('assets') ? object(record['assets']) : null;
  if (serviceList.contains('worker') != (worker != null) ||
      serviceList.contains('room-worker') != (worker?['room'] != null) ||
      (assets != null && !assetReference(assets, assetDid))) {
    throw const FormatException('Invalid build services or asset reference.');
  }
  final sizes = <String, int>{};
  final sorted = <List<dynamic>>[];
  for (final file in files) {
    final blob = object(file['blob']), path = file['path'] as String;
    if (assets != null && !codeFile(path, agent)) {
      throw const FormatException('Invalid split game build.');
    }
    final length = blob['size'] as int;
    sizes[path] = length;
    sorted.add([path, blob['ref'][r'$link'], length, blob['mimeType']]);
  }
  if (!sizes.containsKey(record['entry'])) {
    throw const FormatException('Missing game entry.');
  }
  if (agent != null &&
      ((sizes[agent['instructions']] ?? 0) < 1 ||
          sizes[agent['instructions']]! > 65536)) {
    throw const FormatException('Missing or invalid agent guide.');
  }
  if (worker != null) {
    for (final path in [worker['module'], worker['rules']].nonNulls) {
      final size = sizes[path] ?? 0;
      if (size < 8 || size > maxWorker) {
        throw const FormatException('Missing or invalid Wasm worker.');
      }
    }
  }
  sorted.sort(
    (left, right) => (left.first as String).compareTo(right.first as String),
  );
  return hashJson([
    record['entry'],
    sorted,
    if (serviceList.isNotEmpty) serviceList,
    if (assets != null) [assets['uri'], assets['cid']],
    if (agent != null) {'agent': agent},
    if (worker != null) {'worker': worker},
  ]).substring(0, 32);
}

Uri gameUrl(Uri gateway, String kind, String did, String key) {
  if (!validDid(did) ||
      !(kind == 'g' && isTid(key) || kind == 'b' && buildKey.hasMatch(key))) {
    throw const FormatException('Unsupported game address.');
  }
  return gateway.resolve(
    '/$kind/${_plc.hasMatch(did) ? did.substring(8) : did}/$key/',
  );
}

class ReleaseFile {
  const ReleaseFile(this.path, this.size, this.read);
  final String path;
  final int size;
  final Future<Uint8List> Function() read;
}

bool skipReleasePath(String path) =>
    path.split('/').any((part) => part.startsWith('.')) ||
    _ignored.hasMatch(path) ||
    {'_headers', '_redirects'}.contains(path);

void validateReleasePath(String path) {
  if (_private.hasMatch(path)) {
    throw FormatException(
      'Choose the built browser game folder. Unsupported project or private file $path.',
    );
  }
  if (!pathOK(path)) throw FormatException('Invalid release path $path.');
}

class ReleaseBuild {
  ReleaseBuild._(
    this.files,
    this.entry,
    this.services,
    this.agent,
    this.worker,
  );
  final Map<String, Uint8List> files;
  final String entry;
  final List<String> services;
  final Json? agent, worker;
  Iterable<String> get code =>
      files.keys.where((name) => codeFile(name, agent));
  Iterable<String> get assets =>
      files.keys.where((name) => !codeFile(name, agent));
  List<String> get pages => files.keys.where(_html.hasMatch).toList();
  ReleaseBuild withEntry(String path) {
    if (!pages.contains(path)) {
      throw const FormatException('Choose an HTML entry page from this build.');
    }
    return ReleaseBuild._(files, path, services, agent, worker);
  }

  Json report() => {
    'ok': true,
    'entry': entry,
    'files': files.length,
    'bytes': files.values.fold<int>(0, (n, bytes) => n + bytes.length),
    'publisherFiles': code.length,
    'hostedAssets': assets.length,
    'services': services,
    if (worker != null) 'worker': worker,
  };
}

Future<ReleaseBuild> inspectRelease(
  Iterable<ReleaseFile> input, {
  void Function(Uint8List)? validateModule,
}) async {
  final entries = <String, ReleaseFile>{};
  var count = 0, total = 0;
  for (final file in input) {
    final path = file.path;
    if (skipReleasePath(path)) continue;
    validateReleasePath(path);
    if (entries.containsKey(path)) {
      throw FormatException('Duplicate release path $path.');
    }
    final config = path == 'livefire.json';
    if (!config) {
      count++;
      total += file.size;
    }
    if (file.size < 0 ||
        file.size > (config ? 4096 : maxFile) ||
        count > maxFiles ||
        total > maxBuild) {
      throw FormatException('Build exceeds the upload limits at $path.');
    }
    entries[path] = file;
  }
  Future<Uint8List> read(ReleaseFile input) async {
    final bytes = await input.read();
    if (bytes.length != input.size) {
      throw FormatException('Build file changed while reading ${input.path}.');
    }
    return bytes;
  }

  final configFile = entries.remove('livefire.json');
  final metadata = configFile == null
      ? null
      : object(jsonDecode(utf8.decode(await read(configFile))));
  if (metadata != null && metadata['format'] != 1) {
    throw const FormatException('Use format 1 in livefire.json.');
  }
  final serviceList = metadata == null
      ? <String>[]
      : services(metadata['services']);
  final agent = metadata?.containsKey('agent') == true
      ? agentDescriptor(metadata!['agent'])
      : null;
  final worker = metadata?.containsKey('worker') == true
      ? workerDescriptor(metadata!['worker'])
      : null;
  if (serviceList.contains('worker') != (worker != null) ||
      serviceList.contains('room-worker') != (worker?['room'] != null)) {
    throw const FormatException(
      'Declare the worker and room-worker services that match the descriptor.',
    );
  }
  final names = entries.keys.toList()..sort();
  final pages = names.where(_html.hasMatch).toList();
  final entry = metadata?.containsKey('entry') == true
      ? metadata!['entry']
      : pages.contains('index.html')
      ? 'index.html'
      : pages.firstOrNull;
  if (entry is! String || !pages.contains(entry)) {
    throw const FormatException('The build needs a valid HTML entry page.');
  }
  if (agent != null) {
    final size = entries[agent['instructions']]?.size ?? 0;
    if (size < 1 || size > 65536) {
      throw const FormatException(
        'Include the declared agent guide (1–65536 bytes).',
      );
    }
  }
  final validatedModules = <String, Uint8List>{};
  if (worker != null) {
    for (final path in {worker['module'], worker['rules']}.nonNulls) {
      final module = entries[path];
      if (module == null || module.size > maxWorker) {
        throw FormatException(
          'Include a Wasm worker of up to 512 KiB at $path.',
        );
      }
      final bytes = await read(module);
      validateWorker(
        bytes,
        allowHostCalls: worker['room'] == null || path != worker['module'],
      );
      validateModule?.call(bytes);
      validatedModules[path as String] = bytes;
    }
  }
  return ReleaseBuild._(
    {
      for (final name in names)
        name: validatedModules[name] ?? await read(entries[name]!),
    },
    entry,
    serviceList,
    agent,
    worker,
  );
}
