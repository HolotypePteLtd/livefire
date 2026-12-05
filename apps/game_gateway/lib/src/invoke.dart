import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:web/web.dart' as web;

final _id = RegExp(r'^[0-9a-f]{64}$');
final _flow = RegExp(r'^[A-Za-z0-9_-]{20,100}$');
final _publicKey = RegExp(r'^[a-zA-Z0-9_-]{43}$');
final _requestId = RegExp(r'^[a-zA-Z0-9_-]{16,80}$');

web.Response _reply(Object? value, [int status = 200, String? cookie]) =>
    jsonResponse(value, status, {
      'Cache-Control': 'no-store',
      'Set-Cookie': ?cookie,
    });
web.Response _fail(String message, int status) =>
    _reply({'error': message}, status);

bool _origin(String? raw) {
  final url = raw == null ? null : Uri.tryParse(raw);
  return url != null &&
      url.isScheme('https') &&
      url.host.isNotEmpty &&
      url.userInfo.isEmpty &&
      (url.path.isEmpty || url.path == '/') &&
      !url.hasQuery &&
      !url.hasFragment;
}

bool workerEnabled(HostEnv env) =>
    _origin(env.text('WORKER_EXECUTOR_URL')) &&
    _origin(env.text('WORKER_IDENTITY_ORIGIN')) &&
    (env.text('WORKER_EXECUTOR_TOKEN')?.length ?? 0) >= 32 &&
    (env.text('WORKER_SESSION_KEY')?.length ?? 0) >= 32;

bool roomWorkerEnabled(HostEnv env) =>
    workerEnabled(env) && _origin(env.text('WORKER_ROOM_URL'));

bool allowsGuest(Json worker) =>
    _callers(objectOrNull(worker['room'])).contains('guest') ||
    object(
      worker['operations'],
    ).values.any((op) => _callers(object(op)).contains('guest'));

Json? objectOrNull(Object? value) => value is Json ? value : null;
List _callers(Json? descriptor) => descriptor?['callers'] as List? ?? const [];
List _caps(Json descriptor) => descriptor['capabilities'] as List;

bool _trusted(web.Request request, {bool external = false}) =>
    request.method == 'POST' &&
    (external ||
        request.headers.get('Origin') == Uri.parse(request.url).origin) &&
    request.headers.get('Content-Type')?.split(';').first == 'application/json';

Future<Json> _body(web.Response response, int limit) async => object(
  jsonDecode(
    utf8.decode(await publicBytes(response.body, response.headers, limit)),
  ),
);

Future<web.Response> _fetch(
  Uri url, {
  Json? data,
  Map<String, String> headers = const {},
  web.AbortSignal? signal,
  int timeout = 5000,
}) => hostFetch(
  url.toString(),
  web.RequestInit(
    method: data == null ? 'GET' : 'POST',
    redirect: 'error',
    signal: signal ?? web.AbortSignal.timeout(timeout),
    headers:
        {
              ...headers,
              if (data != null) 'Content-Type': 'application/json',
            }.jsify()
            as web.HeadersInit,
    body: data == null ? null : jsonEncode(data).toJS,
  ),
).toDart;

Future<web.Response> _executor(
  HostEnv env,
  String path,
  Json data, {
  bool room = false,
  web.AbortSignal? signal,
  required int timeout,
}) => _fetch(
  Uri.parse(
    env.text(room ? 'WORKER_ROOM_URL' : 'WORKER_EXECUTOR_URL')!,
  ).resolve(path),
  data: data,
  headers: {'Authorization': "Bearer ${env.text('WORKER_EXECUTOR_TOKEN')}"},
  signal: signal,
  timeout: timeout,
);

Future<bool> validateRoomWorker(HostEnv env, Uint8List bytes) async {
  if (!roomWorkerEnabled(env)) return false;
  final result = await _executor(
    env,
    '/validate',
    {'module': base64Encode(bytes)},
    room: true,
    timeout: 5000,
  );
  await result.body?.cancel().toDart;
  return result.ok;
}

