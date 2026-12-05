import 'dart:io';

import '../../../tool/compile_js.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  await dartCommand(root, [
    'pub',
    'get',
    if (args.contains('--offline')) '--offline',
  ]);
  await compileJsModule(root, 'tool/release_rules.dart', 'release_rules.mjs');
  final assets = Directory('${root.path}/public');
  await assets.create(recursive: true);
  for (final (input, output) in [
    ('player.dart', 'player.js'),
    ('frame.dart', 'player-frame.js'),
  ]) {
    await dartCommand(root, [
      'compile',
      'js',
      '--no-source-maps',
      '-O2',
      '-o',
      '${assets.path}/$output',
      'web/$input',
    ]);
    final deps = File('${assets.path}/$output.deps');
    if (await deps.exists()) await deps.delete();
  }
}
