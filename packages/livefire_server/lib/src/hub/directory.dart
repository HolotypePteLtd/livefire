/// The games hub's directory index: what the node keeps about the catalog
/// records it has seen on the firehose, and the one activity feed.
///
/// Nothing here is the catalog — the records are, in the developers'
/// repositories. The index mirrors each `dev.livefire.game.catalog`
/// record (so the hub page can list games without resolving every DID),
/// keeps a tombstone when a record is deleted (the game disappears from
/// listings; a re-publish at the same key revives it in place), and turns
/// catalog changes, `dev.livefire.game.activity` envelopes into one chronological activity list.
library;

import 'dart:convert';

import 'package:atproto/firehose.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:sqlite3/sqlite3.dart';

import '../room_supervisor.dart';

/// `at://<did>/dev.livefire.game.catalog/<tid>`.
final catalogUriPattern = RegExp(
  r'^at://did:[a-z]+:[A-Za-z0-9.%:_-]+/dev\.livefire\.game\.catalog/'
  r'[234567abcdefghijklmnopqrstuvwxyz]{13}$',
);

/// One listed game, as the API and the hub page shape it.
final class DirectoryGame {
  const DirectoryGame({
    required this.did,
    required this.rkey,
    required this.uri,
    required this.cid,
    required this.record,
    required this.iconCid,
    required this.source,
    required this.indexedAt,
  });

  final String did, rkey, uri, cid;
  final Map<String, dynamic> record;
  final String? iconCid;

  String get name => record['name'] as String? ?? '';

  /// The PDS the record was seen on (its blobs are fetched there).
  final String source;
  final DateTime indexedAt;

  Map<String, dynamic> toJson({int playingNow = 0}) => {
    'did': did,
    'rkey': rkey,
    'uri': uri,
    'cid': cid,
    'record': record,
    'name': record['name'],
    'iconUrl': ?_blobUrl(iconCid),
    'screenshots': [
      for (final shot in record['screenshots'] as List? ?? const [])
        if (shot is Map && shot['ref'] is Map)
          _blobUrl((shot['ref'] as Map)[r'$link'] as String?),
    ],
    'playingNow': playingNow,
    'indexedAt': indexedAt.toUtc().toIso8601String(),
  };

  String? _blobUrl(String? cid) => cid == null
      ? null
      : '$source/xrpc/com.atproto.sync.getBlob?did=${Uri.encodeComponent(did)}&cid=$cid';
}

final class GameDirectory implements CursorStore {
  GameDirectory(this.db, {this.source = '', DateTime Function()? now})
    : _now = now ?? DateTime.now {
    db.execute('''
      CREATE TABLE IF NOT EXISTS hub_games (
        seq         INTEGER PRIMARY KEY AUTOINCREMENT,
        did         TEXT NOT NULL,
        rkey        TEXT NOT NULL,
        uri         TEXT NOT NULL,
        cid         TEXT,
        record      TEXT,
        tags        TEXT NOT NULL DEFAULT '[]',
        icon_cid    TEXT,
        source      TEXT NOT NULL,
        updated_at  TEXT,
        indexed_at  TEXT NOT NULL,
        gone        INTEGER NOT NULL DEFAULT 0,
        UNIQUE (did, rkey)
      );
      CREATE INDEX IF NOT EXISTS hub_games_listed ON hub_games (gone, seq);
      CREATE TABLE IF NOT EXISTS hub_game_tags (
        did    TEXT NOT NULL,
        rkey   TEXT NOT NULL,
        tag    TEXT NOT NULL,
        PRIMARY KEY (did, rkey, tag)
      );
      CREATE INDEX IF NOT EXISTS hub_game_tags_tag ON hub_game_tags (tag);
      CREATE TABLE IF NOT EXISTS hub_activity (
        seq         INTEGER PRIMARY KEY AUTOINCREMENT,
        at          TEXT NOT NULL,
        kind        TEXT NOT NULL,
        title       TEXT NOT NULL,
        detail      TEXT,
        players     TEXT NOT NULL DEFAULT '[]',
        uri         TEXT NOT NULL UNIQUE,
        game_uri    TEXT,
        game_name   TEXT,
        spectate_url TEXT
      );
      CREATE TABLE IF NOT EXISTS hub_firehose (
        source      TEXT PRIMARY KEY,
        cursor      INTEGER NOT NULL,
        updated_at  TEXT NOT NULL
      );
    ''');
  }

