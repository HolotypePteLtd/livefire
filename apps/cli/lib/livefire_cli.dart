import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:livefire/atproto.dart' show OAuthLoopback;

import 'src/admin.dart';
import 'src/agent_publish.dart';
import 'src/auth.dart';
import 'src/context.dart';
import 'package:livefire_publishing/livefire_publishing.dart';

import 'src/build_folder.dart';
import 'src/repository.dart';
import 'src/wasm.dart';

const usage = '''Usage: livefire <command> [options]

Developer
  login <handle> [--no-browser]    Authorize publishing in your browser
  whoami                           Show the publisher DID and PDS
  logout                           Clear the CLI session
  check <folder>                   Check an uploadable browser build
  preview <folder> [--game ID]     Upload a public preview
  publish <release> --yes [--name TITLE] [--tagline TEXT] [--game ID]
  status <game>                    Read the current listing and last CLI preview
  unpublish <game> --expect-cid CID --yes

Agent
  agent publish <record> --client URL [--check] [--handle HANDLE]

Operator (requires an explicit --context)
  admin health
  admin game inspect <play-url>
  admin jobs list [--status STATE] [--scope GAME_SCOPE]
  admin backup status

Options
  --json                           Print a JSON result or error
  --context NAME                   Select a configured Livefire installation
  --config PATH                    Read contexts from this JSON file
  --rules-validator PATH           Validate public rules with the integer-only profile
  --help''';

const _dev = <String, (int, List<String>)>{
  'login': (1, ['no-browser']),
  'agent publish': (1, ['check', 'client', 'handle']),
  'logout': (0, []),
  'whoami': (0, []),
  'check': (1, ['rules-validator']),
  'preview': (1, ['game', 'rules-validator']),
  'publish': (1, ['yes', 'name', 'tagline', 'game']),
  'status': (1, []),
  'unpublish': (1, ['yes', 'expect-cid']),
};
const _admin = <String, (int, List<String>)>{
  'health': (0, []),
  'game inspect': (1, []),
  'jobs list': (0, ['status', 'scope']),
  'backup status': (0, []),
};

String _game(String input) {
  if (!isTid(input))
    throw const PublishingException('Supply the game’s 13-character ID.');
  return input;
}

Future<String?> _rules(ReleaseBuild build, ArgResults opts) async {
  final worker = build.worker;
  if (worker == null || !hasRules(worker)) return null;
  return verifyRules(
    build.files[worker['rules'] ?? worker['module']]!,
    opts.option('rules-validator'),
  );
}

Future<void> _browser(Uri url, bool manual) async {
  stderr.writeln('Open this authorization URL in a browser on this machine.');
  stderr.writeln(url);
  if (manual || !url.isScheme('https') || Platform.isWindows) return;
  try {
    await Process.start(Platform.isMacOS ? 'open' : 'xdg-open', [
      url.toString(),
    ], mode: ProcessStartMode.detached);
  } on ProcessException {
    /* The URL is visible above. */
  }
}

