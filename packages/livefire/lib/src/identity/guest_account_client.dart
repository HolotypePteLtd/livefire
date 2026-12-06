import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'es256.dart';
import 'guest_account_store.dart';
import 'guest_account_store_memory.dart'
    if (dart.library.js_interop) 'guest_account_store_web.dart';

/// Why a guest identity call failed. [unknownDid] marks a DID the node
/// no longer knows (deleted store, wrong node) — [LivefireIdentity]
/// treats it as "create a fresh account". [body] is the node's JSON error
/// body when there was one (a `recovery_required` challenge carries the
/// DID and nonce in it).
final class GuestIdentityException implements Exception {
  const GuestIdentityException(this.message,
      {this.code, this.statusCode, this.unknownDid = false, this.body = const {}});
  final String message;
  final String? code;
  final int? statusCode;
  final bool unknownDid;
  final Map<String, dynamic> body;
  @override
  String toString() => message;
}

/// A live guest session: the `gs_` bearer plus the account facts — and,
/// when the node hands one over, the PDS access token for the guest's OWN
/// repo (`docs/identity.md`): `pdsUrl` + `pdsAccessJwt`, with which
/// the app writes the player's records itself. Absent on a node without
/// `ident` token issuance; [canWritePds] says which.
final class GuestPlayerSession {
  GuestPlayerSession({
    required this.did,
    required this.handle,
    required this.session,
    required this.sessionExpiresAt,
    this.panelSession,
    this.joinToken,
    this.joinTokenExpiresAt,
    this.roomKey,
    this.playUrl,
    this.pdsUrl,
    this.pdsAccessJwt,
  });

  final String did;
  final String handle;
  final String session;
  final DateTime sessionExpiresAt;
  final String? panelSession;
  final String? joinToken;
  final DateTime? joinTokenExpiresAt;
  final String? roomKey;

  /// `wss://…/play/<roomKey>?token=…` when the call carried `room`.
  final Uri? playUrl;

  /// The PDS hosting the guest's repo, when the node sent one.
  final Uri? pdsUrl;

  /// The PDS-issued access token for the guest's own repo (short-lived;
  /// every `ensureGuest` re-issues one).
  final String? pdsAccessJwt;

  bool get canWritePds => pdsAccessJwt != null && pdsUrl != null;

  /// The session an OAuth panel sign-in resumes for a LINKED guest
  /// (`/ident/link` / `/auth/result` extras: `guestDid`, `guestSession`,
  /// `guestSessionExpiresAt`, `guestHandle`, `guestPdsUrl`,
  /// `guestAccessJwt`), or null when the map carries none.
  static GuestPlayerSession? fromLinkedGuest(Map<String, dynamic> json) {
    final did = json['guestDid'];
    final session = json['guestSession'];
    final until = json['guestSessionExpiresAt'];
    if (did is! String || session is! String || until is! String) {
      return null;
    }
    final expiresAt = DateTime.tryParse(until);
    if (expiresAt == null) return null;
    final pds = json['guestPdsUrl'];
    final token = json['guestAccessJwt'];
    return GuestPlayerSession(
      did: did,
      handle: (json['guestHandle'] as String?) ?? '',
      session: session,
      sessionExpiresAt: expiresAt,
      pdsUrl: pds is String ? Uri.tryParse(pds) : null,
      pdsAccessJwt: token is String ? token : null,
    );
  }
}

/// The guest identity ladder as one client call
/// (`docs/identity.md`, the Dart counterpart of the TS
/// `deviceAccount` manager): restore-or-create a device account
/// against a node's `/ident/*` surface and keep its `gs_` session
/// renewed, with the ES256 recovery key held in a [GuestAccountStore].
///
/// - [ensureGuest] — restore the stored account (recovery proof via
///   nonce + ES256 assertion) or create a fresh one; returns a live
///   session. A stored-but-unknown DID falls through to creation.
/// - [recover] — restore only (fails with [GuestIdentityException]
///   when nothing is stored).
/// - [playUrl] — a fresh DID-bearing one-time join ticket for a room,
///   the input for [RoomClient.ticketRefresher].
final class LivefireIdentity {
  LivefireIdentity({
    required this.nodeUrl,
    http.Client? httpClient,
    GuestAccountStore? store,
    this.clock = _systemClock,
    this.nonceRetries = 1,
  })  : _http = httpClient ?? http.Client(),
        _store = store ?? defaultGuestAccountStore();

  /// The node's public origin (`https://rooms.example.com`).
  final Uri nodeUrl;
  final http.Client _http;
  final GuestAccountStore _store;