  final Database db;
  final DateTime Function() _now;

  /// Where the records this directory indexes were seen (the firehose's
  /// PDS origin): where their blobs are fetched from, and the name the
  /// firehose cursor is kept under.
  final String source;

  // ---- CursorStore --------------------------------------------------------

  @override
  Future<int?> find() async => cursor();

  int? cursor() {
    final rows = db.select('SELECT cursor FROM hub_firehose WHERE source=?', [
      source,
    ]);
    return rows.isEmpty ? null : rows.first['cursor'] as int;
  }

  @override
  Future<void> set(int seq) async {
    db.execute(
      'INSERT INTO hub_firehose (source, cursor, updated_at) VALUES (?, ?, ?) '
      'ON CONFLICT(source) DO UPDATE SET cursor=excluded.cursor, updated_at=excluded.updated_at',
      [source, seq, _now().toUtc().toIso8601String()],
    );
  }

  @override
  Future<void> delete() async {
    db.execute('DELETE FROM hub_firehose WHERE source=?', [source]);
  }

  /// Indexes one commit: catalog records (create/update → mirror,
  /// delete → tombstone), activity envelopes.
  /// Everything else is ignored — the feed is the network's; the hub reads
  /// what concerns it.
  Future<void> onCommit(Commit commit) async {
    for (final op in commit.ops) {
      final slash = op.path.indexOf('/');
      if (slash <= 0) continue;
      final collection = op.path.substring(0, slash);
      final rkey = op.path.substring(slash + 1);
      final record = _recordOf(commit, op);
      if (collection == catalogCollection && isTid(rkey)) {
        _catalog(commit, op, rkey, record);
      } else if (op.action.knownValue == KnownRepoOpAction.create &&
          _isKey(rkey) &&
          collection == activityCollection) {
        _activity(commit, collection, rkey, record);
      }
    }
  }

  static Map<String, dynamic>? _recordOf(Commit commit, RepoOp op) {
    if (op.action.knownValue == KnownRepoOpAction.delete) return null;
    final cid = op.cid;
    if (cid == null) return null;
    final raw = commit.blocks[cid];
    return raw is Map ? Map<String, dynamic>.from(raw) : null;
  }

  /// A record key the index will name: short, URL- and SQL-safe.
  static bool _isKey(String key) =>
      RegExp(r'^[A-Za-z0-9_.:~-]{1,128}$').hasMatch(key) &&
      key != '.' &&
      key != '..';

