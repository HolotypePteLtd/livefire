import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:livefire/engine.dart';

import '../ident/credential_cipher.dart';
import '../ident/guest_identity.dart';
import '../ident/guest_repo.dart';
import '../join_tokens.dart';
import '../node_store.dart';
import '../platform_store.dart';
import '../room_supervisor.dart';
import 'atlas_png.dart';

part 'atlas_routes.dart';

/// The `/v1/world/*` surface: the shared-world demo backend
/// (`docs/identity.md` → guest identity ladder; the layout spec lives
/// in [WorldLayout], shared with the client).
///
/// Atlas uploads exchange the guest session for a scoped five-minute grant.
/// Other mutations and event reads use a `gs_` guest-session bearer.
/// Public routes include
/// `GET /world/plots` (the public assignment map). Writes go through
/// the platform store's atomic guards and are committed to the
/// PLAYER's repo on the PDS via the stored guest credentials before
/// they are indexed — so the event log only ever references records
/// that exist (a rare lost race can orphan a record; the fold
/// tolerates it).
///
/// Routes:
/// - `POST /v1/world/atlas/begin {plotI, plotJ, regions}`
/// - `POST /v1/world/atlas/upload` with the grant and raw image/png
/// - `POST /v1/world/claim {plotI, plotJ}`
/// - `POST /v1/world/object {plotI, plotJ, triCount, x, y, z, yawDeg,
///   meshBase64}`
/// - `GET  /v1/world/plots` (public)
/// - `GET  /v1/world/events?after=SEQ&limit=`
/// - `POST /v1/world/room` (create-or-return today's shared room)
class WorldApi {
  WorldApi({
    required this.platform,
    required this.tokens,
    required this.store,
    required this.supervisor,
    required this.repoWriter,
    required this.publicBaseUrl,
    required this.cipher,
    this.joinTokenTtl = const Duration(minutes: 15),
    this.buildRateLimit = WorldLayout.maxBuildEventsPerMinute,
    this.clock = _systemClock,
  });

  final PlatformStore platform;
  final JoinTokens tokens;
  final NodeStore store;
  final RoomSupervisor supervisor;
  final GuestRepoWriter repoWriter;

  /// Guest credential custody: decrypts the stored PDS password with
  /// the operator key (`LIVEFIRE_CREDENTIALS_KEY`) when a repo write
  /// needs a session. Required — there is no plaintext mode.
  final CredentialCipher cipher;

  /// Public base URL (`wss://…/play/<roomKey>` derives from it).
  final String publicBaseUrl;
  final Duration joinTokenTtl;

  /// Build events per rolling minute per DID (spec cap; in-process).
  final int buildRateLimit;

  /// Request-body ceiling for every world route: checked from the
  /// declared Content-Length BEFORE the body is buffered (and enforced
  /// again on the actual read for chunked requests). Generously above
  /// the 2 MiB mesh limit's base64 form plus envelope.
  static const int maxBodyBytes = 4 * 1024 * 1024;
  final DateTime Function() clock;

  final _atlasUploads = <String, _AtlasUpload>{};
  final _atlasWriters = <String>{};
  final _buildEvents = <String, List<DateTime>>{};

  /// The stable idempotency key every world write carries: client
  /// supplied when present (validated: 8-128 chars of [A-Za-z0-9_-],
  /// which is also atproto-rkey-safe), else server generated. The key
  /// is the atproto record rkey AND the index dedup key — a retry
  /// after a PDS-success/index-failure re-writes the same record and
  /// replays the original event instead of duplicating either.
  static final _operationIdPattern = RegExp(r'^[A-Za-z0-9_-]{8,128}$');

  (String?, String?) _operationId(Map<String, dynamic> body) {
    final supplied = body['operationId'];
    if (supplied == null) {
      return ('op_${GuestIdentityApi.generateSecret(25)}', null);
    }
    if (supplied is! String || !_operationIdPattern.hasMatch(supplied)) {
      return (null, 'operationId must be 8-128 chars of A-Za-z0-9_-');
    }
    return (supplied, null);
  }

  static DateTime _systemClock() => DateTime.now().toUtc();