/// Room traffic uses its ticket without loading a listing or a repository.
Future<web.Response> roomTransport(
  web.Request request,
  HostEnv env,
  String action,
) async {
  if (!roomWorkerEnabled(env))
    return _fail('Room workers are unavailable.', 503);
  if (!_trusted(request)) return _fail('Use the trusted player shell.', 403);
  final HostJson? body;
  try {
    body = await readObject(request.body, 8192);
  } catch (_) {
    return _fail('Invalid room request.', 400);
  }
  final ticket = body?['ticket'];
  if (ticket is! String || !_id.hasMatch(ticket))
    return _fail('Invalid room ticket.', 400);
  try {
    final result = await _executor(
      env,
      '/$action',
      {
        'ticket': ticket,
        if (action == 'input' && body!.containsKey('input'))
          'input': body['input'],
      },
      room: true,
      signal: action == 'stream' ? request.signal : null,
      timeout: 5000,
    );
    if (action == 'stream' && result.ok) return result;
    return _reply(await _body(result, 8192), result.status);
  } catch (_) {
    return _fail('Room worker is unavailable.', 503);
  }
}

extension type _Archive(JSObject _) implements JSObject {
  external JSObject? get(String scope, String key);
  external void hold(String scope, String key, String request);
  external void settle(
    String scope,
    String key,
    String request,
    JSAny? receipt,
    JSAny? record,
  );
}

extension type WorkerInvocation(JSObject _) implements JSObject {
  external web.Request get request;
  external HostEnv get env;
  external String get route;
  external JSObject get release;
  external String get publisher;
  external String get scope;
  external String? get productionScope;
  external String? get releaseKey;
  external JSBoolean? get pinned;
  external _Archive? get archive;
  external JSFunction? get retain;
  external JSAny? actionRecord(JSAny? ref);
  external JSAny? membership(String owner, JSAny? match);
  external JSAny? wasm(String module);
}

class _SessionCookies {
  _SessionCookies(String secret, this.scope)
    : _mac = Hmac(sha256, utf8.encode(secret)),
      suffix = hashSecret(scope).substring(0, 24);
  final Hmac _mac;
  final String scope, suffix;
  String get session => '__Host-lf-player-$suffix';
  String get flow => '__Host-lf-login-$suffix';

  String _tag(String name, String payload) =>
      _mac.convert(utf8.encode(jsonEncode([scope, name, payload]))).toString();

  String issue(String name, Object? value, int ttl) {
    final expiry = DateTime.now().millisecondsSinceEpoch ~/ 1000 + ttl;
    final payload = base64Encode(utf8.encode(jsonEncode([value, expiry])));
    return '$name=$payload.${_tag(name, payload)}; Path=/; Secure; HttpOnly; SameSite=Strict; Max-Age=$ttl';
  }

  (Object?, int)? read(web.Request request, String name) {
    final cookie = (request.headers.get('Cookie') ?? '')
        .split(RegExp(r';\s*'))
        .where((part) => part.startsWith('$name='))
        .firstOrNull;
    if (cookie == null || cookie.length > 1200) return null;
    final parts = cookie.substring(name.length + 1).split('.');
    if (parts.length != 2 || !_id.hasMatch(parts[1])) return null;
    final expected = _tag(name, parts[0]), received = parts[1];
    var difference = 0;
    for (var i = 0; i < expected.length; i++) {
      difference |= expected.codeUnitAt(i) ^ received.codeUnitAt(i);
    }
    if (difference != 0) return null;
    final [value, expires] =
        jsonDecode(utf8.decode(base64Decode(parts[0]))) as List;
    if (value == null ||
        expires is! int ||
        expires * 1000 <= DateTime.now().millisecondsSinceEpoch)
      return null;
    return (value, expires);
  }
}

