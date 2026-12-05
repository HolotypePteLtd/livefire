import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import 'package:livefire_publishing/livefire_publishing.dart';

class Context {
  Context(this.name, this.home, this.origins, this.assetDid, this.config);
  final String name, home;
  final Map<String, Uri> origins;
  final String? assetDid;
  final Json config;

  Uri get gateway => origins['gateway']!;
  Uri get publisher => origins['publisher']!;
  Map<String, String> get label => {'context': name, 'gateway': gateway.origin};

  static Future<Context> load(
    String? selected,
    String? file, {
    required bool admin,
  }) async {
    if (admin && selected == null)
      throw const FormatException(
        'Supply an explicit --context for admin commands.',
      );
    if (selected != null &&
        !RegExp(
          r'^[a-z0-9][a-z0-9_-]{0,50}$',
          caseSensitive: false,
        ).hasMatch(selected)) {
      throw const FormatException('Invalid context name.');
    }
    final env = Platform.environment;
    final home = path.absolute(
      env['LIVEFIRE_CONFIG_DIR'] ??
          path.join(
            env['HOME'] ?? env['USERPROFILE'] ?? Directory.current.path,
            '.config',
            'livefire',
          ),
    );
    final configFile = File(file ?? path.join(home, 'config.json'));
    final config = await configFile.exists() || file != null
        ? object(jsonDecode(await configFile.readAsString()))
        : const <String, dynamic>{};
    final contexts = config['contexts'];
    final name =
        selected ??
        config['defaultContext'] as String? ??
        (contexts is Json && contexts.length == 1
            ? contexts.keys.single
            : null);
    if (name == null) {
      throw const FormatException(
        'Select an installation with --context. Use --context livefire for the official service.',
      );
    }
    if (!RegExp(
      r'^[a-z0-9][a-z0-9_-]{0,50}$',
      caseSensitive: false,
    ).hasMatch(name)) {
      throw const FormatException('Invalid context name.');
    }
    final selectedConfig = contexts is Json ? contexts[name] : null;
    if (selectedConfig == null && (admin || name != 'livefire')) {
      throw FormatException('Unknown Livefire context $name.');
    }
    final connection = selectedConfig == null
        ? {
            'gateway': 'https://livefire-game-gateway.nick-fisher.workers.dev',
            'publisher': 'https://livefire.pages.dev',
            'assetDid': 'did:plc:lelpmamprruo4rbibxqlofos',
          }
        : object(selectedConfig);
    final origins = <String, Uri>{};
    for (final key in ['gateway', 'publisher', 'node', 'executor', 'pds']) {
      final input = connection[key];
      if (input != null) origins[key] = _origin(input as String, key);
    }
    final did = connection['assetDid'];
    if (!origins.containsKey('gateway') ||
        (!admin && (!origins.containsKey('publisher') || !validDid(did)))) {
      throw const FormatException(
        'The context needs a gateway. Publishing also requires publisher and assetDid.',
      );
    }
    return Context(name, home, origins, did as String?, connection);
  }
}

Uri _origin(String input, String key) {
  final uri = Uri.parse(input);
  final loopback =
      uri.scheme == 'http' &&
      {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
  if (uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      (uri.scheme != 'https' && !loopback)) {
    throw FormatException(
      'Use an HTTPS origin for $key (loopback HTTP is available for local testing).',
    );
  }
  return Uri.parse(uri.origin);
}

class CliState {
  CliState(this.db, this.lock, this.credentials);
  final Database db, lock;
  final File credentials;

  static Future<CliState> open(Context context) async {
    final dir = Directory(path.join(context.home, 'state'));
    if (!await dir.exists()) {
      await dir.parent.create(recursive: true);
      if (Platform.isWindows) {
        await dir.create();
      } else {
        final creation = await Process.run('mkdir', ['-m', '700', dir.path]);
        if (creation.exitCode != 0 && !await dir.exists())
          throw StateError('Could not create CLI state at ${dir.path}.');
      }
    }
    if (!Platform.isWindows && ((await dir.stat()).mode & 0x3f) != 0) {
      throw StateError('Restrict ${dir.path} to your account (chmod 700).');
    }
    String stateFile(String extension) =>
        path.join(dir.path, '${context.name}.$extension');
    final lock = sqlite3.open(stateFile('lock.sqlite'));
    Database? state;
    try {
      lock.execute('PRAGMA busy_timeout=300; BEGIN IMMEDIATE');
      final db = state = sqlite3.open(stateFile('sqlite'));
      db.execute('''
        CREATE TABLE IF NOT EXISTS settings(name TEXT PRIMARY KEY,value TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS projects(owner TEXT,folder TEXT,game TEXT,PRIMARY KEY(owner,folder));
        CREATE TABLE IF NOT EXISTS previews(owner TEXT,game TEXT,release TEXT,cid TEXT,previous TEXT,UNIQUE(owner,game,release));
      ''');
      final bound = db
          .select("SELECT value FROM settings WHERE name='installation'")
          .firstOrNull;
      final binding = jsonEncode([
        context.publisher.origin,
        context.gateway.origin,
        context.assetDid,
      ]);
      if (bound != null && bound['value'] != binding) {
        throw StateError(
          'This context points to a different installation. Use a new context name.',
        );
      }
      if (bound == null)
        db.execute("INSERT INTO settings VALUES('installation',?)", [binding]);
      return CliState(db, lock, File(stateFile('session.json')));
    } catch (error) {
      state?.dispose();
      lock.dispose();
      if (error is SqliteException && error.resultCode == 5) {
        throw StateError('Another CLI command is using this context.');
      }
      rethrow;
    }
  }

  void close() {
    db.dispose();
    lock.dispose();
  }
}