  void _catalog(
    Commit commit,
    RepoOp op,
    String rkey,
    Map<String, dynamic>? record,
  ) {
    final uri = 'at://${commit.repo}/$catalogCollection/$rkey';
    final now = _now().toUtc().toIso8601String();
    final before = db.select('SELECT record, gone FROM hub_games WHERE uri=?', [
      uri,
    ]);
    final known = before.isEmpty ? null : before.first;
    String? listedName;
    if (known?['record'] is String) {
      try {
        listedName =
            (jsonDecode(known!['record'] as String) as Map)['name'] as String?;
      } on FormatException {
        /* an unreadable mirror row is as good as none */
      }
    }
    if (op.action.knownValue == KnownRepoOpAction.delete) {
      if (known == null || known['gone'] == 1) {
        return; // nothing listed to remove
      }
      db.execute(
        'UPDATE hub_games SET gone=1, cid=NULL, record=NULL, icon_cid=NULL, updated_at=? WHERE uri=?',
        [now, uri],
      );
      db.execute('DELETE FROM hub_game_tags WHERE did=? AND rkey=?', [
        commit.repo,
        rkey,
      ]);
      _insertActivity(
        at: commit.time,
        kind: 'unpublish',
        title: '${listedName ?? 'A game'} unpublished',
        uri: '$uri#unpublish-${commit.seq}',
        gameUri: uri,
        gameName: listedName,
      );
      return;
    }
    if (record == null || op.cid == null) return; // nothing to mirror
    final parsed = _parse(record);
    if (parsed == null) return; // not a valid listing: never indexed
    db.execute(
      '''
      INSERT INTO hub_games (did, rkey, uri, cid, record, tags, icon_cid, source, updated_at, indexed_at, gone)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
      ON CONFLICT(did, rkey) DO UPDATE SET
        cid=excluded.cid, record=excluded.record, tags=excluded.tags,
        icon_cid=excluded.icon_cid, source=excluded.source,
        updated_at=excluded.updated_at, indexed_at=excluded.indexed_at, gone=0
    ''',
      [
        commit.repo,
        rkey,
        uri,
        op.cid,
        jsonEncode(record),
        jsonEncode(parsed.tags),
        parsed.iconCid,
        source,
        parsed.updatedAt.toUtc().toIso8601String(),
        now,
      ],
    );
    db.execute('DELETE FROM hub_game_tags WHERE did=? AND rkey=?', [
      commit.repo,
      rkey,
    ]);
    for (final tag in parsed.tags) {
      db.execute(
        'INSERT OR IGNORE INTO hub_game_tags (did, rkey, tag) VALUES (?, ?, ?)',
        [commit.repo, rkey, tag],
      );
    }
    // First listing, or a revival after an unpublish: a publish. A change
    // to a listed game: an update.
    if (known == null || known['gone'] == 1) {
      _insertActivity(
        at: parsed.updatedAt,
        kind: 'publish',
        title: '${parsed.name} published',
        detail: parsed.tagline,
        uri: '$uri#publish-${commit.seq}',
        gameUri: uri,
        gameName: parsed.name,
        spectateUrl: parsed.spectateUrl?.toString(),
      );
    } else {
      _insertActivity(
        at: commit.time,
        kind: 'update',
        title: '${parsed.name} updated',
        uri: '$uri#update-${commit.seq}',
        gameUri: uri,
        gameName: parsed.name,
      );
    }
  }

  void _activity(
    Commit commit,
    String collection,
    String rkey,
    Map<String, dynamic>? record,
  ) {
    if (record == null) return;
    final uri = 'at://${commit.repo}/$collection/$rkey';
    final game = record['game'], title = record['title'];
    if (game is! Map || title is! String) return;
    final gameUri = game['uri'];
    _insertActivity(
      at: DateTime.tryParse(record['at'] as String? ?? '') ?? commit.time,
      kind: 'activity',
      title: title,
      detail: record['detail'] as String?,
      players: [
        for (final did in record['players'] as List? ?? const [])
          if (did is String) did,
      ],
      uri: uri,
      gameUri: gameUri is String ? gameUri : null,
      gameName: gameUri is String ? _nameOf(gameUri) : null,
      spectateUrl: record['spectateUrl'] as String?,
    );
  }

  void _insertActivity({
    required DateTime at,
    required String kind,
    required String title,
    required String uri,
    String? detail,
    List<String> players = const [],
    String? gameUri,
    String? gameName,
    String? spectateUrl,
  }) {
    db.execute(
      '''
      INSERT INTO hub_activity (at, kind, title, detail, players, uri, game_uri, game_name, spectate_url)
      VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(uri) DO UPDATE SET game_name=COALESCE(hub_activity.game_name, excluded.game_name)
    ''',
      [
        at.toUtc().toIso8601String(),
        kind,
        title,
        detail,
        jsonEncode(players),
        uri,
        gameUri,
        gameName,
        spectateUrl,
      ],
    );
  }

  GameRecord? _parse(Map<String, dynamic> record) {
    try {
      return GameListing.fromRecord(record);
    } on FormatException {
      return null;
    }
  }

  String? _nameOf(String uri) {
    final rows = db.select('SELECT record FROM hub_games WHERE uri=?', [uri]);
    if (rows.isEmpty || rows.first['record'] == null) return null;
    try {
      return (jsonDecode(rows.first['record'] as String) as Map)['name']
          as String?;
    } on FormatException {
      return null;
    }
  }

  // ---- Reads ---------------------------------------------------------------

  static const maxLimit = 50;

