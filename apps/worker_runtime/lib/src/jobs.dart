import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';

import 'authority.dart';
import 'common.dart';
import 'runtime_state.dart';
import 'wasm_host.dart';

const _lease = 45;
const _lifetime = 86400;
const _terminal = {'complete', 'failed', 'cancelled', 'uncertain'};
final _requestId = RegExp(r'^[A-Za-z0-9_-]{16,80}$');
final _stateName = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
final _bindingName = RegExp(r'^[a-z][a-z0-9_]{0,39}$');

class Jobs {
  Jobs(this.state, this.hosts, this.authorities);

  final RuntimeState state;
  final JobHosts hosts;
  final Authorities authorities;
  final _slots = List.generate(3, (_) => Serial());
  var _nextSlot = 0;

  String accept(Json body, {required bool asynchronous}) {
    final scope = string(body['scope']), release = string(body['release']);
    final actor = string(field(body, 'actor'), fallback: '');
    if (asynchronous && actor.isEmpty) {
      throw const Refused(401, 'Sign in to start a durable job.');
    }
    final request = string(body['requestId']);
    if (!_requestId.hasMatch(request))
      throw const Refused(400, 'Invalid request ID.');
    final module = decodeModule(body['module']);
    if (module.length < 8 || module.length > 524288) {
      throw const Refused(413, 'Worker exceeds module limit.');
    }
    final args = {
      for (final key in ['operation', 'input', 'capabilities'])
        key: field(body, key),
    };
    if (encode(args).length > 32768)
      throw const Refused(413, 'Worker input exceeds limit.');
    final hash = sha(module);
    final digest = fingerprint([hash, args, asynchronous]);
    final id = fingerprint([scope, release, actor, request]);
    final now = nowSeconds();
    state.transaction(() {
      final previous = state.one('SELECT digest FROM jobs WHERE id=?', [id]);
      if (previous != null) {
        if (previous['digest'] != digest) {
          throw const Refused(
            409,
            'Request ID already used with different input.',
          );
        }
        return;
      }
      final counts = state.one(
        'SELECT count(*) total,count(CASE WHEN actor=? THEN 1 END) personal '
        'FROM jobs WHERE scope=? AND created>?',
        [actor, scope, now - 3600],
      )!;
      if (integer(counts['total']) >= state.limit('WORKER_GAME_HOURLY', 600) ||
          integer(counts['personal']) >=
              state.limit('WORKER_ACTOR_HOURLY', 100)) {
        throw const Refused(429, 'Worker invocation budget exceeded.');
      }
      state.db.execute('INSERT OR IGNORE INTO modules VALUES(?,?)', [
        hash,
        module,
      ]);
      state.db.execute(
        'INSERT INTO jobs(id,scope,release,actor,digest,created,asynchronous,module,args) '
        'VALUES(?,?,?,?,?,?,?,?,?)',
        [
          id,
          scope,
          release,
          actor,
          digest,
          now,
          asynchronous ? 1 : 0,
          hash,
          state.seal(args),
        ],
      );
    });
    return id;
  }

  Json snapshot(String id) {
    final row = state.one('SELECT * FROM jobs WHERE id=?', [id]);
    if (row == null) throw const Refused(404, 'Unknown job.');
    final effects = state.one(
      'SELECT count(response) confirmed,count(*)-count(response) pending '
      'FROM effects WHERE job=?',
      [id],
    )!;
    return {
      'jobId': id,
      'status': row['status'],
      'step': row['step'],
      'release': row['release'],
      'confirmedEffects': effects['confirmed'],
      'unconfirmedEffects': effects['pending'],
      'cancelRequested': row['cancel'] == 1,
      if (row['result'] != null) 'result': state.unseal(row['result']),
      if (row['error'] != null) ...{'error': row['error'], 'code': row['code']},
    };
  }