  DateTime _now() => clock().toUtc();

  // ---- HTTP surface ---------------------------------------------------------

  Future<bool> handle(HttpRequest request) async {
    try {
      if (request.method == 'OPTIONS') {
        _cors(request);
        request.response.statusCode = 204;
        await request.response.close();
        return true;
      }
      final path = request.uri.path;
      if (path == '/v1/world/atlas/begin' && request.method == 'POST') {
        await _withSession(request, _beginAtlas);
        return true;
      }
      if (path == '/v1/world/atlas/upload' && request.method == 'POST') {
        await _uploadAtlas(request);
        return true;
      }
      if (path == '/v1/world/plots' && request.method == 'GET') {
        await _plots(request);
        return true;
      }
      if (path == '/v1/world/claim' && request.method == 'POST') {
        await _withSession(request, _claim);
        return true;
      }
      if (path == '/v1/world/object' && request.method == 'POST') {
        await _withSession(request, _object);
        return true;
      }
      if (path == '/v1/world/events' && request.method == 'GET') {
        await _withSession(request, _events);
        return true;
      }
      if (path == '/v1/world/room' && request.method == 'POST') {
        await _withSession(request, _room);
        return true;
      }
      return false;
    } on GuestRepoException catch (error) {
      // The PDS round trip failed: nothing was indexed (claim) or the
      // object was committed but not indexed on a rare later guard
      // loss. The operator surface gets the exact reason.
      stderr.writeln('rooms-node: /v1/world PDS write failed: $error');
      try {
        await _error(request, 502, 'pds_unavailable', error.message);
      } catch (_) {}
      return true;
    } catch (error) {
      stderr.writeln('rooms-node: /v1/world failed: $error');
      try {
        await _error(request, 500, 'internal', 'internal error');
      } catch (_) {}
      return true;
    }
  }

  Future<void> _withSession(
    HttpRequest request,
    Future<void> Function(HttpRequest, String did) route,
  ) async {
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    final token = header != null && header.startsWith('Bearer ')
        ? header.substring(7).trim()
        : '';
    if (token.isEmpty) {
      await _error(request, 401, 'unauthorized', 'missing gs_ session');
      return;
    }
    final check = tokens.verifyGuestSession(token, now: _now());
    if (!check.ok) {
      await _error(
          request, 401, 'unauthorized', 'guest session ${check.problem!.name}');
      return;
    }
    await route(request, check.session!.did);
  }

  // ---- POST /claim ----------------------------------------------------------

