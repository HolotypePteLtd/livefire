import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:sqlite3/sqlite3.dart';

import 'join_tokens.dart';
import 'package:livefire/engine.dart' show WorldLayout;
import 'sqlite_database.dart';

/// One persisted room row (see `docs/control_plane_api.md`).
class StoredRoom {
  StoredRoom({
    required this.roomId,
    required this.roomKey,
    required this.template,
    required this.config,
    required this.creatorToken,
    required this.status,
    required this.createdAt,
    this.ownerKeyId,
    this.game,
  });

  final String roomId;

  /// The game this room is a match of, when the developer tagged it at
  /// creation: `at://<did>/sg.com.holotype.game.catalog/<tid>` — what the
  /// hub directory counts "playing now" by.
  final String? game;

  /// Unguessable; appears in the room URL.
  final String roomKey;
  final String template;

  /// The pinned config, verbatim JSON text.
  final String config;
  final String creatorToken;

  /// `live` or `closed` (draining is deferred).
  final String status;
  final DateTime createdAt;

  /// Owning API key id (null for legacy rows). Non-bootstrap keys are
  /// scoped to rooms they own; bootstrap keys see all rooms.
  final String? ownerKeyId;

  bool get live => status == 'live';
}

/// A cached AT Protocol profile row, keyed by DID (`docs/identity.md`).
/// Node-scoped cache; exposure to players is room-scoped via the roster.
class StoredProfile {
  StoredProfile({
    required this.did,
    required this.pds,
    required this.updatedAt,
    this.handle,
    this.displayName,
    this.avatar,
  });

  final String did;

  /// The PDS origin the profile was fetched from (for refreshes).
  final String pds;
  final String? handle, displayName, avatar;
  final DateTime updatedAt;

  /// What the roster's `members[].profile` carries.
  Map<String, dynamic> toProfileJson() => {
    'did': did,
    if (handle != null) 'handle': handle,
    if (displayName != null) 'displayName': displayName,
    if (avatar != null) 'avatar': avatar,
  };
}

/// A page of rooms plus the cursor for the next page (null on the last).
class RoomPage {
  RoomPage({required this.rooms, this.nextCursor});
  final List<StoredRoom> rooms;
  final String? nextCursor;
}

/// One API-key row (`api_keys` table). The plaintext key exists exactly
/// once — in the `POST /panel/api/keys` response that created it — and
/// never in this store: only its SHA-256 hash ([keyHash]) is persisted.
/// [keyPrefix] (first 8 characters) is the display form.
class StoredApiKey {
  StoredApiKey({
    required this.id,
    required this.label,
    required this.keyHash,
    required this.keyPrefix,
    required this.bootstrap,
    required this.createdAt,
    this.createdByDid,
    this.revokedAt,
    this.maxRooms,
    this.templates,
    this.roomsCreated = 0,
    this.tokensMinted = 0,
  });

  /// `ak_` + unguessable (panel-issued keys); `boot-<name>` for the
  /// read-only bootstrap rows seeded from the node config.
  final String id;
  final String label;
  final String keyHash;
  final String keyPrefix;

  /// True for keys seeded from `node.json` `apiKeys` — they cannot be
  /// revoked from the panel (removing them is a config change + restart).
  final bool bootstrap;
  final DateTime createdAt;

  /// The panel admin (DID) that created the key; null for bootstrap keys.
  final String? createdByDid;

  /// Null while the key is live.
  final DateTime? revokedAt;

  /// Key scopes (Postgres mode only; null = unlimited rooms / all
  /// templates). SQLite rows never carry scopes.
  final int? maxRooms;
  final List<String>? templates;

  /// Control-plane usage counters (rooms created / join tokens minted).
  final int roomsCreated;
  final int tokensMinted;

  bool get live => revokedAt == null;
}

/// The once-only result of creating a key: the stored record plus the
/// full plaintext key, shown to the creating admin exactly once.
class CreatedApiKey {
  CreatedApiKey({required this.record, required this.fullKey});
  final StoredApiKey record;

  /// `sk_` + 40 unguessable characters. Persisted nowhere.
  final String fullKey;
}

/// One `recovery_keys` row: the client-held recovery public key for a
/// device-account DID (`docs/identity.md` → guest identity ladder). Only
/// the JWK's hash is used for lookups/integrity; verification needs the
/// JWK itself, so it is stored too (public key material — safe to keep).
/// [guest] flags accounts created through `/ident/device-account`, so
/// guest identities stay distinguishable from upgraded ones later.
class StoredRecoveryKey {
  StoredRecoveryKey({
    required this.did,
    required this.pubkeyHash,
    required this.pubkeyJwk,
    required this.guest,
    required this.createdAt,
  });

  final String did;

  /// SHA-256 hex of the canonical public JWK text.
  final String pubkeyHash;

  /// The ES256 public JWK (`{kty, crv, x, y}`).
  final Map<String, dynamic> pubkeyJwk;

  final bool guest;
  final DateTime createdAt;
}

/// One `guest_credentials` row: the generated app password for a
/// device-account DID (`docs/identity.md` → guest identity ladder).
/// The node holds it so it can later write records into the guest's
/// repo (`com.atproto.server.createSession` as the guest) — the player
/// never sees it. Operator-held secret: see the identity docs' trust
/// note.
class StoredGuestCredential {
  StoredGuestCredential({
    required this.did,
    required this.handle,
    required this.password,
    required this.createdAt,
    this.refreshToken = '',
  });

  final String did;
  final String handle;

  /// The generated app password, encrypted at rest ([CredentialCipher]).
  final String password;

  /// The PDS refresh JWT from account creation or the last re-issue,
  /// encrypted at rest like the password; empty when none is held. This is
  /// the credential for re-issuing the guest's own access token
  /// (`refreshSession`) without touching the password.
  final String refreshToken;