  Json owned(Json body, {bool cancel = false, bool resume = false}) {
    final actor = string(body['actor'], fallback: '');
    if (actor.isEmpty) throw const Refused(401, 'Sign in to view jobs.');
    final id = string(body['jobId']);
    state.transaction(() {
      final row = state.one(
        'SELECT status,step,created FROM jobs WHERE id=? AND scope=? AND actor=?',
        [id, body['scope'], actor],
      );
      if (row == null) throw const Refused(404, 'Unknown job.');
      if (resume) {
        final step = body['step'];
        if (step is! int || step < 1)
          throw const Refused(400, 'Supply the paused step number.');
        if (row['step'] == step && row['status'] == 'paused') {
          if (nowSeconds() - integer(row['created']) >= _lifetime) {
            state.db.execute(
              "UPDATE jobs SET status='failed',code=410,error='Job expired.' WHERE id=?",
              [id],
            );
          } else {
            state.db.execute("UPDATE jobs SET status='queued' WHERE id=?", [
              id,
            ]);
          }
        } else if (integer(row['step']) < step) {
          throw const Refused(409, 'Job has not reached that step.');
        }
      }
      if (cancel && !_terminal.contains(row['status'])) {
        state.db.execute(
          "UPDATE jobs SET cancel=1,status=CASE WHEN status IN ('queued','paused') "
          "THEN 'cancelled' ELSE status END WHERE id=?",
          [id],
        );
      }
    });
    return snapshot(id);
  }

  Future<Json> invoke(Json body) async {
    final id = accept(body, asynchronous: false);
    await executeOne(id);
    final result = snapshot(id);
    if (result['status'] != 'complete') {
      throw Refused(
        (result['code'] as int?) ?? 409,
        (result['error'] as String?) ??
            'Invocation is pending. Retry this request ID.',
      );
    }
    return {'result': result['result']};
  }

  Json configure(Json body) {
    final name = string(body['binding']), secret = string(body['secret']);
    if (!_bindingName.hasMatch(name))
      throw const Refused(400, 'Invalid binding name.');
    if (secret.length > 4096 ||
        secret.codeUnits.any((c) => c < 33 || c > 126)) {
      throw const Refused(400, 'Invalid credential.');
    }
    final scope = string(body['scope']), release = string(body['release']);
    final profile = body['profile'];
    state.transaction(() {
      if (body['allApproved'] == true) {
        if (secret.isEmpty) {
          state.db.execute('DELETE FROM bindings WHERE scope=? AND name=?', [
            scope,
            name,
          ]);
        } else if (state.profiles().containsKey(profile)) {
          state.db.execute(
            'UPDATE bindings SET credential=? WHERE scope=? AND name=? AND profile=?',
            [state.box.seal(utf8.encode(secret)), scope, name, profile],
          );
        }
      }
      if (secret.isEmpty) {
        state.db.execute(
          'DELETE FROM bindings WHERE scope=? AND release=? AND name=?',
          [scope, release, name],
        );
      } else {
        if (!state.profiles().containsKey(profile))
          throw const Refused(400, 'Unknown operator provider profile.');
        state.db.execute('INSERT OR REPLACE INTO bindings VALUES(?,?,?,?,?)', [
          scope,
          release,
          name,
          profile,
          state.box.seal(utf8.encode(secret)),
        ]);
      }
    });
    return {'ok': true};
  }

  Json profiles(Json body) {
    final where = [body['scope'], body['release']];
    return {
      'profiles': state.profiles().keys.toList()..sort(),
      'enabled': state.db
          .select(
            'SELECT name FROM bindings WHERE scope=? AND release=?',
            where,
          )
          .map((row) => row['name'])
          .toList(),
      'collections': state.db
          .select(
            'SELECT collection FROM write_grants WHERE scope=? AND release=?',
            where,
          )
          .map((row) => row['collection'])
          .toList(),
      'referee': state.has(
        'SELECT 1 FROM rule_grants WHERE scope=? AND release=?',
        where,
      ),
    };
  }

