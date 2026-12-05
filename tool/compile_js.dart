import 'dart:io';

Future<void> dartCommand(Directory cwd, List<String> args) async {
  final process = await Process.start(
    Platform.resolvedExecutable,
    args,
    workingDirectory: cwd.path,
    mode: ProcessStartMode.inheritStdio,
  );
  final status = await process.exitCode;
  if (status != 0) {
    throw ProcessException(Platform.resolvedExecutable, args, '', status);
  }
}

/// Build a Dart interop entry point into an ES module export.
Future<void> compileJsModule(
  Directory root,
  String input,
  String filename,
) async {
  final output = Directory('${root.path}/build');
  await output.create(recursive: true);
  final workspace = await output.createTemp('dart-module-');
  try {
    final script = File('${workspace.path}/compiled.js');
    await dartCommand(root, [
      'compile',
      'js',
      '--server-mode',
      '--no-source-maps',
      '-O2',
      '-o',
      script.path,
      input,
    ]);
    final module = File('${workspace.path}/$filename');
    // Dart sees a module-local global object, including the registered API.
    await module.writeAsString('''
const runtime = Object.create(globalThis);
(function (globalThis, self) {
${await script.readAsString()}
})(runtime, runtime);
export default runtime.__livefireModule;
''');
    await module.rename('${output.path}/$filename');
  } finally {
    await workspace.delete(recursive: true);
  }
}
