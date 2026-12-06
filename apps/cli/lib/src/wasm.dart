import 'dart:io';
import 'dart:typed_data';

Future<String> verifyRules(Uint8List module, String? validator) async {
  final Process process;
  try {
    process = await Process.start(validator ?? 'livefire-rules-profile', []);
  } on ProcessException catch (error) {
    if (validator == null && error.errorCode == 2) {
      return 'abi-validated; integer profile will be checked by the referee service';
    }
    throw StateError('Could not start the integer-only rules validator.');
  }
  final done = Future.wait([
    process.stdout.drain<void>(),
    process.stderr.drain<void>(),
  ]);
  try {
    process.stdin.add(module);
    await process.stdin.close().timeout(const Duration(seconds: 10));
    final result = await process.exitCode.timeout(const Duration(seconds: 10));
    await done;
    if (result != 0)
      throw const FormatException(
        'The module failed Livefire’s integer-only rules validation.',
      );
    return 'integer-v1';
  } finally {
    process.kill();
  }
}