  /// Injectable clock (tests).
  final DateTime Function() clock;

  /// How often to retry a consumed/expired nonce (races with another
  /// tab) before giving up.
  final int nonceRetries;

  /// The account store (also `clear`-able for sign-out).
  GuestAccountStore get store => _store;

  /// The stored account, if any — read-only view for UI.
  Future<GuestDeviceAccount?> currentAccount() => _store.load();

  /// Restores the stored account or creates a fresh device account.
  Future<GuestPlayerSession> ensureGuest({String? handle, String? room}) async {
    final saved = await _store.load();
    if (saved != null) {
      try {
        return await _recover(saved, room: room);
      } on GuestIdentityException catch (error) {
        if (!error.unknownDid) rethrow;
        // Unknown DID on this node. Keep the KEY: if the node knows it
        // (a store that lost the right DID), create's recovery-before-mint
        // hands the real DID back; otherwise the key simply gets a new
        // account on this node.
        return _create(handle: handle, room: room, recoveryKey: saved.recoveryKey);
      }
    }
    return _create(handle: handle, room: room);
  }

  /// Registers a caller-generated recovery key. A retry with the same key
  /// proves control of the original account if creation already succeeded.
  Future<GuestPlayerSession> registerGuest(Es256KeyPair key, {String? handle}) =>
      _create(handle: handle, recoveryKey: key.privateJwk);

  /// Restores the stored account; no implicit creation.
  Future<GuestPlayerSession> recover({String? room}) async {
    final saved = await _store.load();
    if (saved == null) {
      throw const GuestIdentityException('no stored guest account',
          code: 'no_account');
    }
    return _recover(saved, room: room);
  }

  /// The recovery proof for the STORED account's DID — a fresh nonce plus
  /// the ES256 assertion over it — for flows that need to prove the device
  /// key to the node outside `/ident/recover` (the Bluesky↔guest link).
  /// `{nonce, assertion}`; throws when nothing is stored.
  Future<Map<String, String>> proof() async {
    final saved = await _store.load();
    if (saved == null) {
      throw const GuestIdentityException('no stored guest account',
          code: 'no_account');
    }
    final keys = Es256KeyPair.fromPrivateJwk(saved.recoveryKey);
    final nonce = await _fetchNonce(saved.did);
    return {
      'nonce': nonce,
      'assertion': keys.signAssertion(did: saved.did, nonce: nonce, now: clock()),
    };
  }

  /// A fresh DID-bearing one-time play URL for [roomKey] — the shape
  /// [RoomClient.ticketRefresher] wants on managed-node reconnect.
  Future<Uri> playUrl(String roomKey) async {
    final session = await recover(room: roomKey);
    final url = session.playUrl;
    if (url == null) {
      throw const GuestIdentityException('node returned no play url');
    }
    return url;
  }

  Future<GuestPlayerSession> _create({
    String? handle,
    String? room,
    Map<String, dynamic>? recoveryKey,
  }) async {
    final keys = recoveryKey == null
        ? Es256KeyPair.generate()
        : Es256KeyPair.fromPrivateJwk(recoveryKey);
    var body = <String, dynamic>{
      'rotationPubJwk': keys.publicJwk,
      if (handle != null && handle.isNotEmpty) 'handle': handle,
      if (room != null && room.isNotEmpty) 'room': room,
    };
    Map<String, dynamic> created;
    try {
      created = await _postJson('/ident/device-account', body, unknownDid: false);
    } on GuestIdentityException catch (challenge) {
      // Recovery before mint (docs/identity.md): the node knows
      // this key — a store that lost the DID but kept the key — and
      // answers with the DID and a nonce. Prove the key, get the DID back.
      if (challenge.code != 'recovery_required') rethrow;
      final did = challenge.body['did'];
      final nonce = challenge.body['nonce'];
      if (did is! String || nonce is! String) rethrow;
      created = await _postJson('/ident/device-account', {
        ...body,
        'nonce': nonce,
        'assertion': keys.signAssertion(did: did, nonce: nonce, now: clock()),
      }, unknownDid: false);
    }
    body = created;
    final account = GuestDeviceAccount(
      did: body['did'] as String,
      handle: (body['handle'] as String?) ?? '',
      recoveryKey: keys.privateJwk,
      session: body['session'] as String?,
      sessionExpiresAt: body['sessionExpiresAt'] is String
          ? DateTime.parse(body['sessionExpiresAt'] as String)
          : null,
    );
    await _store.save(account);
    return _sessionOf(body, account);
  }

