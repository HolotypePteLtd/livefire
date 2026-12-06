import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:livefire_worker_runtime/src/admin.dart';
import 'package:livefire_worker_runtime/src/common.dart';
import 'package:livefire_worker_runtime/src/runtime_state.dart';
import 'package:livefire_worker_runtime/src/wasm_host.dart';
import 'package:sqlite3/sqlite3.dart';

Future<void> main(List<String> args) async {
  try {
    await _run(args);
  } catch (error) {
    final message = switch (error) {
      FormatException() => error.message,
      FileSystemException() => error.message,
      SqliteException() => error.message,
      WasmFailure() => error.message,
      Refused() => error.message,
      _ => null,
    };
    if (message == null) rethrow;
    stderr.writeln(message);
    exitCode = 1;
  }
}

Future<void> _run(List<String> args) async {
  final parser = ArgParser();
  parser.addCommand('validate')..addFlag('rules', negatable: false);
  parser.addCommand('preview')
    ..addFlag('rules', negatable: false)
    ..addOption('input', defaultsTo: '{}')
    ..addOption('actor')
    ..addOption('bindings');
  for (final name in ['backup', 'restore', 'metrics', 'confirm-effect']) {
    parser.addCommand(name);
  }
  final options = parser.parse(args).command;
  switch (options?.name) {
    case 'backup' || 'restore':
      if (options!.rest.length != 2)
        throw const FormatException(
          'Specify source and destination database paths',
        );
      await backup(File(options.rest[0]), File(options.rest[1]));
    case 'validate' || 'preview':
      final preview = options!.name == 'preview';
      if (options.rest.length != (preview ? 2 : 1)) {
        throw const FormatException(
          'Specify the Wasm module and an operation for preview',
        );
      }
      final rules = options.flag('rules');
      final file = File(options.rest.first);
      if (await file.length() > 524288)
        throw const FormatException('Module exceeds 512 KiB');
      final module = await file.readAsBytes();
      final host = WasmHost(
        Platform.environment['WORKER_WASM_HOST'] ?? 'livefire-wasm-host',
      );
      try {
        await host.validate(module, rules ? 'rules' : 'job');
        if (preview) {
          final fixture = options.option('bindings');
          final bindings = fixture == null
              ? const {}
              : object(jsonDecode(await File(fixture).readAsString()));
          final result = await host.run(
            module,
            {
              'operation': options.rest[1],
              'actor': options.option('actor'),
              'input': jsonDecode(options.option('input')!),
            },
            rules: rules,
            call: (name, _) async {
              if (!bindings.containsKey(name))
                throw Refused(400, 'No local fixture for $name');
              return bindings[name];
            },
          );
          stdout.writeln(jsonEncode(result.result));
        } else {
          stdout.writeln('Valid worker ABI.');
        }
      } finally {
        await host.close();
      }
    case 'metrics' || 'confirm-effect':
      final runtime = RuntimeState(Platform.environment);
      try {
        if (options!.name == 'metrics' && options.rest.isEmpty) {
          stdout.writeln(jsonEncode(metrics(runtime)));
        } else if (options.name == 'confirm-effect' &&
            options.rest.length == 2) {
          reconcile(
            runtime,
            options.rest[0],
            await File(options.rest[1]).readAsString(),
          );
        } else {
          throw const FormatException(
            'Supply the job ID and verified response JSON',
          );
        }
      } finally {
        runtime.close();
      }
    default:
      throw FormatException(
        'Usage: worker-tool ${parser.commands.keys.join(' | ')}',
      );
  }
}
