import 'dart:io';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_site/site.dart';

Future<void> main() async {
  final values = Platform.environment;
  final dataPath = values['SITE_DATA'] ?? '/data/publishers.sqlite3';
  final host = values['LISTEN_HOST'] ?? '0.0.0.0';
  final port = int.parse(values['PORT'] ?? '8082');
  final publicDir = Directory(values['SITE_PUBLIC_DIR'] ?? 'apps/site/public');
  final docsDir = Directory(values['SITE_DOCS_DIR'] ?? 'apps/site/content/docs');
  final migrationsDir = Directory(
    values['SITE_MIGRATIONS_DIR'] ?? 'apps/site/migrations',
  );

  final db = HostDatabase.open(dataPath);
  db.applyMigrations(migrationsDir);
  final docs = DocsCatalog.load(docsDir);
  final env = HostEnv(values, database: db, staticDir: publicDir);
  final handler = createSiteHandler(env, docs: docs, publicDir: publicDir);

  await serveHost(
    handler,
    host: host,
    port: port,
    onClose: () {
      env.close();
      db.close();
    },
  );
  stdout.writeln('livefire-site listening on http://$host:$port');
}