  void _guard(Json row, {bool cancel = true}) {
    final live = state.one('SELECT fence,cancel,lease FROM jobs WHERE id=?', [
      row['id'],
    ])!;
    if (live['fence'] != row['fence'] ||
        integer(live['lease']) <= nowSeconds()) {
      throw const Refused(409, 'Execution lease expired.');
    }
    if (cancel && live['cancel'] == 1) throw const Refused(409, 'Cancelled.');
  }

  Future<Object?> _hostCall(
    Json row,
    Json args,
    String name,
    Object? input,
  ) async {
    final local = name == 'state.read' || name == 'state.write';
    final publicWrite = name.startsWith('repo.create:');
    final capability = local || publicWrite ? name : 'provider:$name';
    final allowed = args['capabilities'];
    if (allowed is! List || !allowed.contains(capability)) {
      throw const Refused(403, 'Operation has no grant for this host call.');
    }

    final id = row['id'], step = row['step'], scope = row['scope'];
    final now = nowSeconds();
    final digest = fingerprint([name, input]);
    final reserved = state.transaction<_Effect>(() {
      _guard(row);
      final previous = state.one(
        'SELECT * FROM effects WHERE job=? AND step=?',
        [id, step],
      );
      if (previous != null && previous['response'] != null) {
        if (previous['digest'] != digest)
          throw const Refused(409, 'Replay changed an accepted effect.');
        return _Confirmed(state.unseal(previous['response']));
      }
      if (local) {
        final result = _privateState(row, name, input);
        state.db.execute('INSERT INTO effects VALUES(?,?,?,?,?,?,?)', [
          id,
          step,
          scope,
          now,
          0,
          digest,
          state.seal(result),
        ]);
        return _Confirmed(result);
      }
      if (publicWrite) {
        if (previous != null) {
          if (previous['digest'] != digest)
            throw const Refused(409, 'Replay input changed.');
        } else {
          final collection = name.substring('repo.create:'.length);
          if (row['actor'] == '' ||
              !approvedCollection(collection) ||
              !state.has(
                'SELECT 1 FROM write_grants WHERE scope=? AND release=? AND collection=?',
                [scope, row['release'], collection],
              )) {
            throw const Refused(
              403,
              'Public repository write is not approved.',
            );
          }
          _reserve(row, now, 0, digest, digest);
        }
        return _PublicWrite();
      }
      return _reserveProvider(row, name, now, digest, previous);
    });
    if (reserved case _Confirmed(:final value)) return value;
    final result = switch (reserved) {
      _PublicWrite() => await authorities.createRecord(
        row,
        name.substring('repo.create:'.length),
        input,
      ),
      _Provider(:final profile, :final secret) => await _provider(
        profile,
        secret,
        input,
        fingerprint([id, step]),
      ),
      _Confirmed() => throw StateError('Confirmed effect was already returned'),
    };
    state.transaction(() {
      _guard(row, cancel: false);
      state.db.execute(
        'UPDATE effects SET response=?,digest=? WHERE job=? AND step=?',
        [state.seal(result), digest, id, step],
      );
    });
    return result;
  }

  Json _privateState(Json row, String name, Object? input) {
    final key = input is Json ? input['key'] : null;
    if (row['actor'] == '' ||
        input is! Json ||
        key is! String ||
        !_stateName.hasMatch(key)) {
      throw const Refused(
        400,
        'Private state needs a signed-in actor and a key.',
      );
    }
    final fieldKey = [row['scope'], row['actor'], key];
    final current = state.one(
      'SELECT version,value FROM private_state WHERE scope=? AND actor=? AND name=?',
      fieldKey,
    );
    final version = (current?['version'] as int?) ?? 0;
    if (name == 'state.read') {
      return {
        'version': version,
        'value': current == null ? null : state.unseal(current['value']),
      };
    }
    if (input['version'] is! int || input['version'] != version) {
      throw const Refused(409, 'Private state version changed.');
    }
    final value = field(input, 'value');
    if (encode(value).length > 16384)
      throw const Refused(413, 'Private value exceeds 16 KiB.');
    if (current == null &&
        integer(
              state.one(
                'SELECT count(*) size FROM private_state WHERE scope=? AND actor=?',
                fieldKey.take(2).toList(),
              )!['size'],
            ) >=
            128) {
      throw const Refused(429, 'Private state is full.');
    }
    state.db.execute('INSERT OR REPLACE INTO private_state VALUES(?,?,?,?,?)', [
      ...fieldKey,
      version + 1,
      state.seal(value),
    ]);
    return {'version': version + 1};
  }

