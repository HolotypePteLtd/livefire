import 'dart:io';

import '../../../tool/compile_js.dart';
import 'astro_config.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  await dartCommand(root, [
    'pub',
    'get',
    if (args.contains('--offline')) '--offline',
  ]);
  await buildAstroConfig(root);
  await compileJsModule(root, 'tool/directory.dart', 'directory.mjs');
}
