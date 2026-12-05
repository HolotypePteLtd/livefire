import 'dart:convert';
import 'dart:io';

import '../../../tool/build_files.dart';
import 'agent_files.dart';
import 'check_spec.dart';

void main(List<String> args) {
  final site = File.fromUri(Platform.script).parent.parent;
  switch (args) {
    case ['gen']:
      generateAgentFiles(site);
    case ['prepare']:
      _prepare(site);
    case ['spec']:
      if (!checkSpec(site)) exitCode = 1;
    case ['check']:
      _checkRelease(Directory('${site.path}/dist'));
    case ['routes']:
      _writeRoutes(Directory('${site.path}/dist'));
    default:
      stderr.writeln(
        'Usage: dart tool/static.dart gen|prepare|spec|check|routes',
      );
      exitCode = 64;
  }
}

void _prepare(Directory site) {
  final output = Directory('${site.path}/.astro/platform-public');
  if (output.existsSync()) output.deleteSync(recursive: true);
  for (final path in [
    '_headers',
    'agents/publish',
    'favicon.svg',
    'fonts',
    'llms.txt',
    'llms-full.txt',
    'spec',
  ]) {
    final source = '${site.path}/public/$path';
    final entity = FileSystemEntity.isDirectorySync(source)
        ? Directory(source)
        : File(source);
    copyBuildEntry(entity, '${output.path}/$path');
  }
  for (final name in ['directory.dart.js', 'docs_search.dart.js']) {
    copyBuildEntry(File('${site.path}/build/$name'), '${output.path}/$name');
  }
  final guide = File('${output.path}/agents/publish/instructions.txt');
  const example = 'https://publish.example.com';
  final origin = Uri.parse(
    Platform.environment['PUBLISHER_ORIGIN'] ?? example,
  ).origin;
  guide.writeAsStringSync(guide.readAsStringSync().replaceAll(example, origin));
}

String _name(FileSystemEntity entry) =>
    entry.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty);

void _checkRelease(Directory dist) {
  void allow(Directory directory, Set<String> names) {
    for (final entry in directory.listSync()) {
      if (!names.contains(_name(entry))) {
        throw StateError('Unexpected platform release entry: ${entry.path}');
      }
    }
  }

  allow(dist, {
    '404.html',
    '_astro',
    '_headers',
    '_routes.json',
    'agents',
    'developers',
    'docs',
    'favicon.svg',
    'fonts',
    'index.html',
    'llms-full.txt',
    'llms.txt',
    'pagefind',
    'publish',
    'directory.dart.js',
    'docs_search.dart.js',
    'sitemap-0.xml',
    'sitemap-index.xml',
    'spec',
  });
  allow(Directory('${dist.path}/agents'), {'publish'});
  final publisher = Directory('${dist.path}/publish');
  if (publisher.existsSync()) {
    allow(publisher, {
      'index.html',
      'oauth-client.json',
      'oauth.mjs',
      'publisher.css',
      'publisher.dart.js',
      'worker-guide.md',
    });
  }
}

/// Let Pages serve current static files. Withdrawn files reach the Functions
/// router instead of being served from an old edge cache.
void _writeRoutes(Directory dist) {
  final excluded = <String>['/index.html'];
  const trees = {'docs', '_astro', 'pagefind', 'fonts', 'spec'};
  final roots = dist.listSync()..sort((a, b) => a.path.compareTo(b.path));
  for (final entry in roots) {
    final name = _name(entry);
    if (name == 'index.html' || (name.startsWith('_') && name != '_astro')) {
      continue;
    }
    if (entry is! Directory) {
      excluded.add('/$name');
    } else if (trees.contains(name)) {
      excluded.add('/$name/*');
      if (name == 'docs') excluded.add('/docs');
    } else {
      final files = entry.listSync(recursive: true).whereType<File>().toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      for (final file in files) {
        final name = _name(file);
        final path = file.uri.path.substring(dist.uri.path.length - 1);
        if (name == 'index.html') {
          final prefix = path.substring(0, path.length - name.length);
          excluded.addAll([
            prefix.substring(0, prefix.length - 1),
            prefix,
            path,
          ]);
        } else if (!name.startsWith('_') && !path.endsWith('.html')) {
          excluded.add(path);
        }
      }
    }
  }
  if (excluded.length >= 100 || excluded.any((rule) => rule.length > 100)) {
    throw StateError('Static route inventory exceeds the Pages route limits.');
  }
  final rules = const JsonEncoder.withIndent('  ').convert({
    'version': 1,
    'include': ['/*'],
    'exclude': excluded,
  });
  File('${dist.path}/_routes.json').writeAsStringSync('$rules\n');
}