  _Provider _reserveProvider(
    Json row,
    String name,
    int now,
    String digest,
    Row? previous,
  ) {
    final scope = row['scope'];
    final grant = state.one(
      'SELECT * FROM bindings WHERE scope=? AND release=? AND name=?',
      [scope, row['release'], name],
    );
    final configured = grant == null
        ? null
        : state.profiles()[grant['profile']];
    final profile = configured == null ? null : object(configured);
    if (previous != null &&
        (profile == null || profile['idempotent'] != true)) {
      throw const Refused(502, 'Provider outcome unconfirmed.');
    }
    if (profile == null)
      throw const Refused(403, 'Provider binding unavailable.');
    final secret = utf8.decode(state.box.open(grant!['credential']));
    final binding = Hmac(
      sha256,
      utf8.encode(state.env['WORKER_ENCRYPTION_KEY']!),
    ).convert(utf8.encode(secret)).toString();
    final onDispatch = fingerprint([digest, profile, binding]);
    if (previous != null) {
      if (previous['digest'] != onDispatch)
        throw const Refused(502, 'Provider outcome unconfirmed.');
    } else {
      final units = profile['units'] ?? 1;
      if (units is! int || units < 1)
        throw const Refused(503, 'Invalid provider pricing.');
      final used = integer(
        state.one(
          'SELECT coalesce(sum(units),0) used FROM effects WHERE scope=? AND started>?',
          [scope, now - 3600],
        )!['used'],
      );
      if (used + units > state.limit('WORKER_PROVIDER_UNITS_HOURLY', 600)) {
        throw const Refused(429, 'Game provider budget exhausted.');
      }
      _reserve(row, now, units, digest, onDispatch);
    }
    return _Provider(profile, secret);
  }

  void _reserve(Json row, int now, int units, String digest, String pending) {
    state.db.execute('UPDATE jobs SET dispatch_input=? WHERE id=?', [
      digest,
      row['id'],
    ]);
    state.db.execute('INSERT INTO effects VALUES(?,?,?,?,?,?,NULL)', [
      row['id'],
      row['step'],
      row['scope'],
      now,
      units,
      pending,
    ]);
  }

  Future<Object?> _provider(
    Json profile,
    String secret,
    Object? input,
    String id,
  ) async {
    final url = Uri.parse(string(profile['url']));
    if (url.scheme != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        url.hasFragment) {
      throw const FormatException('Invalid provider origin.');
    }
    final reply = await state.fetch(
      url,
      method: 'POST',
      body: input,
      limit: 65536,
      headers: {'Authorization': 'Bearer $secret', 'Idempotency-Key': id},
      sendNullBody: true,
    );
    if (reply.status < 200 || reply.status >= 300)
      throw const Refused(502, 'Provider did not confirm success.');
    final value = field(object(reply.value), string(profile['resultField']));
    if (jsonEncode(value).contains(secret) ||
        value.toString().contains(secret)) {
      throw const Refused(502, 'Provider returned credential material.');
    }
    return value;
  }

  Future<bool> executeOne([String? key]) {
    final slot = _slots[_nextSlot];
    _nextSlot = (_nextSlot + 1) % _slots.length;
    return slot.run(() => _executeOne(key));
  }