Future<Json> _developer(
  String command,
  List<String> args,
  ArgResults opts,
  Context context,
  http.Client client,
) async {
  final state = await CliState.open(context);
  final store = SessionFile(state.credentials);
  final db = state.db;
  try {
    final oauthClient = oauth(
      store,
      Uri.parse('http://127.0.0.1${OAuthLoopback.path}'),
      transport: client,
    );
    final saved = await store.read();
    if (command == 'logout') {
      if (saved != null) await oauthClient.revoke(saved);
      return {'signedOut': true};
    }
    if (command == 'login') {
      if (saved != null)
        throw const PublishingException(
          'Run livefire logout before switching accounts.',
        );
      final active = await login(
        store,
        args.single.trim(),
        transport: client,
        open: (url) => _browser(url, opts.flag('no-browser')),
      );
      return identity(active);
    }
    if (saved == null)
      throw const PublishingException('Run livefire login <handle> first.');
    final manager = OAuthSessionManager(oauthClient, sub: saved.sub);
    final active = await manager.getSession();
    if (!validDid(active.sub))
      throw const PublishingException(
        'This gateway does not support the publisher’s DID.',
      );
    if (command == 'whoami') {
      final who = identity(active);
      try {
        final profile = await HttpIdentityResolver(
          httpClient: client,
        ).resolve(active.sub).timeout(const Duration(seconds: 8));
        if (profile.handle != 'handle.invalid') who['handle'] = profile.handle;
      } catch (_) {
        /* The verified DID and PDS are sufficient. */
      }
      return who;
    }
    final repo = ReleaseRepository(
      HubCredentials.delegated(did: active.sub, pdsUrl: Uri.parse(active.pds)),
      client,
      PublisherTransport(client, manager, active.sub),
    );
    final publisher = ReleasePublisher(
      repo,
      gateway: context.gateway,
      publisherOrigin: context.publisher,
      assetDid: context.assetDid!,
      client: client,
    );
    if (command == 'status') {
      final game = _game(args.single);
      final current = await repo.read(catalogCollection, game);
      final draft = db.select(
        'SELECT release FROM previews WHERE owner=? AND game=? ORDER BY rowid DESC LIMIT 1',
        [repo.did, game],
      ).firstOrNull;
      Json? preview;
      if (draft != null) {
        try {
          preview = await publisher.describe(game, draft['release'] as String);
        } catch (error) {
          preview = {'error': message(error), 'release': draft['release']};
        }
      }
      return {
        'game': game,
        'did': repo.did,
        'published': current != null,
        'listing': current,
        'preview': preview,
      };
    }
    if (command == 'unpublish') {
      final cid = opts.option('expect-cid');
      if (!opts.flag('yes') || cid == null || !validRecordCid(cid)) {
        throw const PublishingException(
          'Use --yes and --expect-cid with the current listing CID from status.',
        );
      }
      return await publisher.unpublish(_game(args.single), cid);
    }
    if (command == 'preview') {
      final selection = await readBuild(args.single);
      final build = selection.build;
      final profile = await _rules(build, opts);
      final selected = opts.option('game');
      final game = selected != null
          ? _game(selected)
          : db.select('SELECT game FROM projects WHERE owner=? AND folder=?', [
                      repo.did,
                      selection.root,
                    ]).firstOrNull?['game']
                    as String? ??
                tid();
      final current = await repo.read(catalogCollection, game);
      db.execute('INSERT OR REPLACE INTO projects VALUES(?,?,?)', [
        repo.did,
        selection.root,
        game,
      ]);
      final draft = await publisher.preview(
        build,
        game,
        (current?['value'] as Json?)?['build'] as Json?,
        (note) {
          if (!opts.flag('json')) stderr.writeln(note);
        },
      );
      db.execute('INSERT OR REPLACE INTO previews VALUES(?,?,?,?,?)', [
        repo.did,
        game,
        draft['release'],
        object(draft['ref'])['cid'],
        current?['cid'],
      ]);
      return {...draft, 'public': true, if (profile != null) 'rules': profile};
    }
    if (!opts.flag('yes'))
      throw const PublishingException(
        'Review the public preview, then confirm publication with --yes.',
      );
    final key = args.single;
    if (!buildKey.hasMatch(key))
      throw const PublishingException('Supply the 32-character release ID.');
    final selected = opts.option('game');
    final drafts = selected == null
        ? db.select('SELECT * FROM previews WHERE owner=? AND release=?', [
            repo.did,
            key,
          ])
        : db.select(
            'SELECT * FROM previews WHERE owner=? AND release=? AND game=?',
            [repo.did, key, _game(selected)],
          );
    if (drafts.length != 1) {
      throw PublishingException(
        drafts.isEmpty
            ? 'Run preview for this release before publishing.'
            : 'Specify --game to select the listing.',
      );
    }
    return await publisher.promote(
      drafts.single,
      name: opts.option('name')?.trim(),
      tagline: opts.option('tagline')?.trim(),
    );
  } on OAuthSessionRevokedException {
    throw const PublishingException(
      'Repository authorization expired. Run livefire login.',
    );
  } finally {
    state.close();
  }
}