  Future<void> _claim(HttpRequest request, String did) async {
    final body = await _jsonBody(request);
    if (body == null) return;
    final plotI = _int(body, 'plotI');
    final plotJ = _int(body, 'plotJ');
    if (plotI == null || plotJ == null) {
      await _error(request, 400, 'invalid_request',
          'plotI and plotJ are required integers');
      return;
    }
    if (!WorldLayout.plotExists(plotI, plotJ)) {
      await _error(request, 400, 'plot_not_exists',
          'plots with max(|i|,|j|) <= 1 do not exist (town square)');
      return;
    }
    final (operationId, opProblem) = _operationId(body);
    if (operationId == null) {
      await _error(request, 400, 'invalid_request', opProblem!);
      return;
    }

    // A KNOWN operation key is a retry: idempotency outranks the
    // read-only guards below (a duplicate of your own claim replays
    // instead of colliding with yourself).
    final replaying = await platform.worldOperationSeq(operationId) != null;

    // Read-only pre-checks keep the common failures off the PDS.
    if (!replaying && await platform.worldPlotAt(plotI, plotJ) != null) {
      await _error(request, 409, 'plot_taken', 'that plot is already claimed');
      return;
    }
    if (!replaying && await platform.worldPlotOf(did) != null) {
      await _error(request, 409, 'already_own_plot',
          'v1 allows one plot per player');
      return;
    }
    final credential = await platform.guestCredentialFor(did);
    if (credential == null) {
      await _error(request, 404, 'no_guest_credential',
          'world writes require a device account on this node');
      return;
    }
    final credentialPassword = cipher.decrypt(did, credential.password);

    // Commit the plot record to the player's repo.
    final claimedAt = _now();
    final session = await repoWriter.createSession(
      handle: credential.handle,
      password: credentialPassword,
    );
    // Deterministic rkey = operationId: a retry re-writes the SAME
    // record (reconciliation), never a duplicate.
    final record = await repoWriter.createRecord(
      session.accessJwt,
      did: session.did,
      collection: 'dev.livefire.world.plot',
      rkey: operationId,
      record: {
        'plotI': plotI,
        'plotJ': plotJ,
        'did': did,
        'claimedAt': claimedAt.toIso8601String(),
      },
    );

    // Index (guards re-checked atomically; a lost race can only orphan
    // the record above, never double-claim). The operation key makes a
    // retry replay the original event instead of appending again.
    final result = await platform.claimWorldPlot(
      did: did,
      plotI: plotI,
      plotJ: plotJ,
      operationKey: operationId,
      payload: {
        'plotI': plotI,
        'plotJ': plotJ,
        'did': did,
        'claimedAt': claimedAt.toIso8601String(),
        'recordUri': record.uri,
        'recordCid': record.cid,
      },
    );
    if (!result.ok) {
      await _error(request, 409, result.code ?? 'conflict',
          'plot claim conflict (${result.code})');
      return;
    }
    if (result.deduplicated) {
      // The original committed outcome, replayed.
      final original = await platform.worldEventAt(result.seq!);
      await _json(request, 200, {
        'status': 'ok',
        'deduplicated': true,
        ...?original?.payload,
        'seq': result.seq,
      });
      return;
    }
    await _json(request, 201, {
      'status': 'ok',
      'plotI': plotI,
      'plotJ': plotJ,
      'did': did,
      'claimedAt': claimedAt.toIso8601String(),
      'recordUri': record.uri,
      'recordCid': record.cid,
      'seq': result.seq,
    });
  }

  // ---- POST /object ---------------------------------------------------------

