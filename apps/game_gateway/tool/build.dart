import 'dart:io';

import '../../../tool/compile_js.dart';
import '../../../tool/build_node_host.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  await dartCommand(root, [
    'pub',
    'get',
    if (args.contains('--offline')) '--offline',
  ]);
  await compileJsModule(
    root,
    'tool/release_rules.dart',
    'release_rules.mjs',
    exports: '''
const rules = runtime.__livefireModule;
export default rules;
export const { collection, catalog, assetCollection, grantCollection } = rules.collections;
export const { maxManifest, maxBuild, maxFile } = rules.limits;
export const {
  assetServiceDid, gatewayOrigin, validDid, validRecordCid, validBlobCid,
  validPath: pathOK, validOperationName, workerValue: workerDescriptor,
  collectionValues: releaseCollections, splitFiles: checkSplitFiles,
  planValues: assetPlan, keyForPlan: assetPlanKey, keyForManifest: manifestKey,
  urlForGame: gameURL, fileCid, sha256Hex,
} = rules;
export const cidOfDigest = (digest) => rules.cidOfDigest(new Uint8Array(digest));
''',
  );
  await compileJsModule(
    root,
    'tool/gateway_runtime.dart',
    'gateway_runtime.mjs',
    exports: '''
export default runtime.__livefireModule;
export class ReleaseArchive {
  constructor(database, limit = 1024 * 1024 * 1024) {
    return runtime.__livefireModule.archive(database, limit);
  }
}
''',
  );
  await compileJsModule(root, 'tool/identity.dart', 'identity.mjs');
  await compileJsModule(root, 'tool/assets.dart', 'assets.mjs');
  await File('${root.path}/worker.mjs').writeAsString('''
import runtime from "./build/gateway_runtime.mjs";

export class GameRoom {
  constructor(context) {
    this.storage = context.storage;
  }

  fetch(request) {
    return runtime.room(request, this.storage);
  }
}

export default { fetch: runtime.fetch };
''');
  await compileJsModule(
    root,
    'tool/public_fetch.dart',
    'public_fetch.mjs',
    imports: """
import { resolve4 } from "node:dns/promises";
import { BlockList, isIPv4 } from "node:net";
import { request } from "node:https";
import { Readable } from "node:stream";
""",
    exports: """
export const { publicAddress, publicFetch } = runtime.__livefireModule({
  resolve4, blockList: () => new BlockList(), isIPv4, request,
  toWeb: (response) => Readable.toWeb(response),
});
""",
  );
  await buildNodeHost(
    root,
    imports: 'import { publicFetch } from "./public_fetch.mjs";',
    bindingName: 'createHost',
    port: 8081,
  );
  await compileJsModule(
    root,
    'tool/takedown.dart',
    'takedown.mjs',
    imports: 'import { DatabaseSync } from "node:sqlite";',
    exports: """
runtime.__livefireModule((path) => new DatabaseSync(path), process.argv.slice(2));
console.log("Removed the retained release.");
""",
  );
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
