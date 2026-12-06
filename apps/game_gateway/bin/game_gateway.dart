import 'dart:io';

import 'package:livefire_game_gateway/game_gateway.dart';
import 'package:livefire_hosting/livefire_hosting.dart';

const _assetSchema = '''
CREATE TABLE IF NOT EXISTS asset_uploads (
  token_hash TEXT PRIMARY KEY, owner TEXT NOT NULL, plan TEXT NOT NULL, expires INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS asset_upload_expiry ON asset_uploads(expires);
CREATE INDEX IF NOT EXISTS asset_upload_owner ON asset_uploads(owner);
CREATE TABLE IF NOT EXISTS asset_storage (
  owner TEXT NOT NULL, key TEXT NOT NULL, charge INTEGER NOT NULL CHECK(charge >= 0),
  descriptor TEXT, PRIMARY KEY(owner,key)
);
CREATE TRIGGER IF NOT EXISTS asset_storage_quota BEFORE INSERT ON asset_storage
WHEN NOT EXISTS (SELECT 1 FROM asset_storage WHERE owner=NEW.owner AND key=NEW.key)
BEGIN
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage WHERE owner=NEW.owner)+NEW.charge>268435456
   THEN RAISE(ABORT,'publisher asset quota') END;
 SELECT CASE WHEN (SELECT COALESCE(SUM(charge),0) FROM asset_storage)+NEW.charge>4294967296
   THEN RAISE(ABORT,'service asset quota') END;
END;
''';

Future<void> main() async {
  final values = Platform.environment;
  final dataPath = values['GAME_DATA'] ?? '/data/games.sqlite3';
  final host = values['LISTEN_HOST'] ?? '0.0.0.0';
  final port = int.parse(values['PORT'] ?? '8081');
  final publicDir = Directory(
    values['GAME_PUBLIC_DIR'] ?? 'apps/game_gateway/public',
  );

  final db = HostDatabase.open(dataPath);
  db.executeScript(_assetSchema);
  final archive = ReleaseArchive(db.raw);
  final rooms = RoomStore(db.raw);
  final env = HostEnv(values, database: db, staticDir: publicDir);
  final handler = createGatewayHandler(
    env,
    archive: archive,
    rooms: rooms,
    playerAssetsDir: publicDir,
  );

  await serveHost(
    handler,
    host: host,
    port: port,
    onClose: () {
      env.close();
      db.close();
    },
  );
  stdout.writeln('livefire-game-gateway listening on http://$host:$port');
}