  final DateTime createdAt;
}

/// One `identity_links` row: a verified bluesky DID paired with a
/// guest device account (docs/identity.md → signing in with Bluesky).
/// Rows are never deleted — re-pointing retires the old row.
class StoredIdentityLink {
  StoredIdentityLink({
    required this.blueskyDid,
    required this.guestDid,
    required this.verifiedVia,
    required this.createdAt,
    this.retiredAt,
  });

  final String blueskyDid;
  final String guestDid;

  /// How the link was proven: `device_key` (OAuth session + the
  /// guest's recovery-key assertion) or `oauth_relink` (the bluesky
  /// identity alone, re-pointing an existing link).
  final String verifiedVia;
  final DateTime createdAt;
  final DateTime? retiredAt;

  bool get active => retiredAt == null;
}

/// The outcome of a link mutation ([NodeStore.linkIdentity]). Guard
/// codes: `guest_linked_elsewhere`, `conflict` (a concurrent link won
/// an active slot — retry), `invalid_via`.
class IdentityLinkResult {
  IdentityLinkResult({required this.ok, this.code});
  final bool ok;
  final String? code;
}

/// One `world_plots` row: the claim on plot (plotI, plotJ) by [did],
/// plus the running per-plot object/triangle counters the caps
/// enforce (`docs` → world demo).
class StoredWorldPlot {
  StoredWorldPlot({
    required this.plotI,
    required this.plotJ,
    required this.did,
    required this.claimedAt,
    this.objectCount = 0,
    this.triCount = 0,
  });

  final int plotI;
  final int plotJ;
  final String did;
  final DateTime claimedAt;
  final int objectCount;
  final int triCount;
}

/// One `world_events` row: the indexed append-only log the client
/// folds on join to replay the world's creation.
class StoredWorldEvent {
  StoredWorldEvent({
    required this.seq,
    required this.did,
    required this.type,
    required this.payload,
    required this.createdAt,
  });

  final int seq;
  final String did;

  /// `claim` or `object`.
  final String type;

  /// The record fields (and PDS cids) for the event.
  final Map<String, dynamic> payload;
  final DateTime createdAt;
}

/// The outcome of an atomic world mutation: either `ok` with the
/// appended event's [seq], or one of the guard codes — `plot_taken`,
/// `already_own_plot` (claim), `not_found`, `not_owner`, `tri_limit`,
/// `object_limit` (object).
class WorldMutationResult {
  WorldMutationResult({required this.ok, this.code, this.seq, this.deduplicated = false});
  final bool ok;
  final String? code;
  final int? seq;

  /// True when the operation key was already committed: [seq] is the
  /// ORIGINAL event's sequence and nothing was written.
  final bool deduplicated;
}

/// Key material generation shared by both persistence modes, so
/// panel-issued keys have the same shape everywhere: `sk_` + 40 and
/// `ak_` + 12 unguessable characters from a Crockford-ish alphabet,
/// and the SHA-256 hex hash under which keys are stored.
class ApiKeyMaterial {
  ApiKeyMaterial._();

  static const _alphabet =
      'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghjkmnpqrstuvwxyz23456789';

  static final Random _random = Random.secure();

  /// A full key: `sk_` + 40 unguessable characters.
  static String generateFullKey() => 'sk_${_unguessable(40)}';

  /// A key row id: `ak_` + 12 unguessable characters.
  static String generateId() => 'ak_${_unguessable(12)}';

  /// The storage form of a key: its SHA-256 hex hash, never the key.
  static String hash(String key) =>
      crypto.sha256.convert(utf8.encode(key)).toString();

  static String _unguessable(int length) => String.fromCharCodes([
        for (var i = 0; i < length; i++)
          _alphabet.codeUnitAt(_random.nextInt(_alphabet.length)),
      ]);
}

/// Node state over SQLite: a single database file in the node's data dir
/// (or `:memory:` in tests). Rooms and join-token consumption persist
/// across node restarts; room **state** does not (v0: reaped-room state is
/// in memory only — a restarted room resumes empty from its pinned config).
///
/// API keys live in `api_keys` **hash-only**: verification is a SHA-256
/// lookup on the presented bearer token, and the plaintext of a
/// panel-issued key is returned exactly once at creation. Bootstrap keys
/// from the static config are re-seeded (hashed) at every boot and are
/// read-only for the panel.
class NodeStore implements TokenLedger {
  NodeStore._(this._db);

