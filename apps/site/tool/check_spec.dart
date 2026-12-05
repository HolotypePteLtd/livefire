import 'dart:convert';
import 'dart:io';

/// Verify the documented protocol against the frame literals in the hub,
/// snapshot encoder and authority implementations.
bool checkSpec(Directory site) {
  final repo = site.parent.parent;
  String read(String path) => File('${repo.path}/$path').readAsStringSync();
  final spec =
      jsonDecode(read('apps/site/public/spec/rooms-protocol.json'))
          as Map<String, Object?>;
  final problems = <String>[];
  final frames = (spec['frames'] as List? ?? []).cast<Map<String, Object?>>();
  if (frames.isEmpty) problems.add('spec.frames is missing or empty');
  const fields = ['name', 'direction', 'handledBy', 'lane', 'when', 'fields'];
  for (final frame in frames) {
    for (final field in fields) {
      if (!frame.containsKey(field)) {
        problems.add("frame ${frame['name'] ?? '?'} lacks '$field'");
      }
    }
  }

  const hubSources = [
    'packages/livefire/lib/src/room_hub.dart',
    'packages/livefire/lib/src/snapshot_codec.dart',
  ];
  final hubText = hubSources.map(read).join('\n');
  final patterns = [
    RegExp(r"\[\s*'type'\s*\]\s*(?:==|!=)\s*'(\w+)'"),
    RegExp(r"\btype\s*(?:==|!=)\s*'(\w+)'"),
    RegExp(r"'type'\s*:\s*'(\w+)'"),
    RegExp(r'"type"\s*:\s*"(\w+)"'),
  ];
  final found = {
    for (final pattern in patterns)
      for (final match in pattern.allMatches(hubText)) match[1]!,
  };
  final documented = {
    for (final frame in frames)
      if (frame['handledBy'] == 'hub' &&
          frame['name'] != 'command (game-defined)')
        frame['name'] as String,
  };
  final undocumented = found.difference(documented);
  final missing = documented.difference(found);
  if (undocumented.isNotEmpty) {
    problems.add('In code without documentation: ${undocumented.join(', ')}');
  }
  if (missing.isNotEmpty) {
    problems.add('Documented without implementation: ${missing.join(', ')}');
  }

  const authorities = {
    'publish': 'packages/livefire_server/lib/src/relay_authority.dart',
    'publishRoom': 'packages/livefire_server/lib/src/relay_authority.dart',
    'input': 'packages/livefire_server/lib/src/movement_authority.dart',
  };
  for (final frame in frames) {
    for (final instance in (frame['documentedInstances'] as List? ?? [])) {
      final type = (instance['type'] as String?)?.split(' ').first;
      final implementation = authorities[type];
      if (implementation == null) {
        problems.add(
          "Authority frame '$type' has no known implementation file",
        );
      } else if (!read(implementation).contains("'$type'")) {
        problems.add("'$type' not found in $implementation");
      }
    }
  }

  final sources = spec['sources'] as Map?;
  for (final key in ['hub', 'snapshots']) {
    final path = sources?[key];
    if (path is! String ||
        !File('${repo.path}/$path').existsSync() ||
        read(path).isEmpty) {
      problems.add('spec.sources.$key does not resolve: $path');
    }
  }
  final closeCodes = spec['closeCodes'] as List? ?? [];
  if (closeCodes.isEmpty) problems.add('closeCodes is empty');
  if (problems.isNotEmpty) {
    stderr.writeln('Protocol check failed:\n  - ${problems.join('\n  - ')}');
    return false;
  }
  stdout.writeln(
    '${documented.length} hub frames match the source, ${authorities.length} '
    'authority frames verified and ${closeCodes.length} close codes documented.',
  );
  return true;
}
