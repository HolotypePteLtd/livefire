import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_publishing/livefire_publishing.dart';

@JS('Reflect.apply')
external JSAny? _apply(JSFunction fn, JSObject receiver, JSArray<JSAny?> args);

extension type ArchiveDatabase(JSObject _) implements JSObject {
  external void exec(String sql);
  external _Statement prepare(String sql);

  JSAny? query(String sql, String method, [List<JSAny?> args = const []]) =>
      prepare(sql).call(method, args);
}

extension type _Statement(JSObject value) implements JSObject {
  JSAny? call(String method, List<JSAny?> args) =>
      _apply(value.getProperty<JSFunction>(method.toJS), value, args.toJS);
}

@JSExport()
class ReleaseArchive {
  ReleaseArchive(this.db, this.limit) {
    db.exec(
      '''PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS releases(scope TEXT, key TEXT, manifest TEXT NOT NULL, files TEXT NOT NULL, expires INTEGER, PRIMARY KEY(scope,key));
      CREATE TABLE IF NOT EXISTS retained_files(scope TEXT, key TEXT, cid TEXT, bytes BLOB NOT NULL,
        PRIMARY KEY(scope,key,cid), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS replay(scope TEXT,key TEXT,match TEXT,sequence INTEGER,receipt TEXT,
        PRIMARY KEY(scope,key,match,sequence), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);
      CREATE TABLE IF NOT EXISTS retained_matches(scope TEXT,key TEXT,match TEXT,sequence INTEGER,status TEXT,
        PRIMARY KEY(scope,key,match), FOREIGN KEY(scope,key) REFERENCES releases ON DELETE CASCADE);''',
    );
  }

  final ArchiveDatabase db;
  final int limit;
  bool _writing = false;

  static const _ttl = Duration(days: 30);
  int get _now => DateTime.now().millisecondsSinceEpoch;
  int get _expiry => _now + _ttl.inMilliseconds;

  void _write(String sql, [List<JSAny?> args = const []]) =>
      db.query(sql, 'run', args);
  HostJson? _get(String sql, [List<JSAny?> args = const []]) =>
      jsObject(db.query(sql, 'get', args));

  void _transaction(void Function() update) {
    db.exec('BEGIN IMMEDIATE');
    try {
      update();
      db.exec('COMMIT');
    } catch (_) {
      db.exec('ROLLBACK');
      rethrow;
    }
  }

  void prune() => _write('DELETE FROM releases WHERE expires<=?', [_now.toJS]);

  HostJson? _release(String scope, String key) {
    prune();
    final row = _get(
      'SELECT manifest,files FROM releases WHERE scope=? AND key=?',
      [scope.toJS, key.toJS],
    );
    return row == null
        ? null
        : {
            'release': jsonDecode(row['manifest'] as String),
            'files': jsonDecode(row['files'] as String),
          };
  }

  JSObject? get(String scope, String key) =>
      _release(scope, key)?.jsify() as JSObject?;

  JSUint8Array? bytes(String scope, String key, String cid) {
    final row =
        db.query(
              'SELECT bytes FROM retained_files WHERE scope=? AND key=? AND cid=?',
              'get',
              [scope.toJS, key.toJS, cid.toJS],
            )
            as JSObject?;
    return row?.getProperty<JSUint8Array?>('bytes'.toJS);
  }