  /// Opens (creating if needed) the database at [path] and ensures the
  /// schema. `:memory:` for tests.
  factory NodeStore.open(String path) {
    final db = openSqliteDatabase(path);
    // Competing writers (a second connection, another process) retry
    // instead of failing immediately; BEGIN IMMEDIATE serializes them.
    // The busy timeout must be armed BEFORE the journal-mode switch:
    // another connection holding a lock makes that PRAGMA itself wait.
    db.execute('PRAGMA busy_timeout = 5000;');
    try {
      db.execute('PRAGMA journal_mode = WAL;');
    } on SqliteException {
      // Another connection already set WAL (or holds the lock the
      // switch needs); the mode is persistent per database file.
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS rooms (
        room_id       TEXT PRIMARY KEY,
        room_key      TEXT NOT NULL UNIQUE,
        template      TEXT NOT NULL,
        config        TEXT NOT NULL,
        creator_token TEXT NOT NULL,
        status        TEXT NOT NULL,
        created_at    TEXT NOT NULL,
        owner_key_id  TEXT
      );
    ''');
    final roomColumns = {
      for (final row in db.select('PRAGMA table_info(rooms);'))
        row['name'] as String,
    };
    // A second connection opening the same file may have added a column
    // between the check and the ALTER: a duplicate then is success.
    void addColumn(String name, String type) {
      try {
        db.execute('ALTER TABLE rooms ADD COLUMN $name $type;');
      } on SqliteException catch (error) {
        if (!error.message.contains('duplicate column name')) rethrow;
      }
    }

    if (!roomColumns.contains('owner_key_id')) addColumn('owner_key_id', 'TEXT');
    if (!roomColumns.contains('game')) addColumn('game', 'TEXT');
    db.execute('''
      CREATE TABLE IF NOT EXISTS token_uses (
        jti     TEXT PRIMARY KEY,
        room_key TEXT NOT NULL,
        used_at TEXT NOT NULL
      );
    ''');
    _ensureApiKeySchema(db);
    db.execute('''
      CREATE TABLE IF NOT EXISTS recovery_keys (
        did         TEXT PRIMARY KEY,
        pubkey_hash TEXT NOT NULL,
        pubkey_jwk  TEXT NOT NULL,
        guest       INTEGER NOT NULL DEFAULT 1,
        created_at  TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS world_plots (
        plot_i       INTEGER NOT NULL,
        plot_j       INTEGER NOT NULL,
        did          TEXT NOT NULL,
        claimed_at   TEXT NOT NULL,
        object_count INTEGER NOT NULL DEFAULT 0,
        tri_count    INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY (plot_i, plot_j)
      );
    ''');
    db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS world_plots_did ON world_plots (did);',
    );
    db.execute('''
      CREATE TABLE IF NOT EXISTS world_ops (
        op_key     TEXT PRIMARY KEY,
        seq        INTEGER NOT NULL,
        created_at TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS world_events (
        seq        INTEGER PRIMARY KEY AUTOINCREMENT,
        did        TEXT NOT NULL,
        type       TEXT NOT NULL,
        payload    TEXT NOT NULL,
        created_at TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS guest_credentials (
        did          TEXT PRIMARY KEY,
        handle       TEXT NOT NULL,
        password     TEXT NOT NULL,
        refresh_token TEXT NOT NULL DEFAULT '',
        created_at   TEXT NOT NULL
      );
    ''');
    // Pre-existing databases: add the refresh-token column in place.
    final guestColumns = {
      for (final row in db.select('PRAGMA table_info(guest_credentials);'))
        row['name'] as String,
    };
    if (!guestColumns.contains('refresh_token')) {
      db.execute(
          "ALTER TABLE guest_credentials ADD COLUMN refresh_token TEXT NOT NULL DEFAULT '';");
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS identity_links (
        id            INTEGER PRIMARY KEY AUTOINCREMENT,
        bluesky_did   TEXT NOT NULL,
        guest_did     TEXT NOT NULL,
        verified_via  TEXT NOT NULL
                      CHECK (verified_via IN ('device_key','oauth_relink')),
        created_at    TEXT NOT NULL,
        retired_at    TEXT
      );
    ''');
    db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS identity_links_bluesky_active'
      ' ON identity_links (bluesky_did) WHERE retired_at IS NULL;',
    );
    db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS identity_links_guest_active'
      ' ON identity_links (guest_did) WHERE retired_at IS NULL;',
    );
    db.execute('''
      CREATE TABLE IF NOT EXISTS did_profiles (
        did          TEXT PRIMARY KEY,
        handle       TEXT,
        display_name TEXT,
        avatar       TEXT,
        pds          TEXT NOT NULL,
        updated_at   TEXT NOT NULL
      );
    ''');
    db.execute('''
      CREATE TABLE IF NOT EXISTS handle_cache (
        handle     TEXT PRIMARY KEY,
        did        TEXT NOT NULL,
        updated_at TEXT NOT NULL
      );
    ''');
    return NodeStore._(db);
  }

  /// v1 `api_keys` (hash-only). Pre-panel databases shipped a plaintext
  /// `(key, name, created_at)` table whose rows were ephemeral copies of
  /// the config keys, rewritten by [seedApiKeys] at every boot — so the
  /// migration is a drop-and-recreate; the boot seed that follows
  /// restores the bootstrap rows (hashed).
  static void _ensureApiKeySchema(Database db) {
    final columns = {
      for (final row in db.select('PRAGMA table_info(api_keys);'))
        row['name'] as String,
    };
    if (columns.isNotEmpty && !columns.contains('key_hash')) {
      db.execute('DROP TABLE api_keys;');
    }
    db.execute('''
      CREATE TABLE IF NOT EXISTS api_keys (
        id             TEXT PRIMARY KEY,
        label          TEXT NOT NULL,
        key_hash       TEXT NOT NULL UNIQUE,
        key_prefix     TEXT NOT NULL,
        bootstrap      INTEGER NOT NULL DEFAULT 0,
        created_by_did TEXT,
        created_at     TEXT NOT NULL,
        revoked_at     TEXT,
        rooms_created  INTEGER NOT NULL DEFAULT 0,
        tokens_minted  INTEGER NOT NULL DEFAULT 0
      );
    ''');
    db.execute(
      'CREATE INDEX IF NOT EXISTS api_keys_hash ON api_keys (key_hash);',
    );
  }

  final Database _db;

  /// The node's SQLite database, for an embedder's own tables beside the
  /// node's (the games hub's directory index keeps its tables here).
  Database get db => _db;
  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _db.dispose();
  }

  StoredRoom _room(Row row) => StoredRoom(
    roomId: row['room_id'] as String,
    roomKey: row['room_key'] as String,
    template: row['template'] as String,
    config: row['config'] as String,
    creatorToken: row['creator_token'] as String,
    status: row['status'] as String,
    createdAt: DateTime.parse(row['created_at'] as String),
    ownerKeyId: row['owner_key_id'] as String?,
    game: row['game'] as String?,
  );

