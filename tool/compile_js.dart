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
  String filename, {
  String imports = '',
  String exports = 'export default runtime.__livefireModule;',
}) async {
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
$imports
const runtime = new Proxy(Object.create(null), {
  get(local, name) {
    if (Object.hasOwn(local, name)) return local[name];
    return Reflect.get(globalThis, name, globalThis);
  },
});
Object.defineProperties(runtime, {
  fetch: { value: (...args) => globalThis.fetch(...args) },
  // Browser timers require the real global object as their receiver.
  setTimeout: { value: globalThis.setTimeout.bind(globalThis) },
  clearTimeout: { value: globalThis.clearTimeout.bind(globalThis) },
  setInterval: { value: globalThis.setInterval.bind(globalThis) },
  clearInterval: { value: globalThis.clearInterval.bind(globalThis) },
  // The Dart server compiler uses this hook to schedule Future continuations.
  scheduleImmediate: { value: (fn) => globalThis.queueMicrotask(fn) },
});
(function (globalThis, self) {
${await script.readAsString()}
})(runtime, runtime);
$exports
''');
    await module.rename('${output.path}/$filename');
  } finally {
    await workspace.delete(recursive: true);
  }
}
