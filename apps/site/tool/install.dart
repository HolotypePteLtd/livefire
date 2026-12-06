import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:livefire/livefire.dart';

import 'asset_account.dart';

final _random = Random.secure();
final _domain = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _email = RegExp(r'''^[^\s"'=]+@[^\s"'=]+$''');
final _did = RegExp(r'^did:(?:plc:[a-z2-7]{24}|web:[a-zA-Z0-9.-]+)$');
const _json = JsonEncoder.withIndent('  ');

List<int> _bytes() => List.generate(32, (_) => _random.nextInt(256));
String _hex() =>
    _bytes().map((b) => b.toRadixString(16).padLeft(2, '0')).join();

// The PDS expects a positive secp256k1 scalar below the order of the curve.
String _plcKey() {
  final order = BigInt.parse(
    'fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141',
    radix: 16,
  );
  while (true) {
    final hex = _hex();
    final scalar = BigInt.parse(hex, radix: 16);
    if (scalar > BigInt.zero && scalar < order) return hex;
  }
}

Future<void> main(List<String> args) async {
  final repository = File.fromUri(Platform.script).parent.parent.parent.parent;
  final local = Directory('${repository.path}/deploy/self-host/.local');
  String? gameHost;
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--game-host') {
      if (i + 1 >= args.length) {
        throw ArgumentError('Specify a hostname after --game-host.');
      }
      gameHost = args[++i];
    } else if (args[i].startsWith('--game-host=')) {
      gameHost = args[i].substring('--game-host='.length);
    } else {
      positional.add(args[i]);
    }
  }
  switch (positional) {
    case ['init', final String domain, final String email, ...final did]:
      if (!_domain.hasMatch(domain) ||
          !_email.hasMatch(email) ||
          (gameHost != null && !_domain.hasMatch(gameHost)) ||
          (did.isNotEmpty && (did.length != 1 || !_did.hasMatch(did.single)))) {
        throw ArgumentError(
          'Specify a hostname, contact email, optional --game-host, and optional admin DID.',
        );
      }
      await _init(local, domain, email, did, gameHost: gameHost);
    case ['assets']:
      await _assets(local);
    default:
      stderr.writeln(
        'Usage: dart tool/install.dart init domain email [admin-did] [--game-host host] | assets',
      );
      exitCode = 64;
  }
}

Future<void> _init(
  Directory local,
  String domain,
  String email,
  List<String> admins, {
  String? gameHost,
}) async {
  if (Platform.isWindows) {
    if (await local.exists())
      throw StateError('Installation directory already exists.');
    await local.create();
  } else {
    final mkdir = await Process.run('mkdir', ['-m', '700', local.path]);
    if (mkdir.exitCode != 0) {
      throw StateError(
        'Could not create a private installation directory: ${mkdir.stderr}',
      );
    }
  }
  try {
    final site = 'publish.$domain';
    final game = gameHost ?? 'games.$domain';
    final node = 'node.$domain';
    final pds = 'pds.$domain';
    final password = _hex();
    final env = {
      'SITE_HOST': site,
      'GAME_HOST': game,
      'NODE_HOST': node,
      'PDS_HOST': pds,
      'EXECUTOR_HOST': 'executor.$domain',
      'ROOM_HOST': 'rooms-runtime.$domain',
      'ACME_EMAIL': email,
      'PDS_JWT_SECRET': _hex(),
      'PDS_ADMIN_PASSWORD': password,
      'PDS_PLC_ROTATION_KEY': _plcKey(),
      'LIVEFIRE_CREDENTIALS_KEY': base64Encode(_bytes()),
      'WORKER_EXECUTOR_TOKEN': _hex(),
      'WORKER_SESSION_KEY': _hex(),
      'WORKER_ENCRYPTION_KEY': base64UrlEncode(_bytes()),
    };
    // The node runs as a non-root user with these bind-mounted files.
    // The installation directory protects them from other users on the host.
    await File('${local.path}/oauth-client-jwks.json').writeAsString(
      jsonEncode({
        ...Es256KeyPair.generate().privateJwk,
        'kid': _hex(),
        'alg': 'ES256',
      }),
    );
    await File('${local.path}/node.json').writeAsString(
      '${_json.convert({
        'publicBaseUrl': 'https://$node',
        'nodeSecret': _hex(),
        'apiKeys': {'bootstrap': _hex()},
        'adminDids': admins,
        'dataDir': '/var/lib/rooms',
        'listen': {'address': '0.0.0.0', 'port': 8787},
        'allowedOrigins': ['https://$site', 'https://$game'],
        'auth': {
          'providers': ['guest', 'atproto'],
          'atproto': {'clientName': 'Livefire', 'entrywayUrl': 'https://bsky.social', 'plcDirectoryUrl': 'https://plc.directory', 'jwksPath': '/etc/rooms/oauth-client-jwks.json'},
        },
        'ident': {'pdsUrl': 'https://$pds', 'serviceKey': password, 'handleDomain': pds},
        'hub': <String, Object?>{},
      })}\n',
    );
    await createPrivateFile(
      File('${local.path}/installation.env'),
      '${env.entries.map((entry) => '${entry.key}=${entry.value}').join('\n')}\n',
    );
  } catch (_) {
    await local.delete(recursive: true);
    rethrow;
  }
  stdout.writeln('Created local configuration for $domain.');
}

Future<void> _assets(Directory local) async {
  final env = File('${local.path}/installation.env');
  final settings = {
    for (final line in await env.readAsLines())
      if (line.indexOf('=') case final separator when separator > 0)
        line.substring(0, separator): line.substring(separator + 1),
  };
  if (settings.containsKey('ASSET_DID')) {
    throw StateError('The asset account is already configured.');
  }
  final pds = settings['PDS_HOST']!;
  final key = File('${local.path}/asset.jwk');
  final did = await provisionAssetAccount(
    node: Uri.parse("https://${settings['NODE_HOST']!}"),
    pds: Uri.parse('https://$pds'),
    handle: 'livefire-assets.$pds',
    keyFile: key,
  );
  final jwk = jsonEncode(jsonDecode(await key.readAsString()));
  await env.writeAsString(
    "ASSET_DID=$did\nASSET_SIGNING_KEY='$jwk'\n",
    mode: FileMode.append,
    flush: true,
  );
  stdout.writeln('Configured the installation’s asset account.');
}
