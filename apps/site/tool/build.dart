import 'dart:io';

import '../../../tool/compile_js.dart';
import '../../../tool/build_node_host.dart';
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
  await compileJsModule(
    root,
    'tool/pages.dart',
    'pages.mjs',
    imports: 'import upload from "../../game_gateway/build/assets.mjs";',
    exports: '''
export const {
  missing, publisherAuth, handleAuth, agentAuth,
  handleHandoff, assets, games, directoryPage, gameDetail, syncGame,
} = runtime.__livefireModule(upload);
''',
  );
  await buildNodeHost(
    root,
    imports: """
import { games } from "./pages.mjs";
import { publicFetch } from "../../game_gateway/build/public_fetch.mjs";
""",
    extraArguments: ', games',
    bindingName: 'createSiteHost',
    port: 8082,
  );
  final oldIndex = File('${root.path}/functions/index.js');
  if (await oldIndex.exists()) await oldIndex.delete();
  const routes = {
    '[[missing]].js': ('missing', 'onRequest', '../'),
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
      'export { $handler as $export } from "${prefix}build/pages.mjs";\n',
    );
  }
}
