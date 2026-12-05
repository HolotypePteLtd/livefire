import 'dart:convert';
import 'dart:io';

/// Report links and local assets that would return 404 from the built site.
void main(List<String> args) {
  final directory = Directory(args.isEmpty ? 'dist' : args.single).absolute;
  final root = directory.uri;
  final attributes = RegExp(
    r'''\b(href|src|srcset)\s*=\s*["']([^"']+)["']''',
    caseSensitive: false,
  );
  final files =
      directory
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.html'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  final missing = <String, Set<String>>{};
  var found = 0;
  for (final page in files) {
    final html = utf8.decode(page.readAsBytesSync(), allowMalformed: true);
    for (final match in attributes.allMatches(html)) {
      final refs = match[1]!.toLowerCase() == 'srcset'
          ? match[2]!
                .split(',')
                .map((part) => part.trim().split(RegExp(r'\s+')).first)
          : [match[2]!];
      for (final value in refs) {
        final ref = Uri.tryParse(value);
        if (ref == null ||
            ref.hasScheme ||
            ref.hasAuthority ||
            ref.path.isEmpty)
          continue;
        final target = ref.path.startsWith('/')
            ? root.resolveUri(Uri(path: ref.path.substring(1)))
            : page.uri.resolveUri(Uri(path: ref.path));
        if (!target.path.startsWith(root.path)) continue;
        if (FileSystemEntity.typeSync(target.toFilePath()) !=
            FileSystemEntityType.notFound) {
          found++;
        } else {
          missing
              .putIfAbsent(target.path.substring(root.path.length), () => {})
              .add(page.path);
        }
      }
    }
  }
  stdout.writeln(
    'Scanned ${files.length} pages and resolved $found local references.',
  );
  if (missing.isEmpty) {
    stdout.writeln('No missing local references.');
  } else {
    stdout.writeln('Missing local references:');
    for (final target in missing.keys.toList()..sort()) {
      for (final page in missing[target]!.take(3)) {
        stdout.writeln('  $target <- $page');
      }
    }
  }
}
