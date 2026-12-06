import 'dart:convert';
import 'dart:typed_data';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:sqlite3/sqlite3.dart';

typedef ArchiveLoader = Future<Object> Function([String? path]);

class ReleaseArchive {
  ReleaseArchive(this.db, [this.limit = 1024 * 1024 * 1024]) {
    db.execute(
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

  final Database db;
  final int limit;
  bool _writing = false;

  static const _ttl = Duration(days: 30);
  int get _now => DateTime.now().millisecondsSinceEpoch;
  int get _expiry => _now + _ttl.inMilliseconds;

  HostJson? _get(String sql, [List<Object?> args = const []]) {
    final rows = db.select(sql, args);
    return rows.isEmpty ? null : Map<String, Object?>.of(rows.first);
  }

  void _transaction(void Function() update) {
    db.execute('BEGIN IMMEDIATE');
    try {
      update();
      db.execute('COMMIT');
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  }

  void prune() => db.execute('DELETE FROM releases WHERE expires<=?', [_now]);

  HostJson? get(String scope, String key) {
    prune();
    final row = _get(
      'SELECT manifest,files FROM releases WHERE scope=? AND key=?',
      [scope, key],
    );
    return row == null
        ? null
        : {
            'release': jsonDecode(row['manifest'] as String),
            'files': jsonDecode(row['files'] as String),
          };
  }

  Uint8List? bytes(String scope, String key, String cid) {
    final row = _get(
      'SELECT bytes FROM retained_files WHERE scope=? AND key=? AND cid=?',
      [scope, key, cid],
    );
    final raw = row?['bytes'];
    return raw is Uint8List ? raw : (raw is List<int> ? Uint8List.fromList(raw) : null);
  }

  Future<void> save(
    String scope,
    String key,
    HostJson release,
    ArchiveLoader load,
  ) async {
    if (hostObject(get(scope, key)?['release'])?['cid'] == release['cid']) {
      return;
    }
    if (_writing) {
      throw StateError('Another release is being retained. Retry shortly.');
    }
    _writing = true;
    try {
      final manifest = hostObject(await load())!;
      if (manifest['cid'] != release['cid']) {
        throw StateError('Release changed.');
      }
      final files = (manifest['files'] as List).cast<Json>();
      final blobs = <String, Uint8List>{};
      var count = 0;
      for (final file in files) {
        final blob = object(file['blob']);
        final cid = object(blob['ref'])[r'$link'] as String;
        if (blobs.containsKey(cid)) continue;
        final size = blob['size'] as int;
        count += size;
        if (count > maxBuild) {
          throw StateError('Release exceeds archive limit.');
        }
        final data = await load(file['path'] as String) as Uint8List;
        if (data.length != size || fileCid(data) != cid) {
          throw StateError('Release file unavailable.');
        }
        blobs[cid] = data;
      }
      _transaction(() {
        final stored =
            _get(
                  'SELECT coalesce(sum(length(bytes)),0) AS n FROM retained_files',
                )!['n']
                as int;
        if (stored + count > limit) {
          throw StateError('Archive capacity reached.');
        }
        db.execute('INSERT INTO releases VALUES(?,?,?,?,?)', [
          scope,
          key,
          jsonEncode(release),
          jsonEncode(files),
          _expiry,
        ]);
        final put = db.prepare('INSERT INTO retained_files VALUES(?,?,?,?)');
        try {
          for (final entry in blobs.entries) {
            put.execute([scope, key, entry.key, entry.value]);
          }
        } finally {
          put.dispose();
        }
      });
    } finally {
      _writing = false;
    }
  }

  // Keep the release past expiry if a ruling awaits confirmation or redelivery.
  void hold(String scope, String key, String request) {
    db.execute(
      "INSERT OR IGNORE INTO retained_matches VALUES(?,?,?,-1,'pending')",
      [scope, key, request],
    );
    db.execute('UPDATE releases SET expires=NULL WHERE scope=? AND key=?', [
      scope,
      key,
    ]);
  }

  List<HostJson> replay(String scope, String key, String match, int after) {
    final rows = db.select(
      'SELECT receipt FROM replay WHERE scope=? AND key=? AND match=? AND sequence>? ORDER BY sequence LIMIT 20',
      [scope, key, match, after],
    );
    return [
      for (final row in rows)
        hostObject(jsonDecode(row['receipt'] as String))!,
    ];
  }

  void settle(
    String scope,
    String key,
    String request,
    HostJson? receipt, [
    HostJson? record,
  ]) {
    _transaction(() {
      if (record != null) {
        final match = (receipt!['match'] as String).split('/').last;
        db.execute('INSERT OR IGNORE INTO replay VALUES(?,?,?,?,?)', [
          scope,
          key,
          match,
          receipt['sequence'] as int,
          jsonEncode(record),
        ]);
      }
      if (receipt != null) {
        db.execute(
          'INSERT INTO retained_matches VALUES(?,?,?,?,?) ON CONFLICT(scope,key,match) DO UPDATE SET '
          'sequence=excluded.sequence,status=excluded.status WHERE excluded.sequence>retained_matches.sequence',
          [
            scope,
            key,
            receipt['match'] as String,
            receipt['sequence'] as int,
            receipt['status'] as String,
          ],
        );
      }
      db.execute(
        "DELETE FROM retained_matches WHERE scope=? AND key=? AND match=? AND status='pending'",
        [scope, key, request],
      );
      if (_get(
            "SELECT 1 FROM retained_matches WHERE scope=? AND key=? AND status!='closed' LIMIT 1",
            [scope, key],
          ) ==
          null) {
        db.execute(
          'UPDATE releases SET expires=coalesce(expires,?) WHERE scope=? AND key=?',
          [_expiry, scope, key],
        );
      }
    });
  }

  void remove(String scope, String key) => db.execute(
    'DELETE FROM releases WHERE scope=? AND key=?',
    [scope, key],
  );
}
