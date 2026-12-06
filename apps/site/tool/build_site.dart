import 'dart:io';

import '../../../tool/compile_js.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  final offline = args.contains('--offline');
  final pubDir = Directory('${root.path}/public');
  await pubDir.create(recursive: true);

  // 1. Compile browser directory fallback script.
  await dartCommand(root, ['pub', 'get', if (offline) '--offline']);
  final dirJs = '${pubDir.path}/directory.dart.js';
  await dartCommand(root, [
    'compile',
    'js',
    '--no-source-maps',
    '-O2',
    '-o',
    dirJs,
    'web/directory.dart',
  ]);
  final deps = File('$dirJs.deps');
  if (await deps.exists()) await deps.delete();

  // 2. Compile embedded publisher UI into public/publish/.
  await dartCommand(Directory('${root.path}/publisher'), [
    'run',
    'tool/build.dart',
    '--output',
    '${pubDir.path}/publish',
    if (offline) '--offline',
  ]);
}