Future<web.Response> workerRoute(WorkerInvocation call) async {
  final env = call.env, request = call.request;
  if (!workerEnabled(env)) return _fail('Worker hosting is unavailable.', 503);
  if (!_trusted(request, external: call.route == 'deliver'))
    return _fail('Use the trusted player shell.', 403);
  final HostJson? input;
  try {
    input = await readObject(request.body, 24576);
  } catch (_) {
    return _fail('Invalid request.', 400);
  }
  final release = jsObject(call.release)!;
  if (input == null || input['release'] != release['cid']) {
    return _fail('The release changed. Reload the game.', 409);
  }
  return _Worker(call, release, input).run();
}

class _Worker {
  _Worker(this.call, this.release, this.body);

  final WorkerInvocation call;
  final Json release;
  Json body;

  HostEnv get _env => call.env;
  web.Request get _request => call.request;
  String get _route => call.route;
  String get _scope => call.scope;
  String get _cid => release['cid'] as String;
  String get _publisher => call.publisher;
  Json get _manifest => object(release['value']);
  Json get _worker => object(_manifest['worker']);
  Json get _operations => object(_worker['operations']);
  bool get _pinned => call.pinned?.toDart == true;
  String get _configScope =>
      body['production'] == true ? call.productionScope ?? _scope : _scope;
  late final _cookies = _SessionCookies(
    _env.text('WORKER_SESSION_KEY')!,
    '${Uri.parse(_request.url).origin}/$_scope/$_cid',
  );
  late final _session = _route == 'deliver'
      ? null
      : _cookies.read(_request, _cookies.session);
  late final _actor = objectOrNull(_session?.$1);
  String? get _did => _actor?['did'] as String?;
  bool get _guest => _actor?['guest'] == true;
  bool get _owner => !_guest && _did == _publisher;
  bool get _rules => hasRules(_worker);

  Future<String> _module([String? path]) async => base64Encode(
    (await hostResult(call.wasm(path ?? _worker['module'] as String))
            as JSUint8Array)
        .toDart,
  );

  Future<web.Response> _dispatch(String path, Json payload) async {
    final result = await _executor(_env, path, payload, timeout: 25000);
    return _reply(await _body(result, 96000), result.status);
  }

  web.Response _signed(String did, bool guest, [int ttl = 1800]) => _reply(
    {'did': did},
    200,
    _cookies.issue(_cookies.session, {'did': did, 'guest': guest}, ttl),
  );

  bool _listed(
    List callers,
    String did,
    bool guest, {
    bool allowPublisher = true,
  }) =>
      callers.contains(did) ||
      callers.contains(guest ? 'guest' : 'player') ||
      allowPublisher && did == _publisher && callers.contains('publisher');

  Future<web.Response> run() async {
    switch (_route) {
      case 'room-join':
        return _join();
      case 'session':
        return _reply({'did': _did});
      case 'logout':
        return _reply(
          {'ok': true},
          200,
          _cookies.issue(_cookies.session, null, 0),
        );
      case 'login':
      case 'poll':
        return _login();
      case 'device':
        return _device();
      case 'guest':
        return _guestSession();
      case 'retain':
        final retain = call.retain;
        if (!_owner ||
            retain == null ||
            _pinned ||
            call.productionScope == null && !_scope.startsWith('g/')) {
          return _fail('Publisher approval required.', 403);
        }
        final url =
            await hostResult(
                  retain.callAsFunction(
                    null,
                    (call.productionScope ?? _scope).toJS,
                  ),
                )
                as JSString;
        return _reply({
          'result': {'url': url.toDart},
        });
      case 'authority':
        final collections = releaseCollections(_worker);
        if ((!_rules && collections.isEmpty) || _pinned || !_owner) {
          return _fail('Publisher approval required.', 403);
        }
        return _dispatch('/authority', {
          'release': _cid,
          'collections': collections,
          'rules': _rules,
          if (_rules && body['revoke'] != true)
            'module': await _module(_worker['rules'] as String?),
          'revoke': body['revoke'] == true,
          'scope': _configScope,
        });
      case 'match':
        return _rules
            ? _dispatch('/match', {'scope': _scope, 'match': body['match']})
            : _fail('No referee declared.', 404);
      case 'status':
      case 'cancel':
      case 'resume':
        final id = body['jobId'];
        if (_did == null) return _fail('Sign in to manage jobs.', 401);
        if (id is! String || !_id.hasMatch(id))
          return _fail('Invalid job ID.', 400);
        return _dispatch('/$_route', {
          'scope': _scope,
          'actor': _did,
          'jobId': id,
          if (body.containsKey('step')) 'step': body['step'],
        });
      case 'binding':
      case 'profiles':
        return _binding();
      default:
        return _operation();
    }
  }