  /// Persists a new live room.
  void insertRoom(StoredRoom room) {
    _db.execute(
      'INSERT INTO rooms (room_id, room_key, template, config, creator_token,'
      ' status, created_at, owner_key_id, game) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);',
      [
        room.roomId,
        room.roomKey,
        room.template,
        room.config,
        room.creatorToken,
        room.status,
        room.createdAt.toUtc().toIso8601String(),
        room.ownerKeyId,
        room.game,
      ],
    );
  }

  StoredRoom? roomById(String roomId) {
    final rows = _db.select(
      'SELECT room_id, room_key, template, config, creator_token, status,'
      ' created_at, owner_key_id, game FROM rooms WHERE room_id = ?;',
      [roomId],
    );
    return rows.isEmpty ? null : _room(rows.first);
  }

  StoredRoom? roomByKey(String roomKey) {
    final rows = _db.select(
      'SELECT room_id, room_key, template, config, creator_token, status,'
      ' created_at, owner_key_id, game FROM rooms WHERE room_key = ?;',
      [roomKey],
    );
    return rows.isEmpty ? null : _room(rows.first);
  }

  /// Assigns a pre-ownership room to a panel key. A repeat assignment
  /// to the same key succeeds without transferring an existing room.
  bool assignLegacyRoomOwner(String roomId, String keyId) {
    _db.execute(
      'UPDATE rooms SET owner_key_id = ?'
      ' WHERE room_id = ? AND owner_key_id IS NULL;',
      [keyId, roomId],
    );
    return _db.updatedRows == 1 || roomById(roomId)?.ownerKeyId == keyId;
  }

  /// Rooms, newest first, cursor-paginated (`docs/control_plane_api.md`
  /// → list rooms): [limit] rows at and strictly after [cursor]
  /// (`createdAt|roomId`, encoded), or from the top when null. When
  /// [ownerKeyId] is non-null, returns only rooms owned by that key.
  RoomPage listRooms({int limit = 50, String? cursor, String? ownerKeyId}) {
    String? cursorAt;
    String? cursorId;
    if (cursor != null) {
      try {
        final decoded =
            String.fromCharCodes(base64Url.decode(cursor)).split('|');
        if (decoded.length != 2) throw const FormatException('bad cursor');
        cursorAt = decoded[0];
        cursorId = decoded[1];
      } on FormatException {
        throw const FormatException('bad cursor');
      }
    }
    final where = <String>[];
    final args = <Object?>[];
    if (ownerKeyId != null) {
      where.add('owner_key_id = ?');
      args.add(ownerKeyId);
    }
    if (cursorAt != null) {
      where.add('(created_at < ? OR (created_at = ? AND room_id < ?))');
      args.addAll([cursorAt, cursorAt, cursorId]);
    }
    final whereClause = where.isEmpty ? '' : ' WHERE ${where.join(' AND ')}';
    args.add(limit + 1);
    final rows = _db.select(
      'SELECT room_id, room_key, template, config, creator_token,'
      ' status, created_at, owner_key_id, game FROM rooms$whereClause'
      ' ORDER BY created_at DESC, room_id DESC LIMIT ?;',
      args,
    );
    final page = [for (final row in rows.take(limit)) _room(row)];
    final String? next = rows.length > limit
        ? encodeCursor(page.last.createdAt, page.last.roomId)
        : null;
    return RoomPage(rooms: page, nextCursor: next);
  }

  static String encodeCursor(DateTime createdAt, String roomId) =>
      base64Url.encode(
        '${createdAt.toUtc().toIso8601String()}|$roomId'.codeUnits,
      );

  /// Marks a room closed (drained). Idempotent.
  void closeRoom(String roomId) {
    _db.execute(
      "UPDATE rooms SET status = 'closed' WHERE room_id = ?;",
      [roomId],
    );
  }

  /// Live room count.
  int get liveRoomCount {
    final rows = _db.select(
      "SELECT COUNT(*) AS n FROM rooms WHERE status = 'live';",
    );
    return rows.first['n'] as int;
  }

  DateTime? _lastTokenPrune;

  /// Records a join-token nonce as consumed; false when already used.
  /// [TokenLedger] implementation — nonces are globally unique, the room
  /// key is recorded for audit only. Periodically prunes entries older than
  /// 25 hours (max joinTokenTtlSeconds is 24 h) so `token_uses` stays bounded.
  @override
  bool consume(String nonce, {String roomKey = ''}) {
    final now = DateTime.now().toUtc();
    if (_lastTokenPrune == null ||
        now.difference(_lastTokenPrune!) >= const Duration(hours: 1)) {
      _lastTokenPrune = now;
      pruneTokenUses(before: now.subtract(const Duration(hours: 25)));
    }
    _db.execute(
      'INSERT OR IGNORE INTO token_uses (jti, room_key, used_at)'
      ' VALUES (?, ?, ?);',
      [nonce, roomKey, now.toIso8601String()],
    );
    return _db.updatedRows == 1;
  }

  /// Drops consumed-token rows older than [before].
  void pruneTokenUses({required DateTime before}) {
    _db.execute('DELETE FROM token_uses WHERE used_at < ?;', [
      before.toUtc().toIso8601String(),
    ]);
  }

  // ---- API keys (hash-only; see [StoredApiKey]) -------------------------

  /// Replaces the **bootstrap** rows with [keys] (name → key) from the
  /// static node config, hashed. Panel-issued keys are untouched. Called
  /// at every boot; bootstrap rows are read-only everywhere else.
  void seedApiKeys(Map<String, String> keys) {
    final now = DateTime.now().toUtc().toIso8601String();
    _db.execute('DELETE FROM api_keys WHERE bootstrap = 1;');
    final statement = _db.prepare(
      'INSERT INTO api_keys (id, label, key_hash, key_prefix, bootstrap,'
      ' created_by_did, created_at) VALUES (?, ?, ?, ?, 1, NULL, ?);',
    );
    for (final entry in keys.entries) {
      statement.execute([
        'boot-${entry.key}',
        entry.key,
        ApiKeyMaterial.hash(entry.value),
        entry.value.length >= 8 ? entry.value.substring(0, 8) : entry.value,
        now,
      ]);
    }
    statement.dispose();
  }

