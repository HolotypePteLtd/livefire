import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'src/authority.dart';
import 'src/common.dart';
import 'src/jobs.dart';
import 'src/referee.dart';
import 'src/rooms.dart';
import 'src/runtime_state.dart';
import 'src/wasm_host.dart';

const _operations = {
  '/invoke',
  '/jobs',
  '/status',
  '/cancel',
  '/resume',
  '/authority',
  '/match',
  '/ruling',
  '/binding',
  '/profiles',
};
const _roomOperations = {'/validate', '/join', '/input', '/stream', '/leave'};
const _jobStatuses = {
  'queued',
  'running',
  'paused',
  'failed',
  'complete',
  'cancelled',
  'uncertain',
};
final _scope = RegExp(r'^[gb]/did:[a-zA-Z0-9:._%\-]+/[a-z0-9/]+$');

class WorkerRuntime {
  WorkerRuntime(Map<String, String> env, {HttpClient? client})
    : state = RuntimeState(env, client: client) {
    hosts = JobHosts(state.binary);
    final authorities = Authorities(state);
    jobs = Jobs(state, hosts, authorities);
    referee = Referee(state, authorities, hosts);
    rooms = Rooms(WasmHost(state.binary));
  }

  final RuntimeState state;
  late final JobHosts hosts;
  late final Jobs jobs;
  late final Referee referee;
  late final Rooms rooms;
  final _pending = <Future<void>>{};
  HttpServer? _executorServer, _roomServer;
  Future<void>? _queue;
  var _stopping = false;

  Future<({int executor, int rooms})> start(
    InternetAddress address,
    int executorPort,
    int roomPort,
  ) async {
    final executor = await HttpServer.bind(address, executorPort);
    _executorServer = executor;
    try {
      _roomServer = await HttpServer.bind(address, roomPort);
    } catch (_) {
      await executor.close();
      rethrow;
    }
    executor.listen((request) => _serve(request, _executor));
    _roomServer!.listen((request) => _serve(request, _room));
    _queue = _consume();
    return (executor: executor.port, rooms: _roomServer!.port);
  }

  void _serve(HttpRequest request, Future<void> Function(HttpRequest) handler) {
    final future = handler(request);
    _pending.add(future);
    unawaited(
      future.whenComplete(() => _pending.remove(future)).catchError((
        Object error,
        StackTrace stack,
      ) {
        stderr.writeln('Worker HTTP response failed');
      }),
    );
  }

