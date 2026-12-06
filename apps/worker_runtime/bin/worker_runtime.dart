import 'dart:async';
import 'dart:io';

import 'package:livefire_worker_runtime/worker_runtime.dart';

Future<void> main() async {
  final env = Platform.environment;
  final runtime = WorkerRuntime(env);
  final ports = await runtime.start(
    InternetAddress(env['WORKER_BIND_ADDRESS'] ?? '0.0.0.0'),
    int.parse(env['WORKER_PORT'] ?? '8080'),
    int.parse(env['WORKER_ROOM_PORT'] ?? '8081'),
  );
  stdout.writeln(
    '{"executorPort":${ports.executor},"roomPort":${ports.rooms}}',
  );
  final stopped = Completer<void>();
  void stop(ProcessSignal _) {
    if (!stopped.isCompleted) stopped.complete();
  }

  final interrupt = ProcessSignal.sigint.watch().listen(stop);
  final terminate = Platform.isWindows
      ? null
      : ProcessSignal.sigterm.watch().listen(stop);
  await stopped.future;
  await interrupt.cancel();
  await terminate?.cancel();
  await runtime.close();
}
