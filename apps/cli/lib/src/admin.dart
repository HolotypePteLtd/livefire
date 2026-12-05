import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as path;
import 'package:sqlite3/sqlite3.dart';

import 'context.dart';
import 'package:livefire_publishing/livefire_publishing.dart';

class Admin {
  Admin(this.context, this.client);
  final Context context;
  final http.Client client;

  Future<Json> _operator(String route, {Map<String, String>? query}) async {
    final executor = context.origins['executor'];
    final env =
        context.config['operatorTokenEnv'] as String? ??
        'LIVEFIRE_OPERATOR_TOKEN';
    final token = Platform.environment[env];
    if (executor == null || token == null || token.isEmpty) {
      throw const PublishingException(
        'Set the context’s executor and load its read-only operator token.',
      );
    }
    return (await readJson(
      client,
      executor.resolve('/operator/$route').replace(queryParameters: query),
      headers: {'authorization': 'Bearer $token'},
    ))!;
  }

  Future<Json> health() async {
    final checks = await Future.wait(
      context.origins.entries.where((target) => target.key != 'publisher').map((
        target,
      ) async {
        final label = {'service': target.key, 'origin': target.value.origin};
        try {
          final details = switch (target.key) {
            'gateway' => await hostServices(client, context.gateway, []),
            'executor' => await _operator('health'),
            'node' => await readJson(
              client,
              target.value.resolve('/v1/games?limit=1'),
            ),
            'pds' => await readJson(
              client,
              target.value.resolve('/xrpc/com.atproto.server.describeServer'),
            ),
            _ => null,
          };
          return {
            ...label,
            'ok': true,
            if ({'gateway', 'executor'}.contains(target.key)) ...?details,
          };
        } catch (error) {
          return {...label, 'ok': false, 'error': message(error)};
        }
      }),
    );
    return {
      'ok': checks.every((row) => row['ok'] == true),
      'services': checks,
      'unconfigured': [
        'node',
        'pds',
        'executor',
      ].where((name) => !context.origins.containsKey(name)).toList(),
    };
  }

  Future<Json> inspect(String input) async {
    final uri = Uri.tryParse(input);
    if (uri == null ||
        !uri.hasAuthority ||
        uri.userInfo.isNotEmpty ||
        uri.origin != context.gateway.origin) {
      throw const PublishingException(
        'This URL belongs to a different Livefire gateway.',
      );
    }
    final match = RegExp(
      r'^/g/([^/]+)/([2-7a-z]{13})/(?:at/([a-f0-9]{32})/)?$',
    ).firstMatch(uri.path);
    if (match == null)
      throw const PublishingException(
        'Supply a stable or retained Livefire play URL.',
      );
    final actor = match[1]!, game = match[2]!, retained = match[3];
    final did = actor.startsWith('did:') ? actor : 'did:plc:$actor';
    final stable = gameUrl(context.gateway, 'g', did, game);
    final play = retained == null ? stable : stable.resolve('at/$retained/');
    final release = (await readJson(client, play.resolve('release.json')))!;
    final key =
        (release['build'] as Json?)?['uri']?.toString().split('/').last ??
        retained;
    if (key == null || !buildKey.hasMatch(key))
      throw const PublishingException(
        'This gateway must be updated to report the release address.',
      );
    final retainedUrl = stable.resolve('at/$key/');
    final archive =
        retained != null ||
        await readJson(
              client,
              retainedUrl.resolve('release.json'),
              missing: true,
            ) !=
            null;
    Json? report;
    if (release.containsKey('worker')) {
      try {
        final preview = gameUrl(
          context.gateway,
          'b',
          did,
          key,
        ).resolve('preview/$game/');
        report = await readiness(client, preview, release['cid'] as String);
      } catch (error) {
        report = {'unavailable': message(error)};
      }
    }
    return {
      'game': game,
      'publisher': did,
      'playUrl': play.toString(),
      'release': key,
      'cid': release['cid'],
      'assets': release['assets'],
      'files': (release['files'] as List).length,
      'services': release['services'],
      'worker': release['worker'],
      'readiness': report,
      'retained': archive,
      if (archive) 'retainedUrl': retainedUrl.toString(),
    };
  }

  Future<Json> jobs({String? status, String? scope}) => _operator(
    'jobs',
    query: {
      if (status != null) 'status': status,
      if (scope != null) 'scope': scope,
    },
  );

  Future<Json> backups() async {
    final specs = context.config['backups'] as Json? ?? const {};
    final checks = <String, Json>{};
    for (final component in ['node', 'gateway', 'worker', 'pds']) {
      final config = specs[component] as Json?;
      if (config == null) {
        checks[component] = {'status': 'unconfigured'};
        continue;
      }
      final file = config['path'] as String;
      if (!path.isAbsolute(file))
        throw PublishingException(
          'Use an absolute backup path for $component.',
        );
      checks[component] = {
        'path': file,
        ...await _backupFile(file, verify: component != 'pds'),
        'lastVerifiedRestore': config['lastVerifiedRestore'],
      };
    }
    return {
      'ok': checks.values.every((item) => item['status'] == 'available'),
      'backups': checks,
    };
  }
}

Future<Json> _backupFile(String name, {required bool verify}) async {
  try {
    final info = await File(name).stat();
    if (info.type != FileSystemEntityType.file || info.size == 0)
      throw const PublishingException('The backup file is empty or missing.');
    if (verify) {
      final db = sqlite3.open(name, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA trusted_schema=OFF; PRAGMA query_only=ON');
        final result = db.select('PRAGMA quick_check');
        if (result.length != 1 || result.single['quick_check'] != 'ok')
          throw const PublishingException('SQLite quick_check failed.');
      } finally {
        db.dispose();
      }
    }
    return {
      'status': 'available',
      'bytes': info.size,
      'modifiedAt': info.modified.toUtc().toIso8601String(),
      'check': verify ? 'sqlite-quick-check' : 'file-present',
    };
  } catch (error) {
    return {'status': 'unavailable', 'error': message(error)};
  }
}