  Future<void> _consume() async {
    while (!_stopping) {
      bool found = false;
      try {
        found = await jobs.executeOne();
      } catch (_) {
        stderr.writeln('Worker job consumer could not complete a step');
      }
      if (!found && !_stopping)
        await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Future<void> _executor(HttpRequest request) async {
    final watch = Stopwatch()..start();
    final path = request.uri.path;
    final operator = path.startsWith('/operator/');
    var measured = false;
    var status = 200;
    Json response;
    try {
      if (operator) {
        response = _operator(request, path);
      } else {
        _checkAuth(request);
        if (request.method != 'POST' || !_operations.contains(path)) {
          throw const Refused(404, 'Unknown operation.');
        }
        measured = true;
        final body = await _body(request, 800000);
        response = switch (path) {
          '/profiles' => jobs.profiles(body),
          '/binding' => jobs.configure(body),
          '/authority' ||
          '/match' ||
          '/ruling' => await referee.handle(path, body),
          '/jobs' => {
            'result': {'jobId': jobs.accept(body, asynchronous: true)},
          },
          '/status' || '/cancel' || '/resume' => {
            'result': jobs.owned(
              body,
              cancel: path == '/cancel',
              resume: path == '/resume',
            ),
          },
          _ => await jobs.invoke(body),
        };
      }
    } on Refused catch (error) {
      (status, response) = (
        error.status,
        {'error': error.message, ...error.detail},
      );
    } on FormatException {
      (status, response) = (
        400,
        {
          'error': operator
              ? 'Invalid operator request.'
              : 'Invalid executor input.',
        },
      );
    } catch (_) {
      (status, response) = (
        503,
        {
          'error': operator
              ? 'Operator diagnostics unavailable.'
              : 'Executor unavailable.',
        },
      );
    }
    if (measured) state.observe(path, status, watch);
    await _json(request.response, status, response);
  }

  Json _operator(HttpRequest request, String path) {
    final token = state.env['WORKER_OPERATOR_TOKEN'];
    if (token == state.env['WORKER_EXECUTOR_TOKEN'] ||
        !authorized(
          token,
          request.headers.value(HttpHeaders.authorizationHeader) ?? '',
        )) {
      throw const Refused(401, 'Unauthorized.');
    }
    if (request.method != 'GET')
      throw const Refused(405, 'Use GET for operator diagnostics.');
    if (path == '/operator/health') {
      state.one("SELECT count(*) FROM jobs WHERE status='queued'");
      return {'database': 'ready'};
    }
    if (path != '/operator/jobs')
      throw const Refused(404, 'Unknown operator command.');
    final params = request.uri.queryParametersAll;
    if (params.entries.any(
      (entry) =>
          !{'scope', 'status'}.contains(entry.key) || entry.value.length != 1,
    )) {
      throw const Refused(400, 'Invalid job filters.');
    }
    final scope = params['scope']?.single, status = params['status']?.single;
    if (scope != null && (!_scope.hasMatch(scope) || scope.length > 320)) {
      throw const Refused(400, 'Supply a Livefire game scope.');
    }
    if (status != null && !_jobStatuses.contains(status))
      throw const Refused(400, 'Invalid job status.');
    final conditions = [
      if (scope != null) 'scope=?',
      if (status != null) 'status=?',
    ];
    final where = conditions.isEmpty
        ? ''
        : ' WHERE ${conditions.join(' AND ')}';
    final rows = state.db.select(
      'SELECT id,scope,release,status,step,created FROM jobs$where ORDER BY created DESC, id DESC LIMIT 101',
      [if (scope != null) scope, if (status != null) status],
    );
    return {
      'jobs': [for (final row in rows.take(100)) Map<String, Object?>.of(row)],
      'truncated': rows.length > 100,
    };
  }

  Future<void> _room(HttpRequest request) async {
    final path = request.uri.path;
    var status = 200;
    Json response;
    try {
      _checkAuth(request);
      if (request.method != 'POST' || !_roomOperations.contains(path)) {
        throw const Refused(404, 'Unknown room operation.');
      }
      final body = await _body(
        request,
        {'/validate', '/join'}.contains(path) ? 710000 : 8192,
        room: true,
      );
      if (path == '/stream') {
        final stream = await rooms.stream(roomTicket(body));
        return _stream(request.response, stream);
      }
      response = switch (path) {
        '/validate' => await rooms.validate(body),
        '/join' => await rooms.join(body),
        '/input' => await rooms.input(roomTicket(body), field(body, 'input')),
        _ => await rooms.leave(roomTicket(body)),
      };
    } on Refused catch (error) {
      (status, response) = (error.status, {'error': error.message});
    } on FormatException {
      (status, response) = (400, {'error': 'Invalid room request.'});
    } catch (_) {
      (status, response) = (503, {'error': 'Room runtime unavailable.'});
    }
    await _json(request.response, status, response);
  }

  void _checkAuth(HttpRequest request) {
    if (!authorized(
      state.env['WORKER_EXECUTOR_TOKEN'],
      request.headers.value(HttpHeaders.authorizationHeader) ?? '',
    )) {
      throw const Refused(401, 'Unauthorized.');
    }
  }

  Future<void> close() async {
    if (_stopping) return;
    _stopping = true;
    await Future.wait([
      if (_executorServer case final server?) server.close(force: true),
      if (_roomServer case final server?) server.close(force: true),
    ]);
    await rooms.close();
    await _queue;
    await Future.wait(
      _pending.map(
        (request) => request.catchError((Object _, StackTrace _) {}),
      ),
    );
    await hosts.close();
    state.close();
  }
}

Future<Json> _body(
  HttpRequest request,
  int maximum, {
  bool room = false,
}) async {
  final length = request.contentLength;
  final message = room ? 'Invalid room request size.' : 'Invalid request size.';
  if (length == 0 || length > maximum) throw Refused(413, message);
  final bytes = <int>[];
  try {
    await for (final chunk in request.timeout(const Duration(seconds: 8))) {
      if (bytes.length + chunk.length > maximum) throw Refused(413, message);
      bytes.addAll(chunk);
    }
  } on TimeoutException {
    throw const Refused(408, 'Request timed out.');
  }
  if (bytes.isEmpty) throw Refused(413, message);
  return object(jsonDecode(utf8.decode(bytes)));
}

Future<void> _json(HttpResponse response, int status, Json body) async {
  response.statusCode = status;
  response.headers.contentType = ContentType.json;
  response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
  response.add(encode(body));
  await response.close();
}

Future<void> _stream(HttpResponse response, Stream<List<int>> stream) async {
  response.statusCode = 200;
  response.headers.contentType = ContentType('application', 'x-ndjson');
  response.headers.set(
    HttpHeaders.cacheControlHeader,
    'no-store, no-transform',
  );
  response.headers.set('X-Accel-Buffering', 'no');
  response.bufferOutput = false;
  await response.flush();
  try {
    await response.addStream(stream);
  } finally {
    await response.close();
  }
}
