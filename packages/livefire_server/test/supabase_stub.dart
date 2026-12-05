import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// An in-test stand-in for the Supabase stack: an HTTP server speaking
/// the PostgREST RPC surface (`POST /rest/v1/rpc/<fn>`, `apikey` +
/// `Authorization` service-key headers) with the SAME semantics the
/// migration's SQL implements — keys (hash-only, scoped), counters,
/// admin guards, seeding marker, audit log.
///
/// Coverage split (see supabase/contract_test.sh for the other half):
/// this stub lets the Dart store and the panel be exercised end-to-end
/// without Kong; the contract tests prove the real SQL behind it
/// answers identically.
class FakeSupabase {
  FakeSupabase(this.serviceKey, {this.latency = Duration.zero});

  final String serviceKey;

  /// Injected per-call latency, for the never-block-the-response tests.
  final Duration latency;

  final _keys = <String, Map<String, dynamic>>{}; // id -> row
  final _admins = <String, Map<String, dynamic>>{}; // did -> row
  final _recoveryKeys = <String, Map<String, dynamic>>{}; // did -> row
  final _guestCredentials = <String, Map<String, dynamic>>{};
  final _identityLinks = <String, Map<String, dynamic>>{};
  var _idCounter = 0; // did -> row
  final _worldPlots = <String, Map<String, dynamic>>{}; // "i:j" -> row
  final _worldEvents = <Map<String, dynamic>>[]; // seq order
  var _worldSeq = 0;
  final _worldOps = <String, int>{}; // op key -> seq
  final _audit = <Map<String, dynamic>>[];
  bool _seededAdmins = false;
  HttpServer? _server;

  /// Every call: (function, args) — for request-shape assertions.
  final calls = <(String, Map<String, dynamic>)>[];

  String get origin =>
      'http://127.0.0.1:${_server!.port}'; // Kong is https in production

