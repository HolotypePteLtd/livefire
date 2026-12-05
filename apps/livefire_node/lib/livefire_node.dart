import 'dart:convert';
import 'dart:io';

import 'package:livefire_server/livefire_server.dart';

import 'src/node_config.dart' show NodeConfig, NodeIdent;

export 'src/node_config.dart';

/// A started node: the listener plus the platform store that must be
/// closed with it.
class NodeProcess {
  NodeProcess({
    required this.listener,
    required this.platform,
    this.ident,
    this.repoWriter,
    this.hub,
  });
  final RoomsListener listener;
  final PlatformStore platform;

  /// The guest identity ladder, when the config enabled it — closed
  /// with the process.
  final GuestIdentityApi? ident;

  /// The guest repo writer (world writes), when identity is enabled —
  /// its HTTP client is closed with the process (review §3: the stock
  /// binary closes the repo client during shutdown).
  final GuestRepoWriter? repoWriter;

  /// The games hub (directory + firehose consumer + `/hub/`), when the
  /// config enabled it — its firehose is stopped with the process.
  final GamesHub? hub;

  int get port => listener.port;
}

/// Wires a complete rooms node from a validated [config]: supervisor (with
/// the relay template and, when supplied, a [physicsBackendFactory]
/// for physics rooms), SQLite store in the data dir, control-plane API,
/// the developer panel (`/panel`, when admins are configured) and the
/// single multi-room listener — plus, when `auth.providers` includes
/// `atproto`, the OAuth client provider and the DID profile service
/// (`docs/identity.md`). Returns the started listener.
///
/// **Persistence mode (automatic):** room RUNTIME state always lives in
/// the node's SQLite file. The PLATFORM half — panel admins, API keys,
/// scopes, counters, audit log — lives in SQLite too, unless
/// `SUPABASE_URL` + `SUPABASE_SECRET_KEY` are set in the environment:
/// then it moves to the shared Supabase Postgres (via Kong + the
/// service key), `adminDids` seeds `panel_admins` once, and the panel
/// gains admin management, scoped keys and the audit log.
Future<NodeProcess> startNode(
  NodeConfig config, {
  PhysicsBackend Function()? physicsBackendFactory,
}) async {
  final dataDir = Directory(config.dataDir);
  if (!await dataDir.exists()) {
    await dataDir.create(recursive: true);
  }
  final store = NodeStore.open('${config.dataDir}/rooms.db');
  // Reverse-proxy awareness for throttling: only peers listed here (or
  // '*' for any direct proxy) may supply X-Forwarded-For.
  final trustedProxies = config.trustedProxies.toSet();
  // utf8: the secret may hold non-ASCII bytes (his 526f630
  // hardening) — codeUnits would split them into surrogates.
  final tokens = JoinTokens(utf8.encode(config.nodeSecret),
      defaultTtl: Duration(seconds: config.joinTokenTtlSeconds));

  // Platform persistence: Postgres when the Supabase env pair is set,
  // otherwise the node's own SQLite — byte-for-byte the old behavior.
  final supabase = await SupabasePlatformStore.fromEnvironment(
    bootstrapKeys: config.apiKeys,
    seedAdminDids: config.adminDids,
  );
  final PlatformStore platform;
  if (supabase != null) {
    platform = supabase;
    stdout.writeln(
        'rooms-node: platform data in Supabase Postgres (${supabase.seededAdmins ? 'adminDids seeded' : 'admins already in database'}); room runtime stays in SQLite');
  } else {
    store.seedApiKeys(config.apiKeys);
    platform = SqlitePlatformStore(store, adminDids: config.adminDids);
  }

  // Guest identity ladder state — declared early because the atproto
  // provider's linking hook closes over `ident` (assigned below, after
  // the custody key is read; no OAuth flow can complete before then).
  final NodeIdent? identConfig = config.ident;
  GuestIdentityApi? ident;
  WorldApi? world;
  GuestRepoWriter? repoWriter;
  GuestCredentialRotator? credentialRotation;
  GamesHub? hub;

  // AT Protocol identity (optional provider): the node is a confidential
  // OAuth client; DID-bearing join tokens carry the verified identity.
  AtprotoAuthProvider? atproto;
  ProfileService? profiles;
  final identityIndex = RoomIdentityIndex();
  final atprotoConfig = config.auth.atprotoEnabled
      ? config.auth.atproto
      : null;
  if (atprotoConfig != null) {
    atproto = AtprotoAuthProvider(
      publicBaseUrl: config.publicBaseUrl,
      keys: await NodeClientKeys.fromJwkFile(atprotoConfig.jwksPath),
      tokens: tokens,
      clientName: atprotoConfig.clientName,
      identityResolver: NodeAtprotoResolver(
        entrywayUrl: atprotoConfig.entrywayUrl,
        plcDirectoryUrl: atprotoConfig.plcDirectoryUrl,
      ),
      // Match events as public records (docs/shareable-rooms.md §7):
      // only a node that enabled publishEvents asks players for the
      // repo-write scope; every other node keeps read-only sign-in.
      repoWriteScope: config.publishEvents.enabled,
      // Identity linking: after a successful OAuth panel sign-in, a
      // linked bluesky DID also resumes its guest DID (gs_ session).
      // The closure reads `ident` lazily — it is wired a few lines
      // below, before any flow can complete.
      panelGuestResume: identConfig?.linkBlueskyGuests == true
          ? (did) async {
              // `ident` is assigned a few lines below, before the
              // listener starts; if identity failed to wire, resume
              // is simply absent rather than fatal.
              final api = ident;
              if (api == null) return null;
              return api.resumeLinkedGuest(did);
            }
          : null,
    );
    profiles = ProfileService(store: store);
  }

  Map<String, dynamic>? profileLookup(String roomKey, String peerId) {
    final did = identityIndex.didOf(roomKey, peerId);
    return did == null ? null : profiles?.profileOf(did);
  }

  final factories = <AuthorityFactory>[
    RelayAuthorityFactory(
      creatorVerify: (roomKey, token) =>
          tokens.verify(token, roomKey: roomKey, now: DateTime.now().toUtc()),
      profileLookup: profileLookup,
    ),
    if (config.physics && physicsBackendFactory != null)
      MovementAuthorityFactory(
        physicsBackendFactory,
        creatorVerify: (roomKey, token) =>
            tokens.verify(token, roomKey: roomKey, now: DateTime.now().toUtc()),
        profileLookup: profileLookup,
      ),
  ];
  final supervisor = RoomSupervisor(
    factories: factories,
    maxRooms: config.limits.maxRooms,
    maxReservedCapacity: config.limits.maxReservedCapacity,
    idleTtl: Duration(seconds: config.limits.idleTtlSeconds),
  )..startTicker(hz: 60);
  final api = ControlPlaneApi(
    supervisor: supervisor,
    store: store,
    platform: platform,
    tokens: tokens,
    publicBaseUrl: config.publicBaseUrl,
    joinTokenTtl: Duration(seconds: config.joinTokenTtlSeconds),
  );
  // Guest identity ladder (/ident/*): device accounts on the node's
  // PDS + client-held recovery keys (docs/identity.md). Off unless the
  // `ident` block is present in the config. The same block enables the
  // shared-world backend (/v1/world/*): its writes commit to the
  // player's repo on that PDS via the stored guest credentials.
  if (identConfig != null) {
    // Custody (docs/identity.md): guest PDS passwords are encrypted at
    // rest with an operator key from the environment — never the
    // database. A missing/invalid key fails the node CLOSED, before
    // anything can store a plaintext credential.
    final cipher = CredentialCipher.fromEnvironment();
    // The repo writer the world API uses as the guest is also the token
    // source for the guest's OWN access token (refresh → password →
    // admin reset); it is built before the identity API so both share it.
    repoWriter = GuestRepoWriter(pdsUrl: Uri.parse(identConfig.pdsUrl));
    ident = GuestIdentityApi(
      platform: platform,
      tokens: tokens,
      store: store,
      supervisor: supervisor,
      // serviceKey = the PDS admin password: the host mints one
      // single-use invite code per guest account with it (the only
      // creation path a stock reference PDS offers) and persists the
      // generated guest password for later repo writes.
      guests: HttpGuestAccountHost(
        pdsUrl: Uri.parse(identConfig.pdsUrl),
        serviceKey: identConfig.serviceKey,
      ),
      publicBaseUrl: config.publicBaseUrl,
      handleDomain: identConfig.handleDomain,
      nonceTtl: Duration(seconds: identConfig.nonceTtlSeconds),
      sessionTtl: Duration(seconds: identConfig.sessionTtlSeconds),
      throttle: IpThrottle(
        maxPerWindow: config.limits.connectionsPerIpPerMinute,
      ),
      trustedProxies: trustedProxies,
      cipher: cipher,
      linkEnabled: identConfig.linkBlueskyGuests,
      tokenIssuer: GuestTokenIssuer(
        repo: repoWriter,
        cipher: cipher,
        // serviceKey doubles as the admin password for the last tier.
        adminPassword: identConfig.serviceKey,
        log: (message) => stderr.writeln('rooms-node: ident: $message'),
      ),
    );
    world = WorldApi(
      platform: platform,
      tokens: tokens,
      store: store,
      supervisor: supervisor,
      repoWriter: repoWriter,
      publicBaseUrl: config.publicBaseUrl,
      joinTokenTtl: Duration(seconds: config.joinTokenTtlSeconds),
      cipher: cipher,
    );
    // Internal admin operation: reset a guest's PDS password and
    // re-store it encrypted (panel route + SDK method).
    credentialRotation = GuestCredentialRotator(
      platform: platform,
      repoWriter: repoWriter,
      cipher: cipher,
    );
  }

  // The games hub (`/v1/games`, `/v1/activity`, `/hub/`): the node consumes
  // the repository firehose and indexes catalog records into its own store
  // (docs/games_hub.md). The records it sees live on the ident block's PDS,
  // which is where their cover art is fetched from.
  final hubConfig = config.hub;
  if (hubConfig != null) {
    final firehose = Uri.parse(hubConfig.firehoseUrl);
    final source = Uri.parse(
      identConfig?.pdsUrl ??
          firehose
              .replace(
                scheme: firehose.scheme == 'wss' ? 'https' : 'http',
                path: '/',
                query: '',
                fragment: '',
              )
              .toString(),
    );
    hub = GamesHub.open(
      store: store,
      supervisor: supervisor,
      firehoseUrl: firehose,
      source: source,
      docsUrl: hubConfig.docsUrl,
      log: (message) => stderr.writeln('rooms-node: hub: $message'),
    );
  }

  // The developer panel: same-origin at /panel, atproto sign-in, admins
  // from the platform store. Constructed even when disabled (no admins
  // or guest-only auth) so the page itself can say "panel disabled".
  final panel = PanelApi(
    store: store,
    platform: platform,
    supervisor: supervisor,
    tokens: tokens,
    atproto: atproto,
    credentialRotation: credentialRotation,
    trustedProxies: trustedProxies,
  );

  final listener = RoomsListener(
    supervisor: supervisor,
    api: api,
    store: store,
    tokens: tokens,
    tokenLedger: store,
    originGate: OriginGate(config.allowedOrigins),
    throttle: IpThrottle(
      maxPerWindow: config.limits.connectionsPerIpPerMinute,
    ),
    trustedProxies: trustedProxies,
    atproto: atproto,
    panel: panel,
    ident: ident,
    world: world,
    hub: hub?.api,
    onPeerAttached: atproto == null
        ? null
        : (room, peer) {
            final did = peer.identity;
            if (did == null) return;
            identityIndex.set(room.key, peer.id, did);
            profiles?.ensure(
              did,
              pds: atproto?.pdsOf(did),
              hub: room.hub,
            );
          },
  );
  await listener.start(port: config.listen.port, address: config.listen.address);
  return NodeProcess(
    listener: listener,
    platform: platform,
    ident: ident,
    repoWriter: repoWriter,
    hub: hub,
  );
}

/// Stops a node started by [startNode]: stops accepting, drains every room
/// (peers see close code `1001`), closes the store and the platform
/// store.
Future<void> stopNode(NodeProcess node) async {
  final supervisor = node.listener.supervisor;
  final store = node.listener.store;
  await node.listener.close();
  await supervisor.close();
  store.close();
  await node.hub?.close();
  await node.ident?.close();
  await node.repoWriter?.close();
  await node.platform.close();
}
