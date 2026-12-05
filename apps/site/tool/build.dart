import 'dart:io';

import '../../../tool/compile_js.dart';

Future<void> main() async {
  final root = File.fromUri(Platform.script).parent.parent;
  await compileJsModule(root, 'tool/pages.dart', 'pages.mjs');
  const routes = {
    '[[missing]].js': ('notFound', 'onRequest', '../'),
    'index.js': ('index', 'onRequestGet', '../'),
    'api/agent-auth/[action].js': ('agentAuth', 'onRequest', '../../../'),
    'api/asset-uploads/[[path]].js': ('assets', 'onRequest', '../../../'),
    'api/games/[[path]].js': ('games', 'onRequest', '../../../'),
    'api/publisher/[action].js': ('publisherAuth', 'onRequest', '../../../'),
  };
  for (final MapEntry(key: path, value: (handler, export, prefix))
      in routes.entries) {
    final entry = File('${root.path}/functions/$path');
    await entry.parent.create(recursive: true);
    await entry.writeAsString(
      'export { $handler as $export } from "${prefix}lib/pages.mjs";\n',
    );
  }
}
