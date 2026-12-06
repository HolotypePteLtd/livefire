import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'common.dart';

typedef HostCall = Future<Object?> Function(String name, Object? input);

class WasmFailure implements Exception {
  WasmFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// A child process owns each Wasmtime engine. Only the validated guest ABI
/// crosses this pipe, and the child inherits none of the service credentials.
class WasmHost {
  WasmHost(this.binary);
  final String binary;
  final _serial = Serial();
  Process? _process;
  StreamIterator<String>? _replies;
  var _closed = false;

  Future<void> _start() async {
    final process = await Process.start(
      binary,
      [],
      includeParentEnvironment: false,
    );
    _process = process;
    unawaited(process.stderr.drain<void>());
    _replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
  }

  Future<Object?> request(Json input, {HostCall? call}) =>
      _serial.run(() async {
        if (_closed) throw WasmFailure('The Wasm host is closed.');
        if (_process == null) await _start();
        final process = _process!;
        try {
          return await _exchange(
            input,
            call,
            process,
            _replies!,
          ).timeout(const Duration(seconds: 35));
        } on WasmFailure {
          rethrow;
        } on Refused {
          rethrow;
        } catch (_) {
          await _stop();
          throw WasmFailure('The Wasm host did not complete the operation.');
        }
      });

  Future<Object?> _exchange(
    Json input,
    HostCall? call,
    Process process,
    StreamIterator<String> replies,
  ) async {
    process.stdin.writeln(jsonEncode(input));
    await process.stdin.flush();
    Refused? refusal;
    while (await replies.moveNext()) {
      final reply = object(jsonDecode(replies.current));
      switch (reply['type']) {
        case 'result':
          if (refusal != null) throw refusal;
          return reply['value'];
        case 'error':
          if (refusal != null) throw refusal;
          throw WasmFailure(string(reply['message']));
        case 'host-call':
          Json response;
          try {
            if (call == null)
              throw const Refused(403, 'Host calls are unavailable.');
            final value = await call(string(reply['name']), reply['input']);
            response = {
              'type': 'host-result',
              'accepted': true,
              'value': value,
            };
          } on Refused catch (error) {
            refusal = error;
            response = {'type': 'host-result', 'accepted': false};
          } catch (_) {
            response = {'type': 'host-result', 'accepted': false};
          }
          process.stdin.writeln(jsonEncode(response));
          await process.stdin.flush();
        default:
          throw const FormatException('Invalid Wasm host reply');
      }
    }
    throw const FormatException('Wasm host disconnected');
  }

  Future<void> _stop() async {
    final process = _process;
    final replies = _replies;
    _process = null;
    _replies = null;
    process?.kill(ProcessSignal.sigkill);
    await replies?.cancel();
    await process?.exitCode;
  }

  Future<void> close() {
    _closed = true;
    return _serial.run(_stop);
  }

  Future<void> validate(List<int> module, String profile) async {
    await request({
      'type': 'validate',
      'module': base64Encode(module),
      'profile': profile,
    });
  }

  Future<({Object? result, bool cold})> run(
    List<int> module,
    Json input, {
    HostCall? call,
    bool rules = false,
  }) async {
    final reply = object(
      await request({
        'type': 'run',
        'module': base64Encode(module),
        'input': input,
        'host': call != null,
        'rules': rules,
      }, call: call),
    );
    return (result: reply['result'], cold: reply['cold'] == true);
  }
}

class JobHosts {
  JobHosts(String binary) : _hosts = List.generate(3, (_) => WasmHost(binary));
  final List<WasmHost> _hosts;
  var _next = 0;

  WasmHost get next {
    final host = _hosts[_next];
    _next = (_next + 1) % _hosts.length;
    return host;
  }

  Future<void> close() async => Future.wait(_hosts.map((host) => host.close()));
}
