import 'dart:convert';
import 'dart:io';

String _read(String path) => File(path).readAsStringSync();

String _plainMarkdown(String path) => _read(path)
    .replaceFirst(RegExp(r'^---\n[\s\S]*?\n---\n'), '')
    .split('\n')
    .where((line) => !RegExp(r'^import\s|^</?\w+.*>\s*$').hasMatch(line))
    .join('\n')
    .trim();

void generateAgentFiles(Directory site) {
  final docs = '${site.path}/src/content/docs/docs';
  final repositoryDocs = '${site.parent.parent.path}/docs';
  final sections = [
    ('Overview', _plainMarkdown('$docs/index.mdx')),
    ('Publish a game', _plainMarkdown('$docs/games-hub.md')),
    ('Detailed guide', _plainMarkdown('$docs/detailed-guide.md')),
    ('Glossary', _plainMarkdown('$docs/glossary.md')),
    (
      'Instant multiplayer server',
      _plainMarkdown('$docs/multiplayer-server.md'),
    ),
    ('Shared state rooms', _plainMarkdown('$docs/shared-state-rooms.md')),
    ('Physics rooms', _plainMarkdown('$docs/physics-rooms.md')),
    ('Player accounts', _plainMarkdown('$docs/accounts.md')),
    ('Identity ladder', _plainMarkdown('$docs/identity-ladder.md')),
    ('Where accounts live', _plainMarkdown('$docs/where-accounts-live.md')),
    ('How it works', _plainMarkdown('$docs/how-it-works.md')),
    ('Identity (reference page)', _plainMarkdown('$docs/identity.mdx')),
    (
      'Identity (repository document)',
      _plainMarkdown('$repositoryDocs/identity.md'),
    ),
    (
      'Wire protocol (reference page with frame table)',
      _plainMarkdown('$docs/protocol.mdx'),
    ),
    (
      'Writing a client in any language',
      _plainMarkdown('$docs/protocol-clients.mdx'),
    ),
    (
      'Wire protocol (repository document)',
      _plainMarkdown('$repositoryDocs/protocol.md'),
    ),
    ('Room templates (reference page)', _plainMarkdown('$docs/templates.mdx')),
    (
      'Room templates (repository document)',
      _plainMarkdown('$repositoryDocs/room_templates.md'),
    ),
    ('Rooms server HTTP API (reference page)', _plainMarkdown('$docs/api.mdx')),
    (
      'Rooms server HTTP API (repository document)',
      _plainMarkdown('$repositoryDocs/control_plane_api.md'),
    ),
    ('Developer panel', _plainMarkdown('$docs/panel.md')),
    ('Self-host Livefire', _plainMarkdown('$docs/self-hosting.md')),
    (
      'Sample self-hosted installation',
      _plainMarkdown('$docs/sample-installation.md'),
    ),
    (
      'RoomAuthority interface contract (spec)',
      _read('${site.path}/public/spec/room-authority.md'),
    ),
  ];
  final full = StringBuffer('''# Livefire — full documentation

> Single-file export of the Livefire docs site for text models.
> Source of truth: the Livefire repository (docs/, packages/, examples/).

## Contents

''');
  for (final (index, (title, _)) in sections.indexed) {
    full.writeln('${index + 1}. $title');
  }
  full.write('\n---\n\n');
  for (final (title, body) in sections) {
    full.write('# $title\n\n$body\n\n---\n\n');
  }
  final all = '${full.toString().trimRight()}\n';
  File('${site.path}/public/llms.txt').writeAsStringSync(_index);
  File('${site.path}/public/llms-full.txt').writeAsStringSync(all);
  stdout.writeln(
    'Wrote public/llms.txt (${utf8.encode(_index).length} bytes) and '
    'public/llms-full.txt (${utf8.encode(all).length} bytes).',
  );
}