  Future<GuestPlayerSession> _recover(
    GuestDeviceAccount account, {
    String? room,
  }) async {
    final keys = Es256KeyPair.fromPrivateJwk(account.recoveryKey);
    for (var attempt = 0; attempt <= nonceRetries; attempt++) {
      final nonce = await _fetchNonce(account.did);
      final assertion = keys.signAssertion(
        did: account.did,
        nonce: nonce,
        now: clock(),
      );
      try {
        final body = await _postJson(
          '/ident/recover',
          {
            'did': account.did,
            'nonce': nonce,
            'assertion': assertion,
            if (room != null && room.isNotEmpty) 'room': room,
          },
          unknownDid: true,
        );
        if (body['did'] != null && body['did'] != account.did) {
          throw const GuestIdentityException('node returned a different DID');
        }
        final renewed = GuestDeviceAccount(
          did: account.did,
          handle: (body['handle'] as String?) ?? account.handle,
          recoveryKey: account.recoveryKey,
          session: body['session'] as String?,
          sessionExpiresAt: body['sessionExpiresAt'] is String
              ? DateTime.parse(body['sessionExpiresAt'] as String)
              : null,
        );
        await _store.save(renewed);
        return _sessionOf(body, renewed);
      } on GuestIdentityException catch (error) {
        // A consumed/expired nonce is a race with another tab: refetch.
        if (error.code != 'invalid_nonce' || attempt == nonceRetries) {
          rethrow;
        }
      }
    }
    throw StateError('unreachable');
  }

  Future<String> _fetchNonce(String did) async {
    final response = await _http.get(
      nodeUrl.replace(
        path: '/ident/nonce',
        queryParameters: {'did': did},
      ),
    );
    final body = _decode(response, unknownDid: false);
    final nonce = body['nonce'];
    if (nonce is! String || nonce.isEmpty) {
      throw const GuestIdentityException('node returned no nonce');
    }
    return nonce;
  }

  Future<Map<String, dynamic>> _postJson(
    String path,
    Map<String, dynamic> body, {
    required bool unknownDid,
  }) async {
    final response = await _http.post(
      nodeUrl.replace(path: path),
      headers: {'Content-Type': 'application/json'},
      body: _jsonBody(body),
    );
    return _decode(response, unknownDid: unknownDid);
  }

  Map<String, dynamic> _decode(http.Response response, {required bool unknownDid}) {
    Map<String, dynamic> decoded;
    try {
      final parsed = jsonDecode(response.body);
      decoded =
          parsed is Map<String, dynamic> ? parsed : const <String, dynamic>{};
    } on FormatException {
      decoded = const {};
    }
    if (response.statusCode >= 200 && response.statusCode < 300) {
      return decoded;
    }
    final error = decoded['error'];
    final code = error is Map && error['code'] is String
        ? error['code'] as String
        : 'error';
    final message = error is Map && error['message'] is String
        ? error['message'] as String
        : 'node error (${response.statusCode})';
    throw GuestIdentityException(message,
        code: code,
        statusCode: response.statusCode,
        unknownDid: unknownDid && code == 'not_found',
        body: decoded);
  }

  GuestPlayerSession _sessionOf(
    Map<String, dynamic> body,
    GuestDeviceAccount account,
  ) =>
      GuestPlayerSession(
        did: account.did,
        handle: account.handle,
        session: (body['session'] as String?) ?? '',
        sessionExpiresAt: body['sessionExpiresAt'] is String
            ? DateTime.parse(body['sessionExpiresAt'] as String)
            : clock().add(const Duration(days: 30)),
        panelSession: body['panelSession'] as String?,
        joinToken: body['joinToken'] as String?,
        joinTokenExpiresAt: body['joinTokenExpiresAt'] is String
            ? DateTime.parse(body['joinTokenExpiresAt'] as String)
            : null,
        roomKey: body['roomKey'] as String?,
        playUrl: body['url'] is String ? Uri.parse(body['url'] as String) : null,
        // `accessJwt`/`pdsUrl` are the names the node sends; the
        // `pdsAccessJwt`/`url` spellings are accepted for other nodes.
        pdsUrl: _pdsUrlOf(body),
        pdsAccessJwt: (body['accessJwt'] ?? body['pdsAccessJwt']) as String?,
      );

  static Uri? _pdsUrlOf(Map<String, dynamic> body) {
    final raw = body['pdsUrl'] ?? body['url'];
    return raw is String ? Uri.tryParse(raw) : null;
  }

  static String _jsonBody(Map<String, dynamic> body) => jsonEncode(body);

  static DateTime _systemClock() => DateTime.now().toUtc();
}
