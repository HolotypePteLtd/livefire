import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import 'common.dart';
import 'fernet.dart';
import 'schema.dart';

class RuntimeState {
  RuntimeState(Map<String, String> values, {HttpClient? client})
    : env = Map.unmodifiable(values),
      client = client ?? HttpClient() {
    this.client.connectionTimeout = const Duration(seconds: 6);
    final directory = Directory(env['WORKER_DATA'] ?? '/data');
    directory.createSync(recursive: true);
    db = sqlite3.open('${directory.path}/workers.sqlite3');
    db.execute('PRAGMA busy_timeout=5000');
    db.execute(runtimeSchema);
  }

  final Map<String, String> env;
  final HttpClient client;
  late final Database db;
  late final Fernet box = Fernet(env['WORKER_ENCRYPTION_KEY']!);

  String get binary => env['WORKER_WASM_HOST'] ?? 'livefire-wasm-host';

  T transaction<T>(T Function() body) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final result = body();
      db.execute('COMMIT');
      return result;
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  Row? one(String sql, [List<Object?> args = const []]) =>
      db.select(sql, args).firstOrNull;
  bool has(String sql, [List<Object?> args = const []]) =>
      one(sql, args) != null;

  Json profiles() {
    final file = env['WORKER_PROFILES'];
    if (file == null || file.isEmpty) return {};
    return object(jsonDecode(File(file).readAsStringSync()));
  }

  int limit(String name, int fallback) => int.parse(env[name] ?? '$fallback');

  Uint8List seal(Object? value) => box.seal(encode(value));
  Object? unseal(Object? value) => jsonDecode(utf8.decode(box.open(value)));

  void observe(String label, int status, Stopwatch watch) {
    final day = nowSeconds() ~/ 86400;
    try {
      transaction(() {
        db.execute(
          'INSERT INTO runtime_metrics VALUES(?,?,?,1,?) ON CONFLICT(day,label,status) '
          'DO UPDATE SET samples=samples+1,duration_us=duration_us+excluded.duration_us',
          [day, label, status, watch.elapsedMicroseconds],
        );
        db.execute('DELETE FROM runtime_metrics WHERE day<?', [day - 30]);
      });
    } on SqliteException {
      // Metrics never block execution.
    }
  }

  Future<({int status, Object? value})> fetch(
    Uri target, {
    Object? body,
    String method = 'GET',
    Map<String, String> headers = const {},
    required int limit,
    bool sendNullBody = false,
  }) async {
    final request = await client.openUrl(method, target);
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    headers.forEach(request.headers.set);
    if (body != null || sendNullBody) request.add(encode(body));
    final response = await request.close().timeout(
      const Duration(seconds: 6),
      onTimeout: () {
        request.abort();
        throw TimeoutException('Upstream response timed out');
      },
    );
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 6))) {
      if (bytes.length + chunk.length > limit) {
        throw const Refused(502, 'Upstream response exceeds limit.');
      }
      bytes.add(chunk);
    }
    return (
      status: response.statusCode,
      value: jsonDecode(utf8.decode(bytes.takeBytes())),
    );
  }

  void close() {
    client.close(force: true);
    db.dispose();
  }
}
