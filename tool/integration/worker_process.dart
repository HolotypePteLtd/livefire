import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Starts the production Wasmtime runtime with isolated browser test inputs.
class WorkerProcess {
  WorkerProcess._(this._process, this._files, this.environment);

  final Process _process;
  final Directory _files;
  final Map<String, String> environment;

  static Future<WorkerProcess> start(
    Directory repository, {
    required bool realtime,
    String? wasmPath,
  }) async {
    final runtime = Directory('${repository.path}/apps/worker_runtime');
    final python = Platform.environment['RUNTIME_PYTHON'] ?? 'python3';
    final files = await Directory.systemTemp.createTemp(
      'livefire-worker-check-',
    );
    Process? process;
    try {
      if (!realtime) {
        process = await Process.start(
          python,
          ['tests/hosts.py'],
          workingDirectory: runtime.path,
          environment: {
            'PYTHONPATH': runtime.path,
            'PYTHONDONTWRITEBYTECODE': '1',
          },
        );
        unawaited(stderr.addStream(process.stderr));
        final line = await process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first
            .timeout(const Duration(seconds: 30));
        final fixture = jsonDecode(line) as Map<String, dynamic>;
        return WorkerProcess._(process, files, {
          'LF_TEST_WORKER_PORT': '${fixture['port']}',
          'LF_TEST_WORKER_MODULE': fixture['module'] as String,
        });
      }

      final List<int> bytes;
      if (wasmPath != null) {
        bytes = await File(wasmPath).readAsBytes();
      } else {
        final compiled = await Process.run(
          python,
          [
            '-c',
            'from test_simulation import COUNTER; from wasmtime import wat2wasm; '
                'import sys; sys.stdout.buffer.write(wat2wasm(COUNTER))',
          ],
          workingDirectory: runtime.path,
          environment: {'PYTHONDONTWRITEBYTECODE': '1'},
          stdoutEncoding: null,
        );
        if (compiled.exitCode != 0) throw StateError('${compiled.stderr}');
        bytes = compiled.stdout as List<int>;
      }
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
      ]);
      if (tls.exitCode != 0) throw StateError('${tls.stderr}');
      process = await Process.start(
        python,
        [
          '-m',
          'gunicorn',
          '--no-control-socket',
          '--bind',
          '127.0.0.1:0',
          '--workers',
          '1',
          '--threads',
          '40',
          '--graceful-timeout',
          '2',
          'room_server:application',
        ],
        workingDirectory: runtime.path,
        environment: {
          'WORKER_EXECUTOR_TOKEN': 't' * 40,
          'PYTHONDONTWRITEBYTECODE': '1',
        },
      );
      final ready = Completer<String>();
      final listener = RegExp(r'Listening at: http://127\.0\.0\.1:(\d+)');
      process.stderr
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            final match = listener.firstMatch(line);
            if (!ready.isCompleted && match != null) {
              ready.complete(match[1]!);
            }
            stderr.writeln(line);
          });
      unawaited(process.stdout.drain<void>());
      unawaited(
        process.exitCode.then((code) {
          if (!ready.isCompleted)
            ready.completeError(
              StateError('Worker runtime exited with status $code.'),
            );
        }),
      );
      final port = await ready.future.timeout(const Duration(seconds: 30));
      final module = await File('${files.path}/room.wasm').writeAsBytes(bytes);
      return WorkerProcess._(process, files, {
        'LF_TEST_WORKER_PORT': port,
        'LF_TEST_WORKER_MODULE_FILE': module.path,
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