  Future<web.Response> _join() async {
    final room = objectOrNull(_worker['room']);
    if (room == null || !roomWorkerEnabled(_env))
      return _fail('Room workers are unavailable.', 503);
    final owner = _did;
    if (owner == null)
      return _fail('Sign in from Player account to join.', 401);
    final callers = _callers(room);
    if (!_listed(callers, owner, _guest, allowPublisher: !_guest)) {
      return _fail('This account cannot join this room.', 403);
    }
    final id = body['room'];
    if (id is! String || !_id.hasMatch(id))
      return _fail('Invalid room invitation.', 400);
    final module = await _module();
    final now = DateTime.now().millisecondsSinceEpoch;
    final ttl = min(1800, (_session!.$2 * 1000 - now) ~/ 1000);
    if (ttl < 1) return _fail('Sign in again to join.', 401);
    final result = await _executor(
      _env,
      '/join',
      {
        'publisher': _publisher,
        'scope': _scope,
        'release': _cid,
        'room': id,
        'actor': owner,
        'lifetime': ttl,
        'capacity': room['capacity'],
        'tickHz': room['tickHz'],
        'module': module,
      },
      room: true,
      timeout: 10000,
    );
    final payload = await _body(result, 8192);
    return _reply(result.ok ? {'result': payload} : payload, result.status);
  }

  Uri _identity(String path) =>
      Uri.parse(_env.text('WORKER_IDENTITY_ORIGIN')!).resolve(path);

  Future<web.Response> _login() async {
    final start = _route == 'login';
    final String name, value;
    if (start) {
      final handle = body['handle'];
      if (handle is! String || handle.isEmpty || handle.length > 253)
        return _fail('Enter your AT Protocol handle.', 400);
      name = 'handle';
      value = handle;
    } else {
      final flow = _cookies.read(_request, _cookies.flow)?.$1;
      if (flow is! String || flow.isEmpty) return _fail('Sign in again.', 401);
      name = 'flow';
      value = flow;
    }
    final reply = await _fetch(
      _identity(
        start ? '/auth/player/start' : '/auth/result',
      ).replace(queryParameters: {name: value}),
      timeout: 12000,
    );
    if (!reply.ok) return _fail('Sign-in could not be completed.', 400);
    if (reply.status == 202) return _reply({'pending': true}, 202);
    final data = await _body(reply, 8192);
    if (start) {
      final authorization = data['authorizationUrl'], flow = data['flow'];
      if (flow is! String ||
          !_flow.hasMatch(flow) ||
          authorization is! String ||
          Uri.tryParse(authorization)?.isScheme('https') != true) {
        return _fail('Invalid authorization response.', 502);
      }
      return _reply(
        {'authorizationUrl': authorization},
        200,
        _cookies.issue(_cookies.flow, flow, 600),
      );
    }
    final did = data['did'];
    if (data['purpose'] != 'player' ||
        data['status'] != 'ok' ||
        !validDid(did)) {
      return _fail('Identity was not verified.', 401);
    }
    final signed = _signed(did as String, false);
    signed.headers.append('Set-Cookie', _cookies.issue(_cookies.flow, null, 0));
    return signed;
  }