  JSPromise<JSAny?> save(
    String scope,
    String key,
    JSObject metadata,
    JSFunction load,
  ) => hostPromise(() async {
    final release = jsObject(metadata)!;
    if (hostObject(_release(scope, key)?['release'])?['cid'] == release['cid'])
      return null;
    if (_writing)
      throw StateError('Another release is being retained. Retry shortly.');
    _writing = true;
    try {
      final manifest = jsObject(await hostResult(load.callAsFunction()))!;
      if (manifest['cid'] != release['cid'])
        throw StateError('Release changed.');
      final files = (manifest['files'] as List).cast<Json>();
      final blobs = <String, JSUint8Array>{};
      var count = 0;
      for (final file in files) {
        final blob = object(file['blob']);
        final cid = object(blob['ref'])[r'$link'] as String;
        if (blobs.containsKey(cid)) continue;
        final size = blob['size'] as int;
        count += size;
        if (count > maxBuild)
          throw StateError('Release exceeds archive limit.');
        final raw =
            await hostResult(
                  load.callAsFunction(null, (file['path'] as String).toJS),
                )
                as JSUint8Array;
        final data = raw.toDart;
        if (data.length != size || fileCid(data) != cid)
          throw StateError('Release file unavailable.');
        blobs[cid] = raw;
      }
      _transaction(() {
        final stored =
            _get(
                  'SELECT coalesce(sum(length(bytes)),0) AS n FROM retained_files',
                )!['n']
                as int;
        if (stored + count > limit)
          throw StateError('Archive capacity reached.');
        _write('INSERT INTO releases VALUES(?,?,?,?,?)', [
          scope.toJS,
          key.toJS,
          jsonEncode(release).toJS,
          jsonEncode(files).toJS,
          _expiry.toJS,
        ]);
        final put = db.prepare('INSERT INTO retained_files VALUES(?,?,?,?)');
        for (final entry in blobs.entries) {
          put.call('run', [scope.toJS, key.toJS, entry.key.toJS, entry.value]);
        }
      });
      return null;
    } finally {
      _writing = false;
    }
  });

  // Keep the release past expiry if a ruling awaits confirmation or redelivery.
  void hold(String scope, String key, String request) {
    _write(
      "INSERT OR IGNORE INTO retained_matches VALUES(?,?,?,-1,'pending')",
      [scope.toJS, key.toJS, request.toJS],
    );
    _write('UPDATE releases SET expires=NULL WHERE scope=? AND key=?', [
      scope.toJS,
      key.toJS,
    ]);
  }

  JSAny? replay(String scope, String key, String match, int after) {
    final rows =
        db.query(
              'SELECT receipt FROM replay WHERE scope=? AND key=? AND match=? AND sequence>? ORDER BY sequence LIMIT 20',
              'all',
              [scope.toJS, key.toJS, match.toJS, after.toJS],
            )
            as JSArray<JSObject>;
    return [
      for (final row in rows.toDart)
        jsonDecode(jsObject(row)!['receipt'] as String),
    ].jsify();
  }

  void settle(
    String scope,
    String key,
    String request,
    JSObject? rawReceipt, [
    JSObject? record,
  ]) {
    final receipt = jsObject(rawReceipt);
    _transaction(() {
      if (record != null) {
        final match = (receipt!['match'] as String).split('/').last;
        _write('INSERT OR IGNORE INTO replay VALUES(?,?,?,?,?)', [
          scope.toJS,
          key.toJS,
          match.toJS,
          (receipt['sequence'] as int).toJS,
          stringify(record)!.toJS,
        ]);
      }
      if (receipt != null) {
        _write(
          'INSERT INTO retained_matches VALUES(?,?,?,?,?) ON CONFLICT(scope,key,match) DO UPDATE SET '
          'sequence=excluded.sequence,status=excluded.status WHERE excluded.sequence>retained_matches.sequence',
          [
            scope.toJS,
            key.toJS,
            (receipt['match'] as String).toJS,
            (receipt['sequence'] as int).toJS,
            (receipt['status'] as String).toJS,
          ],
        );
      }
      _write(
        "DELETE FROM retained_matches WHERE scope=? AND key=? AND match=? AND status='pending'",
        [scope.toJS, key.toJS, request.toJS],
      );
      if (_get(
            "SELECT 1 FROM retained_matches WHERE scope=? AND key=? AND status!='closed' LIMIT 1",
            [scope.toJS, key.toJS],
          ) ==
          null) {
        _write(
          'UPDATE releases SET expires=coalesce(expires,?) WHERE scope=? AND key=?',
          [_expiry.toJS, scope.toJS, key.toJS],
        );
      }
    });
  }

  void remove(String scope, String key) => _write(
    'DELETE FROM releases WHERE scope=? AND key=?',
    [scope.toJS, key.toJS],
  );
}