  /// Creates a panel-issued key. Returns the stored record plus the full
  /// plaintext key — which exists only in this result.
  CreatedApiKey createApiKey({
    required String label,
    String? createdByDid,
  }) {
    final fullKey = ApiKeyMaterial.generateFullKey();
    final record = StoredApiKey(
      id: ApiKeyMaterial.generateId(),
      label: label,
      keyHash: ApiKeyMaterial.hash(fullKey),
      keyPrefix: fullKey.substring(0, 8),
      bootstrap: false,
      createdAt: DateTime.now().toUtc(),
      createdByDid: createdByDid,
    );
    _db.execute(
      'INSERT INTO api_keys (id, label, key_hash, key_prefix, bootstrap,'
      ' created_by_did, created_at) VALUES (?, ?, ?, ?, 0, ?, ?);',
      [
        record.id,
        record.label,
        record.keyHash,
        record.keyPrefix,
        record.createdByDid,
        record.createdAt.toUtc().toIso8601String(),
      ],
    );
    return CreatedApiKey(record: record, fullKey: fullKey);
  }

  /// Verifies a presented bearer key: a live row whose hash matches.
  /// Bootstrap rows cover the config keys. Null when unknown/revoked.
  StoredApiKey? verifyApiKey(String key) {
    final rows = _db.select(
      'SELECT id, label, key_hash, key_prefix, bootstrap, created_by_did,'
      ' created_at, revoked_at, rooms_created, tokens_minted'
      ' FROM api_keys WHERE key_hash = ? AND revoked_at IS NULL;',
      [ApiKeyMaterial.hash(key)],
    );
    return rows.isEmpty ? null : _apiKey(rows.first);
  }

  /// Revokes a panel-issued key. False for unknown ids, bootstrap keys
  /// (config-owned) and already-revoked keys.
  bool revokeApiKey(String id) {
    _db.execute(
      "UPDATE api_keys SET revoked_at = ?"
      " WHERE id = ? AND bootstrap = 0 AND revoked_at IS NULL;",
      [DateTime.now().toUtc().toIso8601String(), id],
    );
    return _db.updatedRows == 1;
  }

  /// All key rows, bootstrap first, then panel keys newest first.
  List<StoredApiKey> listApiKeys() {
    final rows = _db.select(
      'SELECT id, label, key_hash, key_prefix, bootstrap, created_by_did,'
      ' created_at, revoked_at, rooms_created, tokens_minted'
      ' FROM api_keys ORDER BY bootstrap DESC, created_at DESC;',
    );
    return [for (final row in rows) _apiKey(row)];
  }

  /// Bumps the control-plane usage counters of [id] (cheap, same SQLite).
  void incrementApiKeyUsage(String id,
      {int roomsCreated = 0, int tokensMinted = 0}) {
    _db.execute(
      'UPDATE api_keys SET rooms_created = rooms_created + ?,'
      ' tokens_minted = tokens_minted + ? WHERE id = ?;',
      [roomsCreated, tokensMinted, id],
    );
  }

  // ---- Guest credentials (guest identity ladder, docs/identity.md) ----

  /// Persists (or replaces) the generated password for a device
  /// account DID — latest credentials win, since the node writes into
  /// the guest's repo with them.
  void upsertGuestCredential(StoredGuestCredential credential) {
    _db.execute(
      'INSERT INTO guest_credentials (did, handle, password, refresh_token,'
      ' created_at) VALUES (?, ?, ?, ?, ?)'
      ' ON CONFLICT(did) DO UPDATE SET handle = excluded.handle,'
      ' password = excluded.password,'
      ' refresh_token = excluded.refresh_token,'
      ' created_at = excluded.created_at;',
      [
        credential.did,
        credential.handle,
        credential.password,
        credential.refreshToken,
        credential.createdAt.toUtc().toIso8601String(),
      ],
    );
  }