  Future<void> _object(HttpRequest request, String did) async {
    final body = await _jsonBody(request);
    if (body == null) return;
    final plotI = _int(body, 'plotI');
    final plotJ = _int(body, 'plotJ');
    final triCount = _int(body, 'triCount');
    final x = _int(body, 'x');
    final y = _int(body, 'y');
    final z = _int(body, 'z');
    final yawDeg = _int(body, 'yawDeg');
    final meshBase64 = body['meshBase64'];
    if (plotI == null ||
        plotJ == null ||
        triCount == null ||
        x == null ||
        y == null ||
        z == null ||
        yawDeg == null ||
        meshBase64 is! String) {
      await _error(request, 400, 'invalid_request',
          'plotI, plotJ, triCount, x, y, z, yawDeg and meshBase64 are required');
      return;
    }
    if (!WorldLayout.plotExists(plotI, plotJ)) {
      await _error(request, 400, 'plot_not_exists',
          'plots with max(|i|,|j|) <= 1 do not exist (town square)');
      return;
    }
    final (operationId, opProblem) = _operationId(body);
    if (operationId == null) {
      await _error(request, 400, 'invalid_request', opProblem!);
      return;
    }

    // Per-DID build rate (spec: <= 30/minute) — BEFORE the expensive
    // mesh work (architecture review: the throttle ran after decoding
    // and ownership checks): a caller hammering the endpoint spends
    // its budget immediately, whatever the payloads contain.
    if (!_allowBuildEvent(did)) {
      await _error(request, 429, 'build_rate_limited',
          'more than $buildRateLimit build events per minute');
      return;
    }

    // Mesh: decode + validate the exact format (magic, counts, index
    // bounds).
    List<int> meshBytes;
    try {
      meshBytes = base64Decode(meshBase64);
    } on FormatException {
      await _error(request, 400, 'mesh_invalid', 'meshBase64 is not base64');
      return;
    }
    if (meshBytes.length > WorldLayout.maxMeshBytes) {
      await _error(request, 413, 'mesh_too_large',
          'mesh blob exceeds ${WorldLayout.maxMeshBytes} bytes');
      return;
    }
    final WorldMesh mesh;
    try {
      mesh = WorldMesh.decode(meshBytes);
    } on WorldMeshException catch (error) {
      await _error(request, 400, 'mesh_invalid', error.message);
      return;
    }
    // triCount is client-declared in the record, but it must match the
    // blob the node actually validated + uploaded (the caps count the
    // verified value — a mismatching declaration is rejected, so the
    // cap arithmetic cannot be lied to).
    if (triCount != mesh.triCount) {
      await _error(request, 400, 'tri_count_mismatch',
          'triCount $triCount does not match the mesh (${mesh.triCount})');
      return;
    }
    // The TRANSFORMED mesh must sit inside the target plot: rotate
    // every vertex by yawDeg around the placement origin (mesh coords
    // are plot-local mm; world x/z are cm), translate, and require the
    // whole footprint on the plot's ground — not just the origin
    // (architecture review: '_object checks the claimed plot and
    // ownership but does not call WorldLayout.inPlot').
    if (!_meshInsidePlot(mesh, plotI, plotJ, x, z, yawDeg)) {
      await _error(request, 400, 'mesh_out_of_plot',
          'the transformed mesh extends outside plot ($plotI,$plotJ)');
      return;
    }

    final replaying = await platform.worldOperationSeq(operationId) != null;

    // Ownership pre-check (the atomic guard runs again below).
    final plot = await platform.worldPlotAt(plotI, plotJ);
    if (plot == null) {
      await _error(request, 404, 'not_found', 'that plot is not claimed');
      return;
    }
    if (!replaying && plot.did != did) {
      await _error(request, 403, 'not_owner', 'that plot belongs to another player');
      return;
    }
    final credential = await platform.guestCredentialFor(did);
    if (credential == null) {
      await _error(request, 404, 'no_guest_credential',
          'world writes require a device account on this node');
      return;
    }
    final credentialPassword = cipher.decrypt(did, credential.password);

    // Upload the mesh blob + commit the object record to the repo.
    final createdAt = _now();
    final session = await repoWriter.createSession(
      handle: credential.handle,
      password: credentialPassword,
    );
    final blob = await repoWriter.uploadBlob(session.accessJwt, meshBytes);
    final record = await repoWriter.createRecord(
      session.accessJwt,
      did: session.did,
      collection: 'dev.livefire.world.object',
      rkey: operationId,
      record: {
        r'$type': 'dev.livefire.world.object',
        // The typed reference makes the uploaded mesh a permanent, public
        // repo blob. Keep blobCid for existing event and record readers.
        'mesh': {
          r'$type': 'blob',
          'ref': {r'$link': blob.cid},
          'mimeType': blob.mimeType,
          'size': blob.size,
        },
        'plotI': plotI,
        'plotJ': plotJ,
        'triCount': triCount,
        'blobCid': blob.cid,
        'x': x,
        'y': y,
        'z': z,
        'yawDeg': yawDeg,
        'createdAt': createdAt.toIso8601String(),
      },
    );

    final result = await platform.addWorldObject(
      did: did,
      plotI: plotI,
      plotJ: plotJ,
      triCount: triCount,
      operationKey: operationId,
      payload: {
        'plotI': plotI,
        'plotJ': plotJ,
        'triCount': triCount,
        'x': x,
        'y': y,
        'z': z,
        'yawDeg': yawDeg,
        'blobCid': blob.cid,
        'recordUri': record.uri,
        'recordCid': record.cid,
        'createdAt': createdAt.toIso8601String(),
      },
    );
    if (!result.ok) {
      await _error(request, result.code == 'not_owner' ? 403 : 409,
          result.code ?? 'conflict',
          'object rejected (${result.code})');
      return;
    }
    if (result.deduplicated) {
      final original = await platform.worldEventAt(result.seq!);
      await _json(request, 200, {
        'status': 'ok',
        'deduplicated': true,
        ...?original?.payload,
        'seq': result.seq,
      });
      return;
    }
    await _json(request, 201, {
      'status': 'ok',
      'seq': result.seq,
      'plotI': plotI,
      'plotJ': plotJ,
      'triCount': triCount,
      'blobCid': blob.cid,
      'recordUri': record.uri,
      'recordCid': record.cid,
      'createdAt': createdAt.toIso8601String(),
    });
  }