  Future<web.Response> _device() async {
    if (!allowsGuest(_worker))
      return _fail('This release does not offer guest access.', 403);
    final key = objectOrNull(body['publicKey']);
    if (key?['kty'] != 'EC' ||
        key?['crv'] != 'P-256' ||
        ['x', 'y'].any(
          (name) =>
              key?[name] is! String ||
              !_publicKey.hasMatch(key![name] as String),
        )) {
      return _fail('Invalid guest key.', 400);
    }
    final result = await _fetch(
      _identity('/ident/device-account'),
      timeout: 20000,
      data: {
        'rotationPubJwk': {
          for (final name in ['kty', 'crv', 'x', 'y']) name: key![name],
        },
        if (body['assertion'] is String &&
            (body['assertion'] as String).isNotEmpty) ...{
          'nonce': body['nonce'],
          'assertion': body['assertion'],
        },
      },
    );
    final data = await _body(result, 20000);
    final did = data['did'], nonce = data['nonce'], session = data['session'];
    if (objectOrNull(data['error'])?['code'] == 'recovery_required' &&
        validDid(did) &&
        nonce is String) {
      return _reply({
        'challenge': {'did': did, 'nonce': nonce},
      });
    }
    if (!result.ok ||
        !validDid(did) ||
        session is! String ||
        !session.startsWith('gs_')) {
      return _fail(
        'Guest sign-in unavailable.',
        result.status == 429 ? 429 : 401,
      );
    }
    return _signed(did as String, true);
  }

  Future<web.Response> _guestSession() async {
    if (!allowsGuest(_worker))
      return _fail('This release does not offer guest access.', 403);
    final token = body['session'];
    if (token is! String || !token.startsWith('gs_') || token.length > 2048) {
      return _fail('Invalid guest session.', 401);
    }
    final result = await _fetch(
      _identity('/auth/player/guest'),
      headers: {'Authorization': 'Bearer $token'},
      timeout: 6000,
    );
    if (!result.ok) return _fail('Guest session expired.', 401);
    final data = await _body(result, 2048);
    final did = data['did'],
        expires = data['expires'],
        now = DateTime.now().millisecondsSinceEpoch;
    if (!validDid(did) ||
        expires is! int ||
        expires > 9007199254740991 ||
        expires <= now) {
      return _fail('Guest identity unavailable.', 401);
    }
    if (_actor != null && (!_guest || _did != did)) {
      return _fail(
        'Sign out in the player panel before switching accounts.',
        409,
      );
    }
    return _signed(did as String, true, min(1800, (expires - now) ~/ 1000));
  }

  Future<web.Response> _binding() async {
    if (!_owner) return _fail('Publisher sign-in required.', 403);
    if (_pinned)
      return _fail('Configure credentials on the current release.', 403);
    final bindings = {
      for (final policy in _operations.values)
        for (final cap in _caps(object(policy)).cast<String>())
          if (cap.startsWith('provider:')) cap.substring(9),
    };
    if (_route == 'profiles') {
      final reply = await _dispatch('/profiles', {
        'scope': _configScope,
        'release': _cid,
      });
      if (!reply.ok) return reply;
      final config = await _body(reply, 96000);
      final enabled = config['enabled'] as List? ?? const [];
      return _reply({
        'profiles': ?config['profiles'],
        'bindings': bindings.toList(),
        'enabled': enabled,
        'missing': bindings.where((name) => !enabled.contains(name)).toList(),
      });
    }
    final binding = body['binding'];
    if (binding is! String || !bindings.contains(binding)) {
      return _fail('This release does not declare that binding.', 400);
    }
    return _dispatch('/binding', {
      'scope': _configScope,
      'allApproved': body['allApproved'] == true,
      'release': _cid,
      'binding': binding,
      for (final key in ['profile', 'secret'])
        if (body.containsKey(key)) key: body[key],
    });
  }

