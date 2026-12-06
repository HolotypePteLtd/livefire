import 'dart:io';

import 'package:livefire_game_gateway/game_gateway.dart';
import 'package:livefire_hosting/asset_upload.dart' show assetUploadSchema;
import 'package:livefire_hosting/livefire_hosting.dart';

Future<void> main() async {
  final values = Platform.environment;
  final dataPath = values['GAME_DATA'] ?? '/data/games.sqlite3';
  final host = values['LISTEN_HOST'] ?? '0.0.0.0';
  final port = int.parse(values['PORT'] ?? '8081');
  final publicDir = Directory(
    values['GAME_PUBLIC_DIR'] ?? 'apps/game_gateway/public',
  );

  final db = HostDatabase.open(dataPath);
  db.executeScript(assetUploadSchema);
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
