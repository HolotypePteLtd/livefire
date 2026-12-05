import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

const _headers = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, PUT, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type',
  'Cache-Control': 'no-store',
  'Cross-Origin-Resource-Policy': 'cross-origin',
};
const _initial = {'version': 0, 'state': null};

extension type RoomStorage(JSObject _) implements JSObject {
  external JSAny? get(String key);
  external JSAny? put(String key, JSAny? value);
  external JSAny? transaction(JSFunction action);
}

web.Response _response(Object? value, [int status = 200]) =>
    jsonResponse(value, status, _headers);

Future<web.Response> roomRequest(
  web.Request request,
  RoomStorage storage,
) async {
  switch (request.method) {
    case 'OPTIONS':
      return web.Response(null, responseOptions(204, _headers));
    case 'GET':
      return _response(
        jsObject(await hostResult(storage.get('game'))) ?? _initial,
      );
    case 'PUT':
      break;
    default:
      return _response({'error': 'Use GET or PUT.'}, 405);
  }

  if (!(request.headers.get('content-type') ?? '').startsWith(
    'application/json',
  )) {
    return _response({'error': 'Expected JSON.'}, 415);
  }
  if (request.body == null) return _response({'error': 'Missing state.'}, 400);
  final HostJson? body;
  try {
    body = await readObject(request.body, 16 * 1024);
  } on BodyTooLarge {
    return _response({'error': 'Room state exceeds 16 KiB.'}, 413);
  } on FormatException {
    return _response({'error': 'Invalid JSON.'}, 400);
  }
  final version = body?['version'];
  if (version is! int ||
      version < 0 ||
      version > 9007199254740991 ||
      !body!.containsKey('state')) {
    return _response({'error': 'Expected version and state.'}, 400);
  }
  // Each room is scoped by its game and opaque invitation. Perform the
  // version check and put in the host's transaction.
  final result = await hostResult(
    storage.transaction(
      ((RoomStorage txn) => (() async {
        final current = jsObject(await hostResult(txn.get('game'))) ?? _initial;
        if (current['version'] != version) {
          return {'status': 409, 'value': current}.jsify();
        }
        final updated = {'version': version + 1, 'state': body!['state']};
        await hostResult(txn.put('game', updated.jsify()));
        return {'status': 200, 'value': updated}.jsify();
      })().toJS).toJS,
    ),
  );
  final reply = jsObject(result)!;
  return _response(reply['value'], reply['status'] as int);
}