  /// Listed games (not gone), newest publication first; [tag] narrows to a
  /// tag. Cursor = the last row's `seq`; pass it back for the next page.
  ({List<DirectoryGame> games, String? cursor}) games({
    String? tag,
    int limit = 30,
    String? cursor,
  }) {
    final size = limit.clamp(1, maxLimit);
    final after = int.tryParse(cursor ?? '');
    final rows = db.select(
      '''
      SELECT g.* FROM hub_games g
      ${tag == null ? '' : 'JOIN hub_game_tags t ON t.did=g.did AND t.rkey=g.rkey AND t.tag=?'}
      WHERE g.gone=0 ${after == null ? '' : 'AND g.seq<?'}
      ORDER BY g.seq DESC LIMIT ?
    ''',
      [?tag, ?after, size + 1],
    );
    return (
      games: [for (final row in rows.take(size)) _game(row)],
      cursor: rows.length > size ? '${rows[size - 1]['seq']}' : null,
    );
  }

  /// One game; null when unknown or gone (the tombstone is not handed out).
  DirectoryGame? game(String did, String rkey) {
    if (!isTid(rkey)) return null;
    final rows = db.select(
      'SELECT * FROM hub_games WHERE did=? AND rkey=? AND gone=0',
      [did, rkey],
    );
    return rows.isEmpty ? null : _game(rows.first);
  }

  /// Whether a tombstone exists for a game that was once listed.
  bool tombstoned(String did, String rkey) => db.select(
    'SELECT 1 FROM hub_games WHERE did=? AND rkey=? AND gone=1',
    [did, rkey],
  ).isNotEmpty;

  /// Connected sessions in the rooms tagged with [gameUri] right now.
  int playingNow(RoomSupervisor supervisor, String gameUri) => supervisor.rooms
      .where((room) => room.game == gameUri)
      .fold(0, (sum, room) => sum + room.connectedPeerCount);

  /// Connected sessions per game URI, for the directory listing.
  Map<String, int> playingNowByGame(RoomSupervisor supervisor) {
    final counts = <String, int>{};
    for (final room in supervisor.rooms) {
      final game = room.game;
      if (game != null && room.connectedPeerCount > 0) {
        counts[game] = (counts[game] ?? 0) + room.connectedPeerCount;
      }
    }
    return counts;
  }

  /// The activity feed, newest first. Cursor = the last row's `seq`.
  ({List<Map<String, dynamic>> items, String? cursor}) activity({
    int limit = 30,
    String? cursor,
  }) {
    final size = limit.clamp(1, maxLimit);
    final after = int.tryParse(cursor ?? '');
    final rows = db.select(
      '''
      SELECT * FROM hub_activity ${after == null ? '' : 'WHERE seq<?'}
      ORDER BY seq DESC LIMIT ?
    ''',
      [?after, size + 1],
    );
    return (
      items: [for (final row in rows.take(size)) _activityJson(row)],
      cursor: rows.length > size ? '${rows[size - 1]['seq']}' : null,
    );
  }

  /// Counts for the panel and the gauntlet.
  ({int listed, int gone, int activity}) counts() {
    final row = db.select('''
      SELECT
        (SELECT COUNT(*) FROM hub_games WHERE gone=0) AS listed,
        (SELECT COUNT(*) FROM hub_games WHERE gone=1) AS gone,
        (SELECT COUNT(*) FROM hub_activity) AS activity
    ''').first;
    return (
      listed: row['listed'] as int,
      gone: row['gone'] as int,
      activity: row['activity'] as int,
    );
  }

  DirectoryGame _game(Row row) => DirectoryGame(
    did: row['did'] as String,
    rkey: row['rkey'] as String,
    uri: row['uri'] as String,
    cid: row['cid'] as String,
    record: jsonDecode(row['record'] as String) as Map<String, dynamic>,
    iconCid: row['icon_cid'] as String?,
    source: row['source'] as String,
    indexedAt: DateTime.parse(row['indexed_at'] as String),
  );

  Map<String, dynamic> _activityJson(Row row) => {
    'at': row['at'],
    'kind': row['kind'],
    'title': row['title'],
    'detail': row['detail'],
    'players': jsonDecode(row['players'] as String),
    'uri': row['uri'],
    'gameUri': row['game_uri'],
    'gameName': row['game_name'],
    'spectateUrl': row['spectate_url'],
  };
}