  Future<bool> _executeOne(String? key) async {
    final now = nowSeconds();
    final accepted = state.transaction(() {
      final row = state.one(
        """
        SELECT * FROM jobs WHERE (status='queued' OR (status='running' AND lease<=?))
        AND (? IS NOT NULL OR asynchronous OR status='running' OR created<?)
        AND (? IS NULL OR id=?) ORDER BY created,step,id LIMIT 1
        """,
        [now, key, now - _lease, key, key],
      );
      if (row == null) return null;
      final fence = randomHex(16);
      final copy = <String, Object?>{...row, 'fence': fence};
      state.db.execute(
        "UPDATE jobs SET status='running',lease=?,fence=? WHERE id=?",
        [now + _lease, fence, row['id']],
      );
      final module =
          state.one('SELECT wasm FROM modules WHERE digest=?', [
                row['module'],
              ])!['wasm']
              as List<int>;
      return (copy, module);
    });
    if (accepted == null) return false;
    final (row, module) = accepted;
    var status = 'complete', code = 200, cold = false;
    String? error;
    List<int>? result, checkpoint;
    final step = integer(row['step']);
    final watch = Stopwatch()..start();
    try {
      if (row['cancel'] == 1) throw const Refused(409, 'Cancelled.');
      if (now - integer(row['created']) >= _lifetime || step >= 128) {
        throw const Refused(429, 'Job execution limit reached.');
      }
      final args = object(state.unseal(row['args']));
      final asynchronous = row['asynchronous'] == 1;
      final response = await hosts.next.run(module, {
        'operation': field(args, 'operation'),
        'actor': row['actor'] == '' ? null : row['actor'],
        'input': field(args, 'input'),
        if (asynchronous)
          'job': {
            'step': step,
            'checkpoint': row['checkpoint'] == null
                ? null
                : state.unseal(row['checkpoint']),
          },
      }, call: (name, input) => _hostCall(row, args, name, input));
      cold = response.cold;
      final value = response.result;
      if (encode(value).length > 65536)
        throw const FormatException('Result too large');
      if (asynchronous &&
          value is Json &&
          {'checkpoint', 'pause'}.contains(value[r'$livefire'])) {
        if (value.length != 2 ||
            !value.containsKey('state') ||
            encode(value['state']).length > 16384) {
          throw const FormatException('Invalid checkpoint');
        }
        checkpoint = state.seal(value['state']);
        status = value[r'$livefire'] == 'pause' ? 'paused' : 'queued';
      } else {
        result = state.seal(value);
      }
    } on Refused catch (refusal) {
      (status, code, error) = ('failed', refusal.status, refusal.message);
    } catch (_) {
      (status, code, error) = ('failed', 422, 'Worker execution failed.');
    }
    state.transaction(() {
      final live = state.one('SELECT cancel,fence FROM jobs WHERE id=?', [
        row['id'],
      ])!;
      if (live['fence'] != row['fence']) return;
      if (state.has('SELECT 1 FROM effects WHERE job=? AND response IS NULL', [
        row['id'],
      ])) {
        (status, code, error) = (
          'uncertain',
          502,
          'Provider outcome unconfirmed. Reconcile with the provider before starting new work.',
        );
      } else if (live['cancel'] == 1) {
        (status, code, error, result) = ('cancelled', 409, 'Cancelled.', null);
      }
      state.db.execute(
        'UPDATE jobs SET status=?,lease=0,fence=NULL,step=?,checkpoint=coalesce(?,checkpoint),'
        'result=?,code=?,error=? WHERE id=?',
        [
          status,
          step + ({'queued', 'paused'}.contains(status) ? 1 : 0),
          checkpoint,
          result,
          code,
          error,
          row['id'],
        ],
      );
    });
    state.observe(cold ? 'step.cold' : 'step.warm', code, watch);
    return true;
  }
}

sealed class _Effect {}

class _Confirmed extends _Effect {
  _Confirmed(this.value);
  final Object? value;
}

class _PublicWrite extends _Effect {}

class _Provider extends _Effect {
  _Provider(this.profile, this.secret);
  final Json profile;
  final String secret;
}