  // ---- GET /plots ------------------------------------------------------------

  Future<void> _plots(HttpRequest request) async {
    final plots = await platform.listWorldPlots();
    await _json(request, 200, {
      'plots': [
        for (final plot in plots)
          {
            'plotI': plot.plotI,
            'plotJ': plot.plotJ,
            'did': plot.did,
            'claimedAt': plot.claimedAt.toIso8601String(),
            'objectCount': plot.objectCount,
            'triCount': plot.triCount,
          },
      ],
    });
  }

  // ---- GET /events -----------------------------------------------------------

  Future<void> _events(HttpRequest request, String did) async {
    final params = request.uri.queryParameters;
    final after = int.tryParse(params['after'] ?? '0') ?? 0;
    final limit = int.tryParse(params['limit'] ?? '100') ?? 100;
    final events = await platform.worldEventsAfter(after,
        limit: limit.clamp(1, 1000));
    await _json(request, 200, {
      'events': [
        for (final event in events)
          {
            'seq': event.seq,
            'did': event.did,
            'type': event.type,
            ...event.payload,
          },
      ],
      'lastSeq': events.isEmpty ? after : events.last.seq,
    });
  }

  // ---- POST /room ------------------------------------------------------------

  Future<void> _room(HttpRequest request, String did) async {
    // Deterministic per UTC day: everyone shares one room, idle-expired
    // rooms are recreated transparently.
    final day = _now().toIso8601String().substring(0, 10).replaceAll('-', '');
    final roomKey = 'world-$day';
    var stored = store.roomByKey(roomKey);
    if (stored == null || !stored.live) {
      final config = {
        'version': 1,
        'template': 'relay',
        'capacity': 64,
        'chat': true,
        'maxRows': 64,
        'totalBytes': 32768,
        'playerKeys': {
          'pose': {'maxBytes': 256, 'publishesPerSecond': 10},
        },
        'roomKeys': {
          'phase': {'maxBytes': 64, 'publishesPerSecond': 1},
        },
      };
      final creatorToken = 'ct_${GuestIdentityApi.generateSecret(24)}';
      supervisor.createRoom(
        template: 'relay',
        config: config,
        creatorToken: creatorToken,
        roomKey: roomKey,
      );
      stored = StoredRoom(
        roomId: 'rm_${GuestIdentityApi.generateSecret(8)}',
        roomKey: roomKey,
        template: 'relay',
        config: jsonEncode(config),
        creatorToken: creatorToken,
        status: 'live',
        createdAt: _now(),
      );
      store.insertRoom(stored);
    }
    final now = _now();
    final joinToken = tokens.mintJoin(
      roomKey,
      now: now,
      ttl: joinTokenTtl,
      did: did,
    );
    await _json(request, 200, {
      'status': 'ok',
      'roomId': stored.roomId,
      'roomKey': roomKey,
      'url': _roomUrl(roomKey).toString(),
      'joinToken': joinToken,
      'joinTokenExpiresAt': now.add(joinTokenTtl).toIso8601String(),
    });
  }

  Uri _roomUrl(String roomKey) {
    final base = Uri.parse(publicBaseUrl);
    return base.replace(
      scheme: base.scheme == 'https' ? 'wss' : 'ws',
      path: '/play/$roomKey',
    );
  }

  /// Whether the mesh, placed at world (x,z) cm and rotated by
  /// [yawDeg] degrees, keeps EVERY vertex on the ground of plot
  /// (i,j). Vertices are plot-local millimetres; rotation is about the
  /// placement origin, +Y up (yaw only).
  static bool _meshInsidePlot(
    WorldMesh mesh,
    int plotI,
    int plotJ,
    int x,
    int z,
    int yawDeg,
  ) {
    final radians = yawDeg * math.pi / 180;
    final cos = math.cos(radians);
    final sin = math.sin(radians);
    for (final vertex in mesh.vertices) {
      // mm -> cm, rotate, translate.
      final vx = vertex.x / 10.0;
      final vz = vertex.z / 10.0;
      final worldX = (x + vx * cos - vz * sin).round();
      final worldZ = (z + vx * sin + vz * cos).round();
      if (!WorldLayout.inPlot(worldX, worldZ, plotI, plotJ)) {
        return false;
      }
    }
    return true;
  }