  /// The stored credential for [did], or null.
  StoredGuestCredential? guestCredentialFor(String did) {
    final rows = _db.select(
      'SELECT did, handle, password, refresh_token, created_at'
      ' FROM guest_credentials WHERE did = ?;',
      [did],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredGuestCredential(
      did: row['did'] as String,
      handle: row['handle'] as String,
      password: row['password'] as String,
      refreshToken: row['refresh_token'] as String? ?? '',
      createdAt: DateTime.parse(row['created_at'] as String),
    );
  }

  /// The DID whose recovery key hashes to [pubkeyHash], or null — the
  /// key→DID lookup behind recovery-before-mint (`/ident/device-account`).
  String? didForRecoveryKey(String pubkeyHash) {
    final rows = _db.select(
      'SELECT did FROM recovery_keys WHERE pubkey_hash = ? LIMIT 1;',
      [pubkeyHash],
    );
    return rows.isEmpty ? null : rows.first['did'] as String;
  }

  // ---- World demo persistence (/v1/world/*) ------------------------------

  /// The plot row at (i,j), or null when unclaimed.
  StoredWorldPlot? worldPlotAt(int plotI, int plotJ) {
    final rows = _db.select(
      'SELECT plot_i, plot_j, did, claimed_at, object_count, tri_count'
      ' FROM world_plots WHERE plot_i = ? AND plot_j = ?;',
      [plotI, plotJ],
    );
    return rows.isEmpty ? null : _worldPlot(rows.first);
  }

  /// The plot [did] holds, or null (v1: one plot per player).
  StoredWorldPlot? worldPlotOf(String did) {
    final rows = _db.select(
      'SELECT plot_i, plot_j, did, claimed_at, object_count, tri_count'
      ' FROM world_plots WHERE did = ?;',
      [did],
    );
    return rows.isEmpty ? null : _worldPlot(rows.first);
  }

  /// All claims, ordered for a stable assignment map.
  List<StoredWorldPlot> listWorldPlots() => [
        for (final row in _db.select(
            'SELECT plot_i, plot_j, did, claimed_at, object_count, tri_count'
            ' FROM world_plots ORDER BY plot_i, plot_j;'))
          _worldPlot(row),
      ];

  /// Atomically claims (plotI,plotJ) for [did] and appends the `claim`
  /// event. Guards: the plot must be free and [did] plotless.
  /// Claims a plot. The guards, the projection insert and the event
  /// append run in ONE write transaction (BEGIN IMMEDIATE): either the
  /// plot row and its `claim` event commit together, or neither does —
  /// a reader can never see the projection without its event. The
  /// write lock also serializes competing claims across connections
  /// (with the busy timeout above), so the event seq order equals the
  /// commit order.
  WorldMutationResult claimWorldPlot({
    required String did,
    required int plotI,
    required int plotJ,
    required Map<String, dynamic> payload,
    String? operationKey,
  }) {
    _db.execute('BEGIN IMMEDIATE;');
    try {
      final replayed = _replayOperation(operationKey);
      if (replayed != null) return replayed;
      if (worldPlotAt(plotI, plotJ) != null) {
        _db.execute('ROLLBACK;');
        return WorldMutationResult(ok: false, code: 'plot_taken');
      }
      if (worldPlotOf(did) != null) {
        _db.execute('ROLLBACK;');
        return WorldMutationResult(ok: false, code: 'already_own_plot');
      }
      final now = DateTime.now().toUtc();
      _db.execute(
        'INSERT INTO world_plots (plot_i, plot_j, did, claimed_at)'
        ' VALUES (?, ?, ?, ?);',
        [plotI, plotJ, did, now.toIso8601String()],
      );
      final seq = _appendWorldEvent(did, 'claim', payload, now);
      _rememberOperation(operationKey, seq, now);
      _db.execute('COMMIT;');
      return WorldMutationResult(ok: true, seq: seq);
    } on SqliteException {
      _rollback();
      // A unique-constraint race: which guard lost is irrelevant to
      // the caller — the plot is not claimable by this DID now.
      return WorldMutationResult(ok: false, code: 'plot_taken');
    } catch (_) {
      _rollback();
      rethrow;
    }
  }

  void _rollback() {
    try {
      _db.execute('ROLLBACK;');
    } on SqliteException {
      // No transaction open (the failure preceded BEGIN's write lock).
    }
  }

  /// Atomically adds an object to the plot [did] owns: guards
  /// ownership and the per-plot caps, bumps the counters and appends
  /// the `object` event.
  /// Adds an object: ownership read, cap arithmetic, counter update and
  /// the event append in ONE write transaction — the counters and the
  /// `object` event can never diverge, and the serialized writer keeps
  /// event seq order equal to commit order.
  WorldMutationResult addWorldObject({
    required String did,
    required int plotI,
    required int plotJ,
    required int triCount,
    required Map<String, dynamic> payload,
    String? operationKey,
  }) {
    _db.execute('BEGIN IMMEDIATE;');
    try {
      final replayed = _replayOperation(operationKey);
      if (replayed != null) return replayed;
      final plot = worldPlotAt(plotI, plotJ);
      if (plot == null) {
        _db.execute('ROLLBACK;');
        return WorldMutationResult(ok: false, code: 'not_found');
      }
      if (plot.did != did) {
        _db.execute('ROLLBACK;');
        return WorldMutationResult(ok: false, code: 'not_owner');
      }
      // Caps per plot (WorldLayout = the shared spec).
      final newTris = plot.triCount + triCount;
      final newObjects = plot.objectCount + 1;
      if (newObjects > WorldLayout.maxObjectsPerPlot ||
          newTris > WorldLayout.maxTriCountPerPlot) {
        _db.execute('ROLLBACK;');
        return WorldMutationResult(
          ok: false,
          code: newObjects > WorldLayout.maxObjectsPerPlot
              ? 'object_limit'
              : 'tri_limit',
        );
      }
      final now = DateTime.now().toUtc();
      _db.execute(
        'UPDATE world_plots SET object_count = ?, tri_count = ?'
        ' WHERE plot_i = ? AND plot_j = ?;',
        [newObjects, newTris, plotI, plotJ],
      );
      final seq = _appendWorldEvent(did, 'object', payload, now);
      _rememberOperation(operationKey, seq, now);
      _db.execute('COMMIT;');
      return WorldMutationResult(ok: true, seq: seq);
    } catch (_) {
      _rollback();
      rethrow;
    }
  }

  /// Idempotency: inside the open write transaction (writers are
  /// serialized, so a committed key is always visible), a known
  /// operation replays its original outcome — no duplicate event.
  WorldMutationResult? _replayOperation(String? operationKey) {
    if (operationKey == null || operationKey.isEmpty) return null;
    final rows = _db.select(
      'SELECT seq FROM world_ops WHERE op_key = ?;',
      [operationKey],
    );
    if (rows.isEmpty) return null;
    // A replay writes nothing: close the opened transaction before
    // handing the original outcome back (the caller opened it).
    _db.execute('ROLLBACK;');
    return WorldMutationResult(
      ok: true,
      seq: rows.first['seq'] as int,
      deduplicated: true,
    );
  }

  void _rememberOperation(String? operationKey, int seq, DateTime at) {
    if (operationKey == null || operationKey.isEmpty) return;
    _db.execute(
      'INSERT INTO world_ops (op_key, seq, created_at) VALUES (?, ?, ?);',
      [operationKey, seq, at.toIso8601String()],
    );
  }

  /// The committed event seq for an operation key, or null — lets a
  /// route recognize a RETRY before its read-only guards (idempotency
  /// outranks them: a duplicate submit of your own claim replays, it
  /// does not collide with yourself).
  int? worldOperationSeq(String operationKey) {
    final rows = _db.select(
      'SELECT seq FROM world_ops WHERE op_key = ?;',
      [operationKey],
    );
    return rows.isEmpty ? null : rows.first['seq'] as int;
  }

  /// The single event at [seq] (the dedup path's original outcome).
  StoredWorldEvent? worldEventAt(int seq) {
    final rows = _db.select(
      'SELECT seq, did, type, payload, created_at FROM world_events'
      ' WHERE seq = ?;',
      [seq],
    );
    return rows.isEmpty ? null : _worldEvent(rows.first);
  }

  int _appendWorldEvent(
    String did,
    String type,
    Map<String, dynamic> payload,
    DateTime at,
  ) {
    _db.execute(
      'INSERT INTO world_events (did, type, payload, created_at)'
      ' VALUES (?, ?, ?, ?);',
      [did, type, jsonEncode(payload), at.toIso8601String()],
    );
    return _db.lastInsertRowId;
  }

  /// Events strictly after [seq], oldest first (fold order).
  void announceWorldAtlas(String did, int i, int j) {
    _appendWorldEvent(did, 'atlas', {'plotI': i, 'plotJ': j}, DateTime.now().toUtc());
  }

  List<StoredWorldEvent> worldEventsAfter(int seq, {int limit = 100}) => [
        for (final row in _db.select(
            'SELECT seq, did, type, payload, created_at FROM world_events'
            ' WHERE seq > ? ORDER BY seq ASC LIMIT ?;',
            [seq, limit]))
          _worldEvent(row),
      ];

  StoredWorldPlot _worldPlot(Row row) => StoredWorldPlot(
        plotI: row['plot_i'] as int,
        plotJ: row['plot_j'] as int,
        did: row['did'] as String,
        claimedAt: DateTime.parse(row['claimed_at'] as String),
        objectCount: row['object_count'] as int,
        triCount: row['tri_count'] as int,
      );

  StoredWorldEvent _worldEvent(Row row) => StoredWorldEvent(
        seq: row['seq'] as int,
        did: row['did'] as String,
        type: row['type'] as String,
        payload: jsonDecode(row['payload'] as String) as Map<String, dynamic>,
        createdAt: DateTime.parse(row['created_at'] as String),
      );


  // ---- Identity links (bluesky <-> guest, docs/identity.md) ----------

  /// Links (or re-points) [blueskyDid] -> [guestDid] under the same
  /// policy as the Postgres RPC (0008): `device_key` proof may replace
  /// rows on either side; `oauth_relink` only re-points an existing
  /// bluesky link and never onto a guest linked elsewhere. The check,
  /// retire and insert run in ONE `BEGIN IMMEDIATE` transaction, so
  /// concurrent links serialize exactly like competing claims and the
  /// partial unique indexes make the loser fail with `conflict`.
  IdentityLinkResult linkIdentity({
    required String blueskyDid,
    required String guestDid,
    required String via,
  }) {
    if (via != 'device_key' && via != 'oauth_relink') {
      return IdentityLinkResult(ok: false, code: 'invalid_via');
    }
    _db.execute('BEGIN IMMEDIATE;');
    try {
      if (via == 'oauth_relink') {
        final rows = _db.select(
          'SELECT 1 FROM identity_links'
          ' WHERE retired_at IS NULL AND guest_did = ?'
          ' AND bluesky_did <> ? LIMIT 1;',
          [guestDid, blueskyDid],
        );
        if (rows.isNotEmpty) {
          _db.execute('ROLLBACK;');
          return IdentityLinkResult(
              ok: false, code: 'guest_linked_elsewhere');
        }
      }
      _db.execute(
        "UPDATE identity_links SET retired_at = ?"
        " WHERE retired_at IS NULL"
        " AND (bluesky_did = ? OR (? = 'device_key' AND guest_did = ?));",
        [
          DateTime.now().toUtc().toIso8601String(),
          blueskyDid,
          via,
          guestDid,
        ],
      );
      try {
        _db.execute(
          'INSERT INTO identity_links'
          ' (bluesky_did, guest_did, verified_via, created_at)'
          ' VALUES (?, ?, ?, ?);',
          [
            blueskyDid,
            guestDid,
            via,
            DateTime.now().toUtc().toIso8601String(),
          ],
        );
      } on SqliteException catch (error) {
        if (error.message.contains('UNIQUE')) {
          _db.execute('ROLLBACK;');
          return IdentityLinkResult(ok: false, code: 'conflict');
        }
        rethrow;
      }
      _db.execute('COMMIT;');
      return IdentityLinkResult(ok: true);
    } catch (_) {
      _db.execute('ROLLBACK;');
      rethrow;
    }
  }

  /// Total link rows INCLUDING retired ones — history is never
  /// deleted, so this only grows (tests and operators verifying the
  /// never-delete contract).
  int identityLinkHistoryCount() => _db
      .select('SELECT COUNT(*) c FROM identity_links')
      .first['c'] as int;

  /// How many link rows are still active (at most one per bluesky DID
  /// and one per guest DID — the partial unique indexes guarantee it).
  int historyRowsWhereActive() => _db
      .select(
          'SELECT COUNT(*) c FROM identity_links WHERE retired_at IS NULL')
      .first['c'] as int;

  /// The active link for [blueskyDid], or null.
  StoredIdentityLink? identityLinkFor(String blueskyDid) =>
      _identityLink('bluesky_did = ?', [blueskyDid]);

  /// The active link pointing AT [guestDid], or null.
  StoredIdentityLink? identityLinkOfGuest(String guestDid) =>
      _identityLink('guest_did = ?', [guestDid]);

  StoredIdentityLink? _identityLink(String where, List<Object?> args) {
    final rows = _db.select(
      'SELECT bluesky_did, guest_did, verified_via, created_at, retired_at'
      ' FROM identity_links WHERE retired_at IS NULL AND $where LIMIT 1;',
      args,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredIdentityLink(
      blueskyDid: row['bluesky_did'] as String,
      guestDid: row['guest_did'] as String,
      verifiedVia: row['verified_via'] as String,
      createdAt: DateTime.parse(row['created_at'] as String),
      retiredAt: row['retired_at'] is String
          ? DateTime.parse(row['retired_at'] as String)
          : null,
    );
  }

  // ---- Recovery keys (guest identity ladder, docs/identity.md) --------

  /// Stores the recovery public key for a new device-account DID.
  /// Throws [StateError] when the DID already has one (v1: one recovery
  /// key per DID; rotation is a later slice) — the primary key is the
  /// race backstop, not the error path.
  void addRecoveryKey(StoredRecoveryKey key) {
    final existing = _db.select(
      'SELECT 1 FROM recovery_keys WHERE did = ?;',
      [key.did],
    );
    if (existing.isNotEmpty) {
      throw StateError('a recovery key already exists for ${key.did}');
    }
    try {
      _db.execute(
        'INSERT INTO recovery_keys (did, pubkey_hash, pubkey_jwk, guest,'
        ' created_at) VALUES (?, ?, ?, ?, ?);',
        [
          key.did,
          key.pubkeyHash,
          jsonEncode(key.pubkeyJwk),
          key.guest ? 1 : 0,
          key.createdAt.toUtc().toIso8601String(),
        ],
      );
    } on SqliteException catch (_) {
      throw StateError('a recovery key already exists for ${key.did}');
    }
  }

  /// The stored recovery key for [did], or null.
  StoredRecoveryKey? recoveryKeyFor(String did) {
    final rows = _db.select(
      'SELECT did, pubkey_hash, pubkey_jwk, guest, created_at'
      ' FROM recovery_keys WHERE did = ?;',
      [did],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return StoredRecoveryKey(
      did: row['did'] as String,
      pubkeyHash: row['pubkey_hash'] as String,
      pubkeyJwk:
          jsonDecode(row['pubkey_jwk'] as String) as Map<String, dynamic>,
      guest: (row['guest'] as int) == 1,
      createdAt: DateTime.parse(row['created_at'] as String),
    );
  }

  StoredApiKey _apiKey(Row row) => StoredApiKey(
        id: row['id'] as String,
        label: row['label'] as String,
        keyHash: row['key_hash'] as String,
        keyPrefix: row['key_prefix'] as String,
        bootstrap: (row['bootstrap'] as int) == 1,
        createdAt: DateTime.parse(row['created_at'] as String),
        createdByDid: row['created_by_did'] as String?,
        revokedAt: row['revoked_at'] == null
            ? null
            : DateTime.parse(row['revoked_at'] as String),
        roomsCreated: row['rooms_created'] as int,
        tokensMinted: row['tokens_minted'] as int,
      );

  StoredProfile? _profile(Row row) => StoredProfile(
        did: row['did'] as String,
        pds: row['pds'] as String,
        updatedAt: DateTime.parse(row['updated_at'] as String),
        handle: row['handle'] as String?,
        displayName: row['display_name'] as String?,
        avatar: row['avatar'] as String?,
      );

  /// The cached profile for [did], or null. Callers apply their own TTL.
  StoredProfile? profile(String did) {
    final rows = _db.select(
      'SELECT did, handle, display_name, avatar, pds, updated_at'
      ' FROM did_profiles WHERE did = ?;',
      [did],
    );
    return rows.isEmpty ? null : _profile(rows.first);
  }

  /// Upserts the profile row for its DID.
  void saveProfile(StoredProfile profile) {
    _db.execute(
      'INSERT INTO did_profiles (did, handle, display_name, avatar, pds,'
      ' updated_at) VALUES (?, ?, ?, ?, ?, ?)'
      ' ON CONFLICT(did) DO UPDATE SET handle = excluded.handle,'
      ' display_name = excluded.display_name, avatar = excluded.avatar,'
      ' pds = excluded.pds, updated_at = excluded.updated_at;',
      [
        profile.did,
        profile.handle,
        profile.displayName,
        profile.avatar,
        profile.pds,
        profile.updatedAt.toUtc().toIso8601String(),
      ],
    );
  }

  /// Cached handle → DID (null when unknown or stale beyond [ttl]).
  String? cachedDidForHandle(String handle, {Duration ttl = _defaultHandleTtl}) {
    final rows = _db.select(
      'SELECT did, updated_at FROM handle_cache WHERE handle = ?;',
      [handle],
    );
    if (rows.isEmpty) return null;
    final at = DateTime.parse(rows.first['updated_at'] as String);
    if (DateTime.now().toUtc().difference(at) > ttl) return null;
    return rows.first['did'] as String;
  }

  /// Upserts the handle → DID cache row.
  void saveHandle(String handle, String did) {
    _db.execute(
      'INSERT INTO handle_cache (handle, did, updated_at) VALUES (?, ?, ?)'
      ' ON CONFLICT(handle) DO UPDATE SET did = excluded.did,'
      ' updated_at = excluded.updated_at;',
      [handle, did, DateTime.now().toUtc().toIso8601String()],
    );
  }

  static const _defaultHandleTtl = Duration(minutes: 10);
}
