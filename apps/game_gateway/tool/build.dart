import 'dart:io';

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  final output = Directory('${root.path}/build');
  await output.create(recursive: true);
  final workspace = await output.createTemp('release-rules-');

  Future<void> run(List<String> arguments) async {
    final process = await Process.start(
      Platform.resolvedExecutable,
      arguments,
      workingDirectory: root.path,
      mode: ProcessStartMode.inheritStdio,
    );
    final status = await process.exitCode;
    if (status != 0) {
      throw ProcessException(
        Platform.resolvedExecutable,
        arguments,
        '',
        status,
      );
    }
  }

  try {
    await run(['pub', 'get', if (args.contains('--offline')) '--offline']);
    final script = File('${workspace.path}/release-rules.js');
    await run([
      'compile',
      'js',
      '--server-mode',
      '--no-source-maps',
      '-O2',
      '-o',
      script.path,
      'tool/release_rules.dart',
    ]);

    // Give dart2js a module-local global object and export its interop API.
    final module = File('${workspace.path}/release_rules.mjs');
    await module.writeAsString('''
const runtime = Object.create(globalThis);
(function (globalThis, self) {
${await script.readAsString()}
})(runtime, runtime);
export default runtime.__livefireReleaseRules;
''');
    await module.rename('${output.path}/release_rules.mjs');
  } finally {
    await workspace.delete(recursive: true);
  }
}
