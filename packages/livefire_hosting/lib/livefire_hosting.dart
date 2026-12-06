library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

typedef HostJson = Map<String, Object?>;
typedef HostHandler = Future<HostResponse> Function(HostRequest request);
typedef HostTransport = Future<HostResponse> Function(
  HostRequest request, {
  Duration timeout,
  bool streamResponse,
});

final _random = Random.secure();

String hostUuid() {
  final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
  bytes[6] = (bytes[6] & 0x0f) | 0x40;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  String hex(int start, int end) => bytes
      .sublist(start, end)
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
}

HostJson? hostObject(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : null;

String randomHex(int count, [int Function(int)? next]) {
  final generator = next ?? _random.nextInt;
  return List.generate(
    count,
    (_) => generator(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

class HostHeaders {
  HostHeaders([Map<String, String> initial = const {}]) {
    initial.forEach((key, value) {
      _values[key.toLowerCase()] = value;
    });
  }

  final Map<String, String> _values = {};

  String? get(String name) => _values[name.toLowerCase()];
  void set(String name, String value) => _values[name.toLowerCase()] = value;
  bool contains(String name) => _values.containsKey(name.toLowerCase());
  Map<String, String> toMap() => Map.unmodifiable(_values);
  Iterable<MapEntry<String, String>> get entries => _values.entries;
}

class HostRequest {
  HostRequest(
    this.method,
    this.url, {
    Map<String, String> headers = const {},
    HostHeaders? hostHeaders,
    Stream<List<int>>? body,
    Uint8List? bytes,
    String? text,
  }) : headers = hostHeaders ?? HostHeaders(headers),
       _bytes = bytes ?? (text == null ? null : Uint8List.fromList(utf8.encode(text))),
       _stream = body;

  final String method;
  final Uri url;
  final HostHeaders headers;
  final Uint8List? _bytes;
  final Stream<List<int>>? _stream;

  Stream<List<int>>? get body {
    if (_stream != null) return _stream;
    if (_bytes != null) return Stream<List<int>>.value(_bytes);
    return null;
  }

  Uint8List? get rawBytes => _bytes;
}

class HostResponse {
  HostResponse(
    this.status, {
    Map<String, String> headers = const {},
    HostHeaders? hostHeaders,
    Uint8List? bytes,
    String? text,
    Stream<List<int>>? stream,
    this.setCookies = const [],
    void Function()? onClose,
  }) : headers = hostHeaders ?? HostHeaders(headers),
       _bytes =
           bytes ??
           (text == null ? null : Uint8List.fromList(utf8.encode(text))),
       _stream = stream,
       _onClose = onClose;

  final int status;
  final HostHeaders headers;
  final Uint8List? _bytes;
  final Stream<List<int>>? _stream;
  final List<String> setCookies;
  final void Function()? _onClose;

  bool get ok => status >= 200 && status < 300;
  bool get isStream => _stream != null;

  Stream<List<int>>? get body {
    if (_stream != null) return _stream;
    if (_bytes != null) return Stream<List<int>>.value(_bytes);
    return null;
  }

  Uint8List get syncBytes => _bytes ?? Uint8List(0);

  Future<Uint8List> readBytes([int max = 64 * 1024 * 1024]) async {
    if (_bytes != null) {
      if (_bytes.length > max) throw const BodyTooLarge();
      return _bytes;
    }
    return readBody(_stream, max);
  }

  Future<String> readText([int max = 16 * 1024 * 1024]) async =>
      utf8.decode(await readBytes(max));

  Future<void> drain() async {
    if (_stream != null) {
      try {
        await _stream.drain<void>();
      } catch (_) {}
    }
    _onClose?.call();
  }

  void close() => _onClose?.call();

  HostResponse copyWith({
    int? status,
    Map<String, String>? extraHeaders,
    List<String>? extraCookies,
  }) {
    final merged = HostHeaders(headers.toMap());
    extraHeaders?.forEach(merged.set);
    return HostResponse(
      status ?? this.status,
      hostHeaders: merged,
      bytes: _bytes,
      stream: _stream,
      setCookies: [...setCookies, ...?extraCookies],
      onClose: _onClose,
    );
  }
}

HostResponse jsonResponse(
  Object? value,
  int status, [
  Map<String, String> headers = const {},
  List<String> setCookies = const [],
]) => HostResponse(
  status,
  text: jsonEncode(value),
  headers: {'content-type': 'application/json', ...headers},
  setCookies: setCookies,
);

HostResponse textResponse(
  String text,
  int status, [
  Map<String, String> headers = const {},
  List<String> setCookies = const [],
]) => HostResponse(
  status,
  text: text,
  headers: {'content-type': 'text/plain; charset=utf-8', ...headers},
  setCookies: setCookies,
);

HostResponse htmlResponse(
  String html,
  int status, [
  Map<String, String> headers = const {},
  List<String> setCookies = const [],
]) => HostResponse(
  status,
  text: html,
  headers: {'content-type': 'text/html; charset=utf-8', ...headers},
  setCookies: setCookies,
);

class BodyTooLarge implements Exception {
  const BodyTooLarge();
}

Future<Uint8List> readBody(Stream<List<int>>? stream, int max) async {
  if (stream == null) return Uint8List(0);
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream) {
    if (bytes.length + chunk.length > max) {
      throw const BodyTooLarge();
    }
    bytes.add(chunk);
  }
  return bytes.takeBytes();
}

Future<HostJson?> readObject(Stream<List<int>>? stream, int max) async {
  final bytes = await readBody(stream, max);
  if (bytes.isEmpty) return null;
  return hostObject(jsonDecode(utf8.decode(bytes)));
}

class HostHttpClient {
  HostHttpClient({HttpClient? client}) : _client = client ?? HttpClient() {
    _client.connectionTimeout = const Duration(seconds: 10);
  }

  final HttpClient _client;

  Future<HostResponse> call(
    HostRequest request, {
    Duration timeout = const Duration(seconds: 15),
    bool streamResponse = false,
  }) async {
    final req = await _client
        .openUrl(request.method, request.url)
        .timeout(timeout);
    req.followRedirects = false;
    request.headers.entries.forEach((entry) {
      if (entry.key == 'host' || entry.key == 'content-length') return;
      req.headers.set(entry.key, entry.value);
    });
    if (request.rawBytes != null) {
      req.contentLength = request.rawBytes!.length;
      req.add(request.rawBytes!);
    } else if (request.body != null) {
      await req.addStream(request.body!);
    }
    final res = await req.close().timeout(timeout);
    final headers = HostHeaders();
    final cookies = <String>[];
    res.headers.forEach((name, values) {
      if (name.toLowerCase() == 'set-cookie') {
        cookies.addAll(values);
      } else {
        headers.set(name, values.join(', '));
      }
    });
    if (streamResponse) {
      return HostResponse(
        res.statusCode,
        hostHeaders: headers,
        stream: res,
        setCookies: cookies,
      );
    }
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in res.timeout(timeout)) {
      bytes.add(chunk);
    }
    return HostResponse(
      res.statusCode,
      hostHeaders: headers,
      bytes: bytes.takeBytes(),
      setCookies: cookies,
    );
  }

  void close() => _client.close(force: true);
}

class HostEnv {
  HostEnv(
    Map<String, String> values, {
    this.database,
    HostTransport? transport,
    HostTransport? publicTransport,
    this.staticDir,
  }) : _values = Map.unmodifiable(values),
       _ownedClient = transport == null ? HostHttpClient() : null,
       _transport = transport,
       _publicTransport = publicTransport;

  final Map<String, String> _values;
  final HostDatabase? database;
  final HostHttpClient? _ownedClient;
  final HostTransport? _transport;
  final HostTransport? _publicTransport;
  final Directory? staticDir;

  HostTransport get transport => _transport ?? _ownedClient!.call;
  HostTransport get publicTransport => _publicTransport ?? transport;

  String? text(String name) {
    final value = _values[name];
    return value == null || value.isEmpty ? null : value;
  }

  Future<HostResponse> fetch(
    HostRequest request, {
    Duration timeout = const Duration(seconds: 15),
    bool streamResponse = false,
  }) => transport(request, timeout: timeout, streamResponse: streamResponse);

  Future<HostResponse> publicFetch(
    HostRequest request, {
    Duration timeout = const Duration(seconds: 15),
    bool streamResponse = false,
  }) =>
      publicTransport(request, timeout: timeout, streamResponse: streamResponse);

  void close() => _ownedClient?.close();
}

class HostDbResult {
  const HostDbResult({required this.rows, required this.changes});
  final List<HostJson> rows;
  final int changes;
}

class HostStatement {
  HostStatement._(this._db, this._sql, [this._args = const []]);

  final HostDatabase _db;
  final String _sql;
  final List<Object?> _args;

  HostStatement bind(List<Object?> args) => HostStatement._(_db, _sql, args);

  Future<HostJson?> firstRow() async {
    final result = _db.raw.select(_sql, _args);
    if (result.isEmpty) return null;
    return Map<String, Object?>.of(result.first);
  }

  Future<HostDbResult> execute() async {
    _db.raw.execute(_sql, _args);
    return HostDbResult(rows: const [], changes: _db.raw.updatedRows);
  }

  Future<List<HostJson>> rows() async {
    final result = _db.raw.select(_sql, _args);
    return [for (final row in result) Map<String, Object?>.of(row)];
  }

  HostDbResult _runSync() {
    final upper = _sql.trimLeft().toUpperCase();
    if (upper.startsWith('SELECT') ||
        upper.startsWith('WITH') ||
        upper.contains(' RETURNING ')) {
      final result = _db.raw.select(_sql, _args);
      return HostDbResult(
        rows: [for (final row in result) Map<String, Object?>.of(row)],
        changes: _db.raw.updatedRows,
      );
    }
    _db.raw.execute(_sql, _args);
    return HostDbResult(rows: const [], changes: _db.raw.updatedRows);
  }
}

class HostDatabase {
  HostDatabase._(this.raw);

  factory HostDatabase.open(String path) {
    final file = File(path);
    file.parent.createSync(recursive: true);
    final db = sqlite3.open(path);
    db.execute(
      'PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA foreign_keys=ON;',
    );
    return HostDatabase._(db);
  }

  factory HostDatabase.memory() {
    final db = sqlite3.openInMemory();
    db.execute('PRAGMA foreign_keys=ON;');
    return HostDatabase._(db);
  }

  final Database raw;

  void executeScript(String sql) => raw.execute(sql);

  void applyMigrations(Directory directory) {
    raw.execute(
      'CREATE TABLE IF NOT EXISTS _migrations (name TEXT PRIMARY KEY)',
    );
    if (!directory.existsSync()) return;
    final pattern = RegExp(r'^\d+_\w+\.sql$');
    final files = directory
        .listSync()
        .whereType<File>()
        .where((f) => pattern.hasMatch(f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => a.uri.pathSegments.last.compareTo(b.uri.pathSegments.last));
    for (final file in files) {
      final name = file.uri.pathSegments.last;
      if (raw.select('SELECT 1 FROM _migrations WHERE name=?', [name]).isNotEmpty) {
        continue;
      }
      raw.execute('BEGIN IMMEDIATE');
      try {
        raw.execute(file.readAsStringSync());
        raw.execute('INSERT INTO _migrations(name) VALUES(?)', [name]);
        raw.execute('COMMIT');
      } catch (_) {
        raw.execute('ROLLBACK');
        rethrow;
      }
    }
  }

  HostStatement prepare(String sql) => HostStatement._(this, sql);

  Future<List<HostDbResult>> runBatch(List<HostStatement> statements) async {
    raw.execute('BEGIN IMMEDIATE');
    try {
      final results = [for (final s in statements) s._runSync()];
      raw.execute('COMMIT');
      return results;
    } catch (_) {
      raw.execute('ROLLBACK');
      rethrow;
    }
  }

  void close() => raw.dispose();
}

Future<HttpServer> serveHost(
  HostHandler handler, {
  String host = '0.0.0.0',
  required int port,
  void Function()? onClose,
}) async {
  final server = await HttpServer.bind(host, port);
  server.autoCompress = false;
  unawaited(() async {
    await for (final req in server) {
      unawaited(_handleIoRequest(req, handler));
    }
  }());
  if (onClose != null) {
    Future<void> shutdown() async {
      await server.close(force: true);
      onClose();
      exit(0);
    }

    ProcessSignal.sigterm.watch().listen((_) => unawaited(shutdown()));
    ProcessSignal.sigint.watch().listen((_) => unawaited(shutdown()));
  }
  return server;
}

Future<void> _handleIoRequest(HttpRequest req, HostHandler handler) async {
  try {
    final headers = HostHeaders();
    req.headers.forEach((name, values) {
      headers.set(name, values.join(', '));
    });
    final scheme = headers.get('x-forwarded-proto') ?? 'http';
    final hostHeader =
        headers.get('host') ??
        '${req.connectionInfo?.localPort ?? 80}';
    final rawUri = req.uri;
    final url = Uri.parse('$scheme://$hostHeader$rawUri');
    final hostReq = HostRequest(
      req.method,
      url,
      hostHeaders: headers,
      body: req,
    );
    final res = await handler(hostReq);
    req.response.statusCode = res.status;
    res.headers.entries.forEach((entry) {
      if (entry.key == 'transfer-encoding') return;
      req.response.headers.set(entry.key, entry.value);
    });
    for (final cookie in res.setCookies) {
      req.response.headers.add(HttpHeaders.setCookieHeader, cookie);
    }
    if (res.isStream) {
      req.response.bufferOutput = false;
      try {
        await req.response.addStream(res.body!);
      } finally {
        res.close();
      }
    } else if (res.syncBytes.isNotEmpty) {
      req.response.contentLength = res.syncBytes.length;
      req.response.add(res.syncBytes);
    }
    await req.response.close();
  } catch (error) {
    try {
      req.response.statusCode = 500;
      req.response.headers.contentType = ContentType.json;
      req.response.write(jsonEncode({'error': 'Internal server error.'}));
      await req.response.close();
    } catch (_) {}
  }
}