  Future<void> start() async {
    final server = _server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  // ---- Test helpers -------------------------------------------------------

  /// Inserts a key row directly (as if a previous node run created it).
  void addKey(
    String id, {
    required String label,
    required String keyHash,
    String keyPrefix = 'sk_direct',
    String? createdByDid,
    int? maxRooms,
    List<String>? templates,
    int roomsCreated = 0,
    int tokensMinted = 0,
    bool revoked = false,
  }) {
    _keys[id] = {
      'id': id,
      'label': label,
      'keyHash': keyHash,
      'keyPrefix': keyPrefix,
      'createdByDid': createdByDid,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'revokedAt': revoked ? DateTime.now().toUtc().toIso8601String() : null,
      'maxRooms': maxRooms,
      'templates': templates,
      'roomsCreated': roomsCreated,
      'tokensMinted': tokensMinted,
    };
  }

  void addAdmin(String did, {String? addedByDid, bool revoked = false}) {
    _admins[did] = {
      'did': did,
      'addedByDid': addedByDid,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'revokedAt': revoked ? DateTime.now().toUtc().toIso8601String() : null,
    };
  }

  // ---- The RPC surface ------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    if (request.method != 'POST' ||
        !request.uri.path.startsWith('/rest/v1/rpc/')) {
      _respond(request, 404, {'message': 'not found'});
      return;
    }
    if (request.headers.value('apikey') != serviceKey ||
        request.headers.value('authorization') != 'Bearer $serviceKey') {
      _respond(request, 401, {'message': 'Missing or incorrect apikey'});
      return;
    }
    final fn = request.uri.path.substring('/rest/v1/rpc/'.length);
    final body = await utf8.decoder.bind(request).join();
    Map<String, dynamic> args;
    try {
      final decoded = body.isEmpty ? <String, dynamic>{} : jsonDecode(body);
      args = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    } on FormatException {
      _respond(request, 400, {'message': 'bad json'});
      return;
    }
    calls.add((fn, Map<String, dynamic>.from(args)));
    if (latency != Duration.zero) {
      await Future<void>.delayed(latency);
    }
    try {
      final Object? result = _invoke(fn, args);
      _respond(request, 200, result ?? '');
    } on _RpcError catch (error) {
      _respond(request, error.status, {'message': error.message});
    }
  }

  void _respond(HttpRequest request, int status, Object body) {
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(body is String ? body : jsonEncode(body));
    request.response.close();
  }

  int _appendWorldEvent(String did, String type, Object? payload) {
    final seq = ++_worldSeq;
    _worldEvents.add({
      'seq': seq,
      'did': did,
      'type': type,
      'payload': payload is Map<String, dynamic> ? payload : {},
      'createdAt': DateTime.now().toUtc().toIso8601String(),
    });
    return seq;
  }

  Map<String, dynamic>? _activeLink(
      bool Function(Map<String, dynamic>) where) {
    for (final row in _identityLinks.values) {
      if (row['retiredAt'] == null && where(row)) return row;
    }
    return null;
  }

  Object? _invoke(String fn, Map<String, dynamic> args) {
    switch (fn) {
      case 'panel_register_recovery_key':
        final did = args['p_did'] as String? ?? '';
        if (_recoveryKeys.containsKey(did)) return null;
        final row = {
          'did': did,
          'pubkeyHash': args['p_pubkey_hash'],
          'pubkeyJwk': args['p_pubkey_jwk'],
          'guest': args['p_guest'] as bool? ?? true,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        };
        _recoveryKeys[did] = row;
        return row;
      case 'panel_get_recovery_key':
        return _recoveryKeys[args['p_did']];
      case 'panel_did_for_recovery_key':
        for (final row in _recoveryKeys.values) {
          if (row['pubkeyHash'] == args['p_pubkey_hash']) {
            return {'did': row['did']};
          }
        }
        return null;
      case 'panel_upsert_guest_credential':
        final did = args['p_did'] as String? ?? '';
        final row = {
          'did': did,
          'handle': args['p_handle'],
          'password': args['p_password'],
          'refreshToken': args['p_refresh_token'] ?? '',
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        };
        _guestCredentials[did] = row;
        return row;
      case 'panel_get_guest_credential':
        return _guestCredentials[args['p_did']];
      case 'panel_link_identity': {
        final bluesky = args['p_bluesky_did'] as String? ?? '';
        final guest = args['p_guest_did'] as String? ?? '';
        final via = args['p_via'] as String? ?? '';
        if (via != 'device_key' && via != 'oauth_relink') {
          return {'ok': false, 'code': 'invalid_via'};
        }
        if (via == 'oauth_relink' &&
            _identityLinks.values.any((row) =>
                row['retiredAt'] == null &&
                row['guestDid'] == guest &&
                row['blueskyDid'] != bluesky)) {
          return {'ok': false, 'code': 'guest_linked_elsewhere'};
        }
        for (final row in _identityLinks.values.toList()) {
          final active = row['retiredAt'] == null;
          final blueskySide = row['blueskyDid'] == bluesky;
          final guestSide = via == 'device_key' && row['guestDid'] == guest;
          if (active && (blueskySide || guestSide)) {
            row['retiredAt'] = DateTime.now().toUtc().toIso8601String();
          }
        }
        final row = {
          'blueskyDid': bluesky,
          'guestDid': guest,
          'verifiedVia': via,
          'createdAt': DateTime.now().toUtc().toIso8601String(),
        };
        _identityLinks['${_idCounter++}'] = row;
        return {'ok': true};
      }
      case 'panel_get_identity_link':
        return _activeLink(
            (row) => row['blueskyDid'] == args['p_bluesky_did']);
      case 'panel_get_identity_link_of_guest':
        return _activeLink(
            (row) => row['guestDid'] == args['p_guest_did']);
      case 'world_plot_at':
        return _worldPlots['${args['p_i']}:${args['p_j']}'];
      case 'world_plot_of':
        final did = args['p_did'] as String?;
        for (final row in _worldPlots.values) {
          if (row['did'] == did) return row;
        }
        return null;
      case 'world_list_plots': {
        final rows = _worldPlots.values.toList()
          ..sort((a, b) {
            final ai = (a['plotI'] as num).compareTo(b['plotI'] as num);
            return ai != 0
                ? ai
                : (a['plotJ'] as num).compareTo(b['plotJ'] as num);
          });
        return rows;
      }
      case 'world_claim_plot': {
        final did = args['p_did'] as String? ?? '';
        final i = args['p_i'] as int;
        final j = args['p_j'] as int;
        final opKey = args['p_op_key'] as String? ?? '';
        final replay = _worldOps[opKey];
        if (opKey.isNotEmpty && replay != null) {
          return {'ok': true, 'seq': replay, 'dedup': true};
        }
        if (_worldPlots.containsKey('$i:$j')) {
          return {'ok': false, 'code': 'plot_taken'};
        }
        for (final row in _worldPlots.values) {
          if (row['did'] == did) {
            return {'ok': false, 'code': 'already_own_plot'};
          }
        }
        _worldPlots['$i:$j'] = {
          'plotI': i,
          'plotJ': j,
          'did': did,
          'claimedAt': DateTime.now().toUtc().toIso8601String(),
          'objectCount': 0,
          'triCount': 0,
        };
        final seq = _appendWorldEvent(did, 'claim', args['p_payload']);
        if (opKey.isNotEmpty) _worldOps[opKey] = seq;
        return {'ok': true, 'seq': seq};
      }
      case 'world_announce_atlas':
        final i = args['p_i'], j = args['p_j'], did = args['p_did'] as String;
        if (_worldPlots['$i:$j']?['did'] == did) {
          _appendWorldEvent(did, 'atlas', <String, dynamic>{'plotI': i, 'plotJ': j});
        }
        return null;
      case 'world_add_object': {
        final did = args['p_did'] as String? ?? '';
        final i = args['p_i'] as int;
        final j = args['p_j'] as int;
        final tris = args['p_tris'] as int? ?? 0;
        final opKey = args['p_op_key'] as String? ?? '';
        final replay = _worldOps[opKey];
        if (opKey.isNotEmpty && replay != null) {
          return {'ok': true, 'seq': replay, 'dedup': true};
        }
        final plot = _worldPlots['$i:$j'];
        if (plot == null) return {'ok': false, 'code': 'not_found'};
        if (plot['did'] != did) return {'ok': false, 'code': 'not_owner'};
        if ((plot['objectCount'] as int) + 1 > 200) {
          return {'ok': false, 'code': 'object_limit'};
        }
        if ((plot['triCount'] as int) + tris > 100000) {
          return {'ok': false, 'code': 'tri_limit'};
        }
        plot['objectCount'] = (plot['objectCount'] as int) + 1;
        plot['triCount'] = (plot['triCount'] as int) + tris;
        final seq = _appendWorldEvent(did, 'object', args['p_payload']);
        if (opKey.isNotEmpty) _worldOps[opKey] = seq;
        return {'ok': true, 'seq': seq};
      }
      case 'world_op_seq': {
        final seq = _worldOps[args['p_key'] as String? ?? ''];
        return seq == null ? null : {'seq': seq};
      }
      case 'world_event_at': {
        final seq = args['p_seq'] as int?;
        if (seq == null) return null;
        for (final e in _worldEvents) {
          if (e['seq'] == seq) return e;
        }
        return null;
      }
      case 'world_events_after': {
        final after = args['p_after'] as int? ?? 0;
        final limit = (args['p_limit'] as int? ?? 100).clamp(1, 1000);
        return _worldEvents
            .where((e) => (e['seq'] as int) > after)
            .take(limit)
            .toList();
      }
      case 'panel_list_keys':
        final rows = _keys.values.toList()
          ..sort((a, b) => (b['createdAt'] as String)
              .compareTo(a['createdAt'] as String));
        return rows;
      case 'panel_create_key':
        final label = args['p_label'] as String? ?? '';
        if (label.trim().isEmpty || label.length > 64) {
          throw const _RpcError(400, 'invalid label');
        }
        final row = {
          'id': args['p_id'],
          'label': label,
          'keyHash': args['p_key_hash'],
          'keyPrefix': args['p_key_prefix'],
          'createdByDid': args['p_created_by_did'],
          'createdAt': DateTime.now().toUtc().toIso8601String(),
          'revokedAt': null,
          'maxRooms': args['p_max_rooms'],
          'templates': args['p_templates'],
          'roomsCreated': 0,
          'tokensMinted': 0,
        };
        if (_keys.values.any((k) => k['keyHash'] == row['keyHash'])) {
          throw const _RpcError(
              409, 'duplicate key value violates unique constraint');
        }
        _keys[row['id'] as String] = row;
        return row;
      case 'panel_revoke_key':
        final key = _keys[args['p_id']];
        if (key == null || key['revokedAt'] != null) return false;
        key['revokedAt'] = DateTime.now().toUtc().toIso8601String();
        return true;
      case 'panel_consume_room':
        final key = _keys[args['p_id']];
        if (key == null || key['revokedAt'] != null) {
          return {'ok': false, 'code': 'unknown_key'};
        }
        final maxRooms = key['maxRooms'] as int?;
        final rooms = key['roomsCreated'] as int;
        if (maxRooms != null && rooms >= maxRooms) {
          return {
            'ok': false,
            'code': 'room_limit',
            'maxRooms': maxRooms,
            'roomsCreated': rooms,
          };
        }
        final templates = key['templates'] as List?;
        if (templates != null && !templates.contains(args['p_template'])) {
          return {
            'ok': false,
            'code': 'template_not_allowed',
            'template': args['p_template'],
          };
        }
        key['roomsCreated'] = rooms + 1;
        return {'ok': true, 'roomsCreated': rooms + 1};
      case 'panel_consume_token':
        final key = _keys[args['p_id']];
        if (key == null) return {'ok': false};
        key['tokensMinted'] = (key['tokensMinted'] as int) + 1;
        return {'ok': true, 'tokensMinted': key['tokensMinted']};
      case 'panel_seed_admins':
        if (_seededAdmins) return {'seeded': false};
        _seededAdmins = true;
        for (final did in (args['p_dids'] as List? ?? const [])) {
          _admins.putIfAbsent(
              did as String,
              () => {
                    'did': did,
                    'addedByDid': args['p_actor'],
                    'createdAt': DateTime.now().toUtc().toIso8601String(),
                    'revokedAt': null,
                  });
        }
        return {'seeded': true, 'dids': args['p_dids'] ?? const []};
      case 'panel_list_admins':
        return _admins.values.toList();
      case 'panel_promote_admin':
        final did = args['p_did'] as String? ?? '';
        if (!RegExp(r'^did:[a-z]+:.+').hasMatch(did)) {
          return {'ok': false, 'code': 'invalid_did'};
        }
        final existing = _admins[did];
        final admin = {
          'did': did,
          'addedByDid': args['p_actor'],
          'createdAt':
              existing?['createdAt'] ?? DateTime.now().toUtc().toIso8601String(),
          'revokedAt': null,
        };
        _admins[did] = admin;
        return {'ok': true, 'admin': admin};
      case 'panel_revoke_admin':
        final did = args['p_did'] as String;
        final actor = args['p_actor'] as String;
        if (did == actor) return {'ok': false, 'code': 'self'};
        final admin = _admins[did];
        if (admin == null || admin['revokedAt'] != null) {
          return {'ok': false, 'code': 'not_found'};
        }
        if (_admins.values.where((a) => a['revokedAt'] == null).length <= 1) {
          return {'ok': false, 'code': 'last_admin'};
        }
        admin['revokedAt'] = DateTime.now().toUtc().toIso8601String();
        return {'ok': true, 'admin': admin};
      case 'panel_audit':
        _audit.add({
          'id': _audit.length + 1,
          'ts': DateTime.now().toUtc().toIso8601String(),
          'actorDid': args['p_actor_did'],
          'action': args['p_action'],
          'targetType': args['p_target_type'],
          'targetId': args['p_target_id'],
          'details': args['p_details'] ?? const <String, dynamic>{},
        });
        return null;
      case 'panel_list_audit':
        final limit = ((args['p_limit'] as int?) ?? 50).clamp(1, 500);
        final rows = _audit.toList().reversed.toList();
        return rows.take(limit).toList();
      default:
        throw const _RpcError(404, 'function not found');
    }
  }
}

class _RpcError implements Exception {
  const _RpcError(this.status, this.message);
  final int status;
  final String message;
}