/// Runs a Livefire command and returns its process exit code.
Future<int> run(List<String> arguments) async {
  final parser = ArgParser();
  for (final flag in ['json', 'no-browser', 'yes', 'help', 'check']) {
    parser.addFlag(flag, negatable: false, abbr: flag == 'help' ? 'h' : null);
  }
  for (final option in [
    'context',
    'config',
    'client',
    'handle',
    'game',
    'name',
    'tagline',
    'expect-cid',
    'rules-validator',
    'status',
    'scope',
  ]) {
    parser.addOption(option);
  }
  final bool json = arguments.contains('--json');
  final client = http.Client();
  try {
    final opts = parser.parse(arguments);
    final rest = opts.rest;
    if (rest.isEmpty || opts.flag('help')) {
      stdout.writeln(usage);
      return 0;
    }
    final operator = rest.first == 'admin';
    final parts = operator ? rest.skip(1).toList() : rest;
    final group = operator ? _admin : _dev;
    final verb = group.keys.where((name) {
      final words = name.split(' ');
      return parts.length >= words.length &&
          parts.take(words.length).join(' ') == name;
    }).firstOrNull;
    if (verb == null)
      throw const PublishingException('Unknown command. Run livefire --help.');
    final args = parts.skip(verb.split(' ').length).toList();
    final (count, flags) = group[verb]!;
    if (args.length != count)
      throw const PublishingException(
        'Invalid arguments. Run livefire --help.',
      );
    for (final option in opts.options) {
      if (opts.wasParsed(option) &&
          !['json', 'context', 'config', ...flags].contains(option)) {
        throw PublishingException('--$option is unavailable for this command.');
      }
    }
    final localCheck =
        verb == 'check' &&
        !opts.wasParsed('context') &&
        !opts.wasParsed('config');
    final agent = verb == 'agent publish';
    final useAgentDefaults =
        agent && !opts.wasParsed('context') && !opts.wasParsed('config');
    final context = localCheck || useAgentDefaults
        ? null
        : await Context.load(
            opts.option('context'),
            opts.option('config'),
            admin: operator,
          );
    final Json result;
    if (verb == 'check') {
      final selection = await readBuild(args.single);
      final build = selection.build;
      final profile = await _rules(build, opts);
      result = {...build.report(), if (profile != null) 'rules': profile};
    } else if (agent) {
      result = await publishAgentRecord(
        args.single,
        client: client,
        gateway: context?.gateway ?? Uri.parse(agentGatewayOrigin),
        publisher: context?.publisher ?? Uri.parse(agentPublisherOrigin),
        check: opts.flag('check'),
        clientUrl: opts.option('client') == null
            ? null
            : Uri.parse(opts.option('client')!),
        handle: opts.option('handle'),
        show: (url) {
          stderr.writeln(
            'Open this link in your browser to approve the record.',
          );
          stderr.writeln(url);
        },
      );
    } else if (operator) {
      final admin = Admin(context!, client);
      result = switch (verb) {
        'health' => await admin.health(),
        'game inspect' => await admin.inspect(args.single),
        'jobs list' => await admin.jobs(
          status: opts.option('status'),
          scope: opts.option('scope'),
        ),
        'backup status' => await admin.backups(),
        _ => throw StateError('Unknown operator command.'),
      };
    } else {
      result = await _developer(verb, args, opts, context!, client);
    }
    final output = {...?context?.label, ...result};
    if (json)
      stdout.writeln(jsonEncode(output));
    else {
      for (final item in output.entries) {
        final value = item.value;
        stdout.writeln(
          '${item.key.padRight(14)}${value is Map || value is List ? const JsonEncoder.withIndent('  ').convert(value) : value}',
        );
      }
    }
    return result['ok'] == false ? 2 : 0;
  } catch (error) {
    final text = error is OAuthException
        ? 'AT Protocol authorization failed. Check the handle and try again.'
        : message(error);
    final detail = error is PublishingException ? error.detail : null;
    if (json)
      stdout.writeln(
        jsonEncode({'error': text, if (detail != null) 'detail': detail}),
      );
    else {
      stderr.writeln(text);
      if (detail?['preview'] != null) stderr.writeln(detail!['preview']);
    }
    return 1;
  } finally {
    client.close();
  }
}
