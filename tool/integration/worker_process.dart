import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../compile_js.dart';

/// Starts the production Wasmtime runtime with isolated browser test inputs.
class WorkerProcess {
  WorkerProcess._(this._process, this._files, this.environment);

  final Process _process;
  final Directory _files;
  final Map<String, String> environment;

  static Future<WorkerProcess> start(
    Directory repository, {
    required bool realtime,
    required bool offline,
    String? wasmPath,
  }) async {
    final runtime = Directory('${repository.path}/apps/worker_runtime');
    final binary =
        Platform.environment['WORKER_WASM_HOST'] ??
        '${runtime.path}/wasm_host/target/debug/livefire-wasm-host';
    if (!await File(binary).exists()) {
      throw StateError(
        'Build the Rust host first, or set WORKER_WASM_HOST to its executable.',
      );
    }
    await dartCommand(runtime, ['pub', 'get', if (offline) '--offline']);
    final files = await Directory.systemTemp.createTemp(
      'livefire-worker-check-',
    );
    Process? process;
    try {
      final key = '${files.path}/key.pem';
      final cert = '${files.path}/cert.pem';
      final tls = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-keyout',
        key,
        '-out',
        cert,
        '-days',
        '1',
        '-subj',
        '/CN=localhost',
        '-addext',
        'subjectAltName=DNS:localhost',
      ]);
      if (tls.exitCode != 0) throw StateError('${tls.stderr}');
      process = await Process.start(
        Platform.resolvedExecutable,
        ['test/browser_host.dart', files.path],
        workingDirectory: runtime.path,
        environment: {
          'WORKER_EXECUTOR_TOKEN': 't' * 40,
          'WORKER_WASM_HOST': binary,
        },
      );
      unawaited(stderr.addStream(process.stderr));
      final line = await process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(const Duration(seconds: 30));
      final ports = jsonDecode(line) as Map<String, Object?>;
      final module = wasmPath == null
          ? '${runtime.path}/test/fixtures/${realtime ? 'counter' : 'host-call'}.wasm'
          : File(wasmPath).absolute.path;
      return WorkerProcess._(process, files, {
        'LF_TEST_WORKER_PORT':
            '${ports[realtime ? 'roomPort' : 'executorPort']}',
        'LF_TEST_WORKER_MODULE_FILE': module,
        'LF_TEST_KEY': key,
        'LF_TEST_CERT': cert,
        if (wasmPath != null) 'LF_TEST_REAL_PHYSICS': '1',
      });
    } catch (_) {
      process?.kill();
      if (process != null) await process.exitCode;
      await files.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> stop() async {
    _process.kill();
    await _process.exitCode.timeout(
      const Duration(seconds: 10),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return _process.exitCode;
      },
    );
    await _files.delete(recursive: true);
  }
}