const _index = r'''# Livefire

> Developers publishing a browser game on Livefire should start with the publishing guide.
> Game developers integrating rooms, chat, or physics should use the SDK guides.
> Livefire Server Admins deploying their own installation should use the self-hosting guides.

## Publish on Livefire

- [Publish a game](/docs/games-hub/) explains uploading, previewing, and releasing a browser game on Livefire.
- [Detailed guide](/docs/detailed-guide/) covers build requirements, hosted game features, records, and APIs.
- [Publisher accounts](/developers/publisher-accounts/) explains who owns a game listing and how to sign in.

## Self-host Livefire

- [Self-hosting guide](/docs/self-hosting/) covers deploying and managing your own node.
- [Sample installation](/docs/sample-installation/) shows how a self-hosted gateway connects to the Worker Runtime and how a game backend uses a Room API key.
- [Developer Panel](/docs/panel/) explains how Panel Admins manage a node and issue game API keys.

## SDK and reference

- [Docs home](/docs/) links to each path.
- [Glossary](/docs/glossary/) defines the roles, services, and publishing terms used in these guides.
- [Instant multiplayer server](/docs/multiplayer-server/): the one-page path from zero to a running multiplayer backend — run the demo, wire the SDK into your game (RoomAuthority → RoomServer → RoomClient), chat and moderation, the hosted node in preview (play.holotype.com.sg, API key on request), put the rooms server online (Docker/Caddy), create rooms from a settings file via the HTTP API, connect players with join tokens (audience: non-engineers).
- [Shared state rooms](/docs/shared-state-rooms/): the relay template — settings-file reference (playerKeys/roomKeys quotas), publish/publishRoom commands, reading replicated state.
- [Physics rooms](/docs/physics-rooms/): the physics template — colliders/spawn/movement/inputMapping config, the input command, server-simulated poses, anti-cheat.
- [Player accounts](/docs/accounts/): Bluesky (AT Protocol) sign-in as a server setting — JWKS keygen, node.json auth block, the /auth/start button, DID-bound bans and profiles.
- [Identity ladder](/docs/identity-ladder/): day-0 anonymous play with device accounts (anon-<6>.<domain> on your PDS via admin-minted invite codes — ident.serviceKey is the PDS admin password; generated guest passwords persist for repo writes), client-held ES256 recovery keys, the encrypted keystore (passphrase-optional trade-off), /ident/* routes, the app-level trust note, upgrade paths.
- [Where accounts live](/docs/where-accounts-live/): the four options — Bluesky's public services (default), self-hosted Jetstream (planned), self-hosted PDS, self-hosted auth — for readers new to AT Protocol.
- [How it works](/docs/how-it-works/): plain-words explanation — your code sets the rules, the server runs them — plus the fine print; replaced Concepts (URL /docs/concepts/ redirects here).
- [Wire protocol](/docs/protocol/): every frame, its fields, direction and semantics; message table plus the repository protocol document.
- [Writing a client in any language](/docs/protocol-clients/): the minimum wire contract for a rooms client — connect, join, input and acks, snapshots, resume — without an SDK.
- [Room templates](/docs/templates/): relay and physics template JSON config reference (schemas, quotas, input protocol).
- [Rooms server HTTP API](/docs/api/): the API's endpoints, bearer auth, one-time join tokens, error shapes, server v0 implementation notes — with the hosted preview base URL (https://play.holotype.com.sg).

## Machine-readable specs

- [rooms-protocol.json](/spec/rooms-protocol.json): the wire protocol as data — frames, fields, types, direction, required/optional, limits, close codes. Derived from room_hub.dart and cross-checked at build time.
- [room-authority.md](/spec/room-authority.md): the exact interface contract a game implements (RoomAuthority + RoomSocialAuthority) — every method, when the hub calls it, invariants.
- [llms-full.txt](/llms-full.txt): everything above as one plain-markdown file.

## Landing

- [Home](/): player directory of currently published games.
- [Developers](/developers/): publish a browser game, start an idea, or choose multiplayer, physics, shared state, chat, and player identity guides.
''';