  Future<web.Response> _operation() async {
    final ruling = ['deliver', 'create', 'transition'].contains(_route);
    Json? action;
    String? did = _did, kind;
    if (ruling) {
      if (!_rules) return _fail('No referee declared.', 404);
      final verified = jsObject(
        await hostResult(
          call.actionRecord((body['action'] as Object?).jsify()),
        ),
      );
      if (verified == null || _route != 'deliver' && did != verified['actor']) {
        return _fail('A verified player or service action is required.', 403);
      }
      action = object(verified['row']);
      final value = object(action['value']);
      kind = value['kind'] as String?;
      if (!['create', 'transition'].contains(kind) ||
          _route != 'deliver' && _route != kind ||
          value['scope'] != _scope ||
          value['release'] != _cid ||
          kind == 'create' && _pinned) {
        return _fail('Action does not target this release and operation.', 409);
      }
      did = verified['actor'] as String;
      body = {
        ...body,
        'operation': value['operation'],
        'input': {'match': value['match']},
        'requestId': value['requestId'],
      };
    }
    final name = body['operation'];
    if ((!ruling && !['invoke', 'jobs'].contains(_route)) ||
        name is! String ||
        !validOperationName(name) ||
        !_operations.containsKey(name)) {
      return _fail('Unknown worker operation.', 404);
    }
    final policy = object(_operations[name]);
    final callers = _callers(policy);
    final caps = _caps(policy).cast<String>();
    if (ruling != caps.any((cap) => cap.startsWith('match.')) ||
        ruling && !caps.contains('match.$kind')) {
      return _fail('Operation profile mismatch.', 403);
    }
    if (_route == 'deliver' && !callers.contains(did)) {
      return _fail('This service DID has no delivery grant.', 403);
    }
    var allowed =
        callers.contains('public') ||
        did != null && _listed(callers, did, _guest);
    if (!allowed && did != null && callers.contains('participant')) {
      final match = objectOrNull(body['input'])?['match'] as Object?;
      final result = await hostResult(call.membership(did, match.jsify()));
      allowed = (result as JSBoolean).toDart;
    }
    if (!allowed)
      return did == null
          ? _fail('Sign in to run this operation.', 401)
          : _fail('This account cannot run this operation.', 403);
    final request = body['requestId'];
    if (request is! String ||
        !_requestId.hasMatch(request) ||
        !body.containsKey('input')) {
      return _fail('A request ID and input are required.', 400);
    }
    if (_route == 'jobs' && did == null)
      return _fail('Sign in to start a durable job.', 401);
    final module =
        (ruling ? _worker['rules'] as String? : null) ??
        _worker['module'] as String;
    final bytes = await _module(module);
    final archive = call.archive, key = call.releaseKey;
    final retained =
        ruling &&
        archive != null &&
        key != null &&
        archive.get(_scope, key) != null;
    if (retained) archive.hold(_scope, key, action!['cid'] as String);
    final reply = await _dispatch(ruling ? '/ruling' : '/$_route', {
      if (ruling) ...{
        'action': action,
        'build': release['uri'],
        'moduleCid': (_manifest['files'] as List).firstWhere(
          (f) => f['path'] == module,
        )['blob']['ref'][r'$link'],
      },
      'scope': _scope,
      'release': _cid,
      'actor': did,
      'operation': name,
      'requestId': request,
      'input': body['input'],
      'capabilities': caps,
      'module': bytes,
    });
    if (retained &&
        (reply.ok || [400, 403, 409, 422, 429].contains(reply.status))) {
      final record = objectOrNull(
        (await _body(reply.clone(), 96000))['result'],
      );
      archive.settle(
        _scope,
        key,
        action!['cid'] as String,
        (record?['value'] as Object?).jsify(),
        record.jsify(),
      );
    }
    return reply;
  }
}