  // ---- Build-rate window -------------------------------------------------------

  bool _allowBuildEvent(String did) {
    final cutoff = _now().subtract(const Duration(minutes: 1));
    final stamps = (_buildEvents[did] ?? [])
        .where((at) => at.isAfter(cutoff))
        .toList();
    if (stamps.length >= buildRateLimit) {
      _buildEvents[did] = stamps;
      return false;
    }
    stamps.add(_now());
    _buildEvents[did] = stamps;
    return true;
  }

  // ---- JSON / errors / CORS -----------------------------------------------------

  Future<void> _refuseOversize(HttpRequest request, int limit) async {
    _cors(request);
    request.response.statusCode = 413;
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    final body = utf8.encode(jsonEncode({
      'error': {'code': 'body_too_large', 'message': 'request body exceeds $limit bytes'},
    }));
    request.response.contentLength = body.length;
    request.response.persistentConnection = false;
    Socket? socket;
    try {
      socket = await request.response.detachSocket();
      socket.add(body);
      await socket.flush();
      await socket.close();
      // Give an in-flight sender time to receive the reply before closing
      // the read half. Discard pending input without retaining any buffers.
      await socket.drain<void>().timeout(const Duration(seconds: 1));
    } on Exception {
      // The sender closed the connection or continued past the drain window.
    } finally {
      socket?.destroy();
    }
  }

  Future<Map<String, dynamic>?> _jsonBody(HttpRequest request) async {
    // Bounded ingress (architecture review: 'the world handler buffers
    // request JSON before applying the decoded mesh limit'): refuse
    // oversized bodies from the DECLARED length without reading them,
    // and bound the read itself (chunked requests carry no length).
    // The refusal DETACHES the socket: dart:io will not send a
    // response over a request whose body was never consumed, so the
    // headers ride the detach and the size error is sent before
    // waiting for any remaining input.
    final declared = request.contentLength;
    if (declared > maxBodyBytes) {
      await _refuseOversize(request,maxBodyBytes);
      return null;
    }
    try {
      final builder = BytesBuilder(copy: false);
      await for (final chunk in request) {
        builder.add(chunk);
        if (builder.length > maxBodyBytes) {
          await _refuseOversize(request,maxBodyBytes);
          return null;
        }
      }
      final text = utf8.decode(builder.takeBytes());
      if (text.isEmpty) {
        await _error(request, 400, 'invalid_request', 'a JSON body is required');
        return null;
      }
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        await _error(request, 400, 'invalid_request', 'body must be an object');
        return null;
      }
      return decoded;
    } on FormatException {
      await _error(request, 400, 'invalid_request', 'body is not valid JSON');
      return null;
    }
  }

  int? _int(Map<String, dynamic> body, String key) {
    final value = body[key];
    // JSON true/false are ints in Dart's decoder — reject explicitly.
    if (value is bool || value is! int) return null;
    return value;
  }

  void _cors(HttpRequest request) {
    request.response.headers.set(
        HttpHeaders.accessControlAllowOriginHeader, '*');
    request.response.headers
        .set(HttpHeaders.accessControlAllowMethodsHeader, 'GET, POST');
    request.response.headers.set(
      HttpHeaders.accessControlAllowHeadersHeader,
      'Content-Type, Authorization',
    );
    request.response.headers
        .set(HttpHeaders.accessControlMaxAgeHeader, '600');
  }

  Future<void> _json(
    HttpRequest request,
    int status,
    Map<String, dynamic> body,
  ) async {
    _cors(request);
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    request.response.write(jsonEncode(body));
    await request.response.close();
  }

  Future<void> _error(
    HttpRequest request,
    int status,
    String code,
    String message,
  ) async {
    await _json(request, status, {
      'error': {'code': code, 'message': message},
    });
  }
}
