import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:livefire/livefire.dart';

import 'common.dart';
import 'runtime_state.dart';

class RpcError implements Exception {
  RpcError(this.status, this.payload);
  final int status;
  final Json payload;
  Object? get code => payload['error'];

  bool isIdentity(String name) => code is Map && object(code)['code'] == name;
}

bool approvedCollection(Object? value) =>
    value is String &&
    value.length <= 240 &&
    RegExp(
      r'^(?:[a-z][a-z0-9-]{0,61}\.){2,}[A-Za-z][A-Za-z0-9]{0,62}$',
    ).hasMatch(value) &&
    ![
      'com.atproto.',
      'app.bsky.',
      'sg.com.holotype.game.',
    ].any(value.startsWith);

class Authorities {
  Authorities(this.state);
  final RuntimeState state;
  final _provisioning = <String, Future<Repository>>{};

  Uri _origin(String? value) {
    final uri = value == null ? null : Uri.tryParse(value);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        !['', '/'].contains(uri.path)) {
      throw const Refused(503, 'Invalid authority host configuration.');
    }
    return Uri.parse(uri.origin);
  }

  Future<Json> rpc(Uri target, {Json? body, String? token}) async {
    final stopwatch = Stopwatch()..start();
    var status = 503;
    try {
      final reply = await state.fetch(
        target,
        method: body == null ? 'GET' : 'POST',
        body: body,
        headers: {if (token != null) 'Authorization': 'Bearer $token'},
        limit: 150000,
      );
      status = reply.status;
      final response = object(reply.value);
      if (status < 200 || status >= 300) throw RpcError(status, response);
      return response;
    } finally {
      state.observe(
        target.path.startsWith('/xrpc/') ? 'pds' : 'identity',
        status,
        stopwatch,
      );
    }
  }

  Future<Repository> open(
    String scope, {
    bool provision = false,
    bool readOnly = false,
  }) async {
    if (!provision) return _open(scope, provision: false, readOnly: readOnly);
    if (_provisioning[scope] case final pending?) return pending;
    final future = _open(scope, provision: true, readOnly: false);
    _provisioning[scope] = future;
    try {
      return await future;
    } finally {
      _provisioning.remove(scope);
    }
  }

  Future<Repository> _open(
    String scope, {
    required bool provision,
    required bool readOnly,
  }) async {
    final nodeSetting = state.env['WORKER_AUTHORITY_NODE'];
    final pdsSetting = state.env['WORKER_AUTHORITY_PDS'];
    if (nodeSetting == null || pdsSetting == null) {
      throw const Refused(503, 'This host has no referee PDS configured.');
    }
    final node = _origin(nodeSetting);
    final pds = _origin(pdsSetting);
    final (key, savedDid) = state.transaction(() {
      final row = state.one('SELECT * FROM authorities WHERE scope=?', [scope]);
      if (row == null) {
        if (!provision) {
          throw const Refused(
            403,
            'The publisher must enable a referee for this game.',
          );
        }
        final key = Es256KeyPair.generate();
        state.db.execute('INSERT INTO authorities VALUES(?,?,NULL)', [
          scope,
          state.box.seal(
            base64Url.decode(
              base64Url.normalize(key.privateJwk['d'] as String),
            ),
          ),
        ]);
        return (key, null);
      }
      final did = row['did'] as String?;
      if (readOnly && did != null) return (null, did);
      return (
        Es256KeyPair.fromPrivateJwk({
          'd': unpadded(state.box.open(row['private_key'])),
        }),
        did,
      );
    });
    if (key == null) return Repository(this, savedDid!, pds, null);

    var did = savedDid;
    final Json session;
    if (did != null) {
      session = await _recover(node, did, key);
    } else if (provision) {
      final data = <String, Object?>{'rotationPubJwk': key.publicJwk};
      final endpoint = node.resolve('/ident/device-account');
      Json response;
      try {
        response = await rpc(endpoint, body: data);
      } on RpcError catch (error) {
        if (!error.isIdentity('recovery_required')) rethrow;
        did = string(error.payload['did']);
        final nonce = string(error.payload['nonce']);
        response = await rpc(
          endpoint,
          body: {
            ...data,
            'nonce': nonce,
            'assertion': key.signAssertion(
              did: did,
              nonce: nonce,
              now: DateTime.now(),
            ),
          },
        );
      }
      session = response;
    } else {
      throw const Refused(403, 'Referee setup is incomplete.');
    }
    final actual = string(session['did'], fallback: '');
    final address = string(
      session['pdsUrl'],
      fallback: '',
    ).replaceFirst(RegExp(r'/+$'), '');
    final token = session['accessJwt'];
    if (!RegExp(r'^did:plc:[a-z2-7]{24}$').hasMatch(actual) ||
        (did != null && did != actual) ||
        address != pds.origin ||
        token is! String ||
        token.isEmpty) {
      throw const Refused(502, 'Unexpected referee account.');
    }
    state.transaction(() {
      state.db.execute(
        'UPDATE authorities SET did=? WHERE scope=? AND (did IS NULL OR did=?)',
        [actual, scope, actual],
      );
      if (state.db.updatedRows == 0)
        throw const Refused(409, 'Referee identity changed.');
    });
    return Repository(this, actual, pds, token);
  }

  Future<Json> _recover(Uri node, String did, Es256KeyPair key) async {
    final path = node
        .resolve('/ident/nonce')
        .replace(queryParameters: {'did': did});
    for (var attempt = 0; ; attempt++) {
      final nonce = string((await rpc(path))['nonce']);
      try {
        return await rpc(
          node.resolve('/ident/recover'),
          body: {
            'did': did,
            'nonce': nonce,
            'assertion': key.signAssertion(
              did: did,
              nonce: nonce,
              now: DateTime.now(),
            ),
          },
        );
      } on RpcError catch (error) {
        if (attempt == 2 || !error.isIdentity('invalid_nonce')) rethrow;
      }
    }
  }

  Future<Json> createRecord(Json row, String collection, Object? input) async {
    if (!approvedCollection(collection) ||
        input is! Json ||
        input[r'$type'] != collection ||
        encode(input).length > 16384) {
      throw const Refused(400, 'Invalid game record.');
    }
    if (row['actor'] == '')
      throw const Refused(401, 'Sign in to create public game records.');
    final scope = string(row['scope']);
    if (!state.has(
      'SELECT 1 FROM write_grants WHERE scope=? AND release=? AND collection=?',
      [scope, row['release'], collection],
    )) {
      throw const Refused(403, 'Publisher has not approved this collection.');
    }
    final repository = await open(scope);
    final key = fingerprint([row['id'], row['step'], collection]);
    var current = await repository.record(collection, key);
    if (current == null) {
      try {
        await repository.create(collection, key, input);
      } catch (error) {
        if (!unconfirmedWrite(error)) rethrow;
      }
      current = await repository.record(collection, key);
    }
    if (current == null)
      throw const Refused(503, 'Game repository write unconfirmed.');
    if (!sameJson(current['value'], input))
      throw const Refused(409, 'Conflicting record at this step.');
    return {'uri': field(current, 'uri'), 'cid': field(current, 'cid')};
  }
}

