import 'dart:convert';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:sqlite3/sqlite3.dart';

const _headers = {
  'access-control-allow-origin': '*',
  'access-control-allow-methods': 'GET, PUT, OPTIONS',
  'access-control-allow-headers': 'Content-Type',
  'cache-control': 'no-store',
  'cross-origin-resource-policy': 'cross-origin',
};
const _initial = <String, Object?>{'version': 0, 'state': null};

HostResponse _response(Object? value, [int status = 200]) =>
    jsonResponse(value, status, _headers);

class RoomStore {
  RoomStore(this.db) {
    db.execute(
      'CREATE TABLE IF NOT EXISTS rooms(id TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
  }

  final Database db;

  HostJson get(String id) {
    final rows = db.select('SELECT value FROM rooms WHERE id=?', [id]);
    if (rows.isEmpty) return _initial;
    return hostObject(jsonDecode(rows.first['value'] as String)) ?? _initial;
  }

  ({int status, HostJson value}) compareAndSwap(
    String id,
    int version,
    Object? state,
  ) {
    db.execute('BEGIN IMMEDIATE');
    try {
      final current = get(id);
      if (current['version'] != version) {
        db.execute('COMMIT');
        return (status: 409, value: current);
      }
      final updated = <String, Object?>{
        'version': version + 1,
        'state': state,
      };
      db.execute('INSERT OR REPLACE INTO rooms(id, value) VALUES(?, ?)', [
        id,
        jsonEncode(updated),
      ]);
      db.execute('COMMIT');
      return (status: 200, value: updated);
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }
}

Future<HostResponse> roomRequest(
  HostRequest request,
  RoomStore store,
  String roomId,
) async {
  switch (request.method) {
    case 'OPTIONS':
      return HostResponse(204, headers: _headers);
    case 'GET':
      return _response(store.get(roomId));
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
  final reply = store.compareAndSwap(roomId, version, body['state']);
  return _response(reply.value, reply.status);
}
