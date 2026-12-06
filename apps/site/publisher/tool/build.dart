import 'dart:convert';
import 'dart:io';

import '../../../../tool/build_files.dart';
import '../../../../tool/compile_js.dart';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  final options = <String, String?>{
    'output': '${root.path}/build/web',
    'gateway-origin': Platform.environment['GAME_ORIGIN'],
    'publisher-origin': Platform.environment['PUBLISHER_ORIGIN'],
    'node-origin': Platform.environment['ASSET_NODE_ORIGIN'],
    'pds-origin': Platform.environment['ASSET_PDS_ORIGIN'],
    'asset-did': Platform.environment['ASSET_DID'],
  };
  var offline = false;
  var refreshOauth = false;
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--offline') {
      offline = true;
    } else if (arg == '--refresh-oauth') {
      refreshOauth = true;
    } else if (arg.startsWith('--') &&
        options.containsKey(arg.substring(2)) &&
        i + 1 < args.length) {
      options[arg.substring(2)] = args[++i];
    } else {
      throw ArgumentError('Unknown or incomplete publisher build option: $arg');
    }
  }

  final installation = Map.of(options)..remove('output');
  final configured = installation.values.whereType<String>().length;
  if (configured != 0 && configured != installation.length) {
    throw ArgumentError(
      'Set the game, publisher, node and PDS origins and the asset DID together.',
    );
  }
  for (final name in installation.keys.where(
    (key) => key.endsWith('-origin'),
  )) {
    final value = installation[name];
    if (value == null) continue;
    final uri = Uri.parse(value);
    if (uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw ArgumentError('Use an HTTPS origin without a path for --$name.');
    }
    installation[name] = uri.origin;
  }
  final gateway = installation['gateway-origin'];
  final publisher = installation['publisher-origin'];
  final did = installation['asset-did'];
  if (did != null &&
      !RegExp(r'^did:(plc:[a-z2-7]{24}|web:[a-z0-9.-]+)$').hasMatch(did)) {
    throw ArgumentError('Invalid asset DID.');
  }
  if (publisher != null && publisher == gateway) {
    throw ArgumentError('Use separate publisher and game origins.');
  }

  await dartCommand(root, ['pub', 'get', if (offline) '--offline']);
  final destination = Directory(options['output']!).absolute;
  await destination.create(recursive: true);
  final output = '${destination.path}/publisher.dart.js';
  await dartCommand(root, [
    'compile',
    'js',
    '-O2',
    '--no-source-maps',
    if (installation['node-origin'] case final String node) '-DHUB_NODE=$node',
    if (gateway != null) ...['-DHUB_GATEWAY=$gateway', '-DHUB_ASSET_DID=$did'],
    if (installation['pds-origin'] case final String pds) '-DHUB_PDS=$pds',
    'lib/publisher.dart',
    '-o',
    output,
  ]);
  final deps = File('$output.deps');
  if (await deps.exists()) await deps.delete();
  copyBuildEntry(Directory('${root.path}/web'), destination.path);
  if (publisher != null) {
    final metadata = File('${destination.path}/oauth-client.json');
    final fields =
        jsonDecode(await metadata.readAsString()) as Map<String, dynamic>;
    final base = '$publisher/publish/';
    fields.addAll({
      'client_uri': base,
      'client_id': '${base}oauth-client.json',
      'redirect_uris': [base],
    });
    await metadata.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(fields)}\n',
    );
  }
  await File(
    '${root.parent.parent.parent.path}/docs/worker-abi.md',
  ).copy('${destination.path}/worker-guide.md');
  for (final name in [
    'account.js',
    'editor.js',
    'hosting-config.mjs',
    'manifest.mjs',
    'upload.mjs',
    'asset-upload.mjs',
    'identity.mjs',
    'publishing.mjs',
    'worker-abi.mjs',
    'release-download.mjs',
    'zip.mjs',
  ]) {
    final stale = File('${destination.path}/$name');
    if (await stale.exists()) await stale.delete();
  }

  final vendoredOauth = File('${destination.path}/oauth.mjs');
  if (refreshOauth || !await vendoredOauth.exists()) {
    await _run(root, 'npm', [
      'ci',
      '--no-audit',
      '--no-fund',
      if (offline) '--offline',
    ]);
    final build = Directory('${root.path}/build');
    await build.create(recursive: true);
    final workspace = await build.createTemp('oauth-bundle-');
    try {
      final entry = File('${workspace.path}/oauth-vendor.js');
      await entry.writeAsString('''
import { BrowserOAuthClient } from "@atproto/oauth-client-browser";
globalThis.livefireBrowserOAuthClient = BrowserOAuthClient;
''');
      await _run(root, 'npm', [
        'exec',
        '--offline',
        '--',
        'esbuild',
        entry.path,
        '--bundle',
        '--format=esm',
        '--minify',
        '--outfile=${destination.path}/oauth.mjs',
      ]);
    } finally {
      await workspace.delete(recursive: true);
    }
  }
  stdout.writeln(destination.path);
}

Future<void> _run(Directory root, String command, List<String> args) async {
  final process = await Process.start(
    command,
    args,
    workingDirectory: root.path,
    mode: ProcessStartMode.inheritStdio,
    runInShell: Platform.isWindows,
  );
  final status = await process.exitCode;
  if (status != 0) throw ProcessException(command, args, '', status);
}