bool unconfirmedWrite(Object error) =>
    error is RpcError ||
    error is SocketException ||
    error is HttpException ||
    error is TimeoutException;

class Repository {
  Repository(this.authorities, this.did, this.pds, this.token);
  final Authorities authorities;
  final String did;
  final Uri pds;
  final String? token;

  Future<Json?> record(String collection, String key) async {
    try {
      return await authorities.rpc(
        pds
            .resolve('/xrpc/com.atproto.repo.getRecord')
            .replace(
              queryParameters: {
                'repo': did,
                'collection': collection,
                'rkey': key,
              },
            ),
      );
    } on RpcError catch (error) {
      if (error.code == 'RecordNotFound') return null;
      rethrow;
    }
  }

  Future<String> head() async => string(
    (await authorities.rpc(
      pds
          .resolve('/xrpc/com.atproto.sync.getLatestCommit')
          .replace(queryParameters: {'did': did}),
    ))['cid'],
  );

  Future<void> apply(String commit, List<Json> writes) async {
    await authorities.rpc(
      pds.resolve('/xrpc/com.atproto.repo.applyWrites'),
      body: {'repo': did, 'swapCommit': commit, 'writes': writes},
      token: token,
    );
  }

  Future<void> create(String collection, String key, Json record) async {
    await authorities.rpc(
      pds.resolve('/xrpc/com.atproto.repo.createRecord'),
      token: token,
      body: {
        'repo': did,
        'collection': collection,
        'rkey': key,
        'record': record,
      },
    );
  }
}
