import 'dart:convert';

import 'authority.dart';
import 'common.dart';
import 'runtime_state.dart';
import 'wasm_host.dart';

const _prefix = 'sg.com.holotype.game.';
const _match = '${_prefix}match';
const _receipt = '${_prefix}receipt';
final _matchKey = RegExp(r'^[a-f0-9]{64}$');
final _cid = RegExp(r'^bafyrei[a-z2-7]{52}$');
final _key = RegExp(r'^[A-Za-z0-9_-]{1,80}$');
const _statuses = {'active', 'paused', 'closed'};

String canonicalRulesJson(Object? value) {
  void check(Object? item, int depth) {
    if (depth > 32) throw const FormatException('Too deeply nested');
    switch (item) {
      case final List<Object?> items:
        for (final child in items) {
          check(child, depth + 1);
        }
      case final Json fields:
        for (final child in fields.values) {
          check(child, depth + 1);
        }
      case final int number:
        if (number < -9007199254740991 || number > 9007199254740991) {
          throw const FormatException('Integer out of range');
        }
      case null || bool() || String():
        break;
      default:
        throw const FormatException('Unsupported value');
    }
  }

  check(value, 0);
  final result = orderedJson(value);
  if (utf8.encode(result).length > 16384)
    throw const FormatException('Payload exceeds limit');
  return result;
}

Json _write(String kind, String collection, String key, Json value) => {
  r'$type': 'com.atproto.repo.applyWrites#$kind',
  'collection': collection,
  'rkey': key,
  'value': value,
};

class Referee {
  Referee(this.state, this.authorities, this.hosts);
  final RuntimeState state;
  final Authorities authorities;
  final JobHosts hosts;

  Future<Json> handle(String path, Json body) async {
    final scope = string(body['scope']);
    if (path == '/authority') return {'result': await _approve(scope, body)};
    if (path == '/match') {
      final repo = await authorities.open(scope, readOnly: true);
      final key = string(body['match']);
      if (!_matchKey.hasMatch(key))
        throw const Refused(400, 'Invalid match key.');
      final row = await repo.record(_match, key);
      if (row == null || object(row['value'])['scope'] != scope)
        throw const Refused(404, 'Unknown match.');
      return {'result': row};
    }
    if (!state.has('SELECT 1 FROM rule_grants WHERE scope=? AND release=?', [
      scope,
      body['release'],
    ])) {
      throw const Refused(
        403,
        'The publisher has not approved rules for this release.',
      );
    }
    _budget(scope, string(body['actor']));
    return {'result': await decide(body, await authorities.open(scope))};
  }

  Future<Json> _approve(String scope, Json body) async {
    final collections = body['collections'] ?? const [];
    if (collections is! List ||
        collections.length > 256 ||
        !collections.every(approvedCollection)) {
      throw const Refused(400, 'Invalid public collection grant.');
    }
    final revoke = body['revoke'] == true;
    final rules = body['rules'] == true && !revoke;
    if (rules) {
      try {
        await hosts.next.validate(decodeModule(body['module']), 'rules');
      } on FormatException {
        throw const Refused(422, 'Rules failed integer-profile validation.');
      } on WasmFailure {
        throw const Refused(422, 'Rules failed integer-profile validation.');
      }
    }
    final repo = await authorities.open(scope, provision: true);
    final identity = [scope, string(body['release'])];
    state.transaction(() {
      state.db.execute(
        'DELETE FROM rule_grants WHERE scope=? AND release=?',
        identity,
      );
      if (rules)
        state.db.execute('INSERT INTO rule_grants VALUES(?,?)', identity);
      state.db.execute(
        'DELETE FROM write_grants WHERE scope=? AND release=?',
        identity,
      );
      if (!revoke) {
        for (final name in collections.toSet()) {
          state.db.execute('INSERT INTO write_grants VALUES(?,?,?)', [
            ...identity,
            name,
          ]);
        }
      }
    });
    return {'did': repo.did};
  }

  void _budget(String scope, String actor) {
    final now = nowSeconds();
    state.transaction(() {
      state.db.execute('DELETE FROM rulings_budget WHERE started<=?', [
        now - 3600,
      ]);
      final counts = state.one(
        'SELECT count(*) total,count(CASE WHEN actor=? THEN 1 END) '
        'personal FROM rulings_budget WHERE scope=?',
        [actor, scope],
      )!;
      if (integer(counts['total']) >= state.limit('WORKER_GAME_HOURLY', 600) ||
          integer(counts['personal']) >=
              state.limit('WORKER_ACTOR_HOURLY', 100)) {
        throw const Refused(429, 'Referee budget exceeded.');
      }
      state.db.execute('INSERT INTO rulings_budget VALUES(?,?,?)', [
        scope,
        actor,
        now,
      ]);
    });
  }

  Future<Json> decide(Json body, Repository repo) async {
    final scope = string(body['scope']);
    final release = string(body['release']);
    final actor = string(body['actor']);
    final operation = string(body['operation']);
    final action = object(body['action']);
    final data = object(action['value']);
    final create = data['kind'] == 'create';
    final requestId = string(data['requestId'], fallback: '');
    if (data['scope'] != scope ||
        data['release'] != release ||
        data['operation'] != operation ||
        !_key.hasMatch(requestId)) {
      throw const Refused(400, "Action is outside this game's scope.");
    }
    final actionUri = string(action['uri']);
    final actionCid = string(action['cid']);
    if (!actionUri.startsWith('at://$actor/${_prefix}action/') ||
        !_cid.hasMatch(actionCid)) {
      throw const Refused(403, 'Action authorship mismatch.');
    }
    final String match;
    if (create) {
      if (data.containsKey('previous'))
        throw const Refused(400, 'A creation has no previous match.');
      final resource = data['resource'];
      if (resource != null &&
          (resource is! String || !_key.hasMatch(resource))) {
        throw const Refused(400, 'Invalid resource key.');
      }
      match = fingerprint(
        resource == null
            ? [scope, 'create', actor, requestId]
            : [scope, 'resource', resource],
      );
      if (data.containsKey('match')) {
        throw const Refused(
          400,
          'A creation may declare a resource, not an existing match.',
        );
      }
    } else {
      match = string(data['match']);
      if (data['kind'] != 'transition' ||
          !_matchKey.hasMatch(match) ||
          !_cid.hasMatch(string(data['previous'], fallback: ''))) {
        throw const Refused(400, 'Invalid match revision.');
      }
    }

    final input = canonicalRulesJson(jsonDecode(string(data['payload'])));
    final reference = {'uri': actionUri, 'cid': actionCid};
    final receipt = fingerprint([scope, match, actor, requestId]);
    final module = decodeModule(body['module']);
    final host = hosts.next;
    try {
      await host.validate(module, 'rules');
    } on WasmFailure {
      throw const Refused(422, 'Rules failed integer-profile validation.');
    }
    final hash = sha(module);
    final uri = 'at://${repo.did}/$_match/$match';
    bool matches(Json? row) =>
        row != null && sameJson(object(row['value'])['action'], reference);
    for (var attempt = 0; attempt < 4; attempt++) {
      final head = await repo.head();
      final previous = await repo.record(_receipt, receipt);
      if (previous != null) {
        if (!matches(previous))
          throw const Refused(
            409,
            'Request ID already decided for another action.',
          );
        return previous;
      }
      final prior = await repo.record(_match, match);
      if (create
          ? prior != null
          : prior == null || data['previous'] != prior['cid']) {
        final duplicate = await repo.record(_receipt, receipt);
        if (matches(duplicate)) return duplicate!;
        throw Refused(409, 'Match revision changed.', {
          'latest': prior == null ? null : {'uri': uri, 'cid': prior['cid']},
        });
      }
      final old = prior == null ? null : object(prior['value']);
      if (old != null &&
          (old['release'] != release ||
              old['moduleHash'] != hash ||
              !sameJson(old['build'], body['build']) ||
              old['scope'] != scope ||
              old['status'] == 'closed')) {
        throw const Refused(409, 'Match closed or pinned to another release.');
      }
      final resource = create ? data['resource'] : old?['resource'];
      final payload = <String, Object?>{
        'kind': data['kind'],
        'resource': resource,
        'state': old == null ? null : jsonDecode(string(old['state'])),
        'payload': jsonDecode(input),
      };
      final Object? raw;
      try {
        raw = (await host.run(module, {
          'operation': operation,
          'actor': actor,
          'input': sortedJson(payload),
        }, rules: true)).result;
      } on WasmFailure {
        throw const Refused(422, 'Referee execution failed.');
      }
      if (raw is! Json) throw const Refused(422, 'Invalid referee decision.');
      if (raw.containsKey('reject')) {
        final decision = raw['reject'];
        if (decision is! String || decision.runes.length > 256)
          throw const Refused(422, 'Invalid rejection.');
        throw Refused(409, decision, {'evaluated': prior?['cid']});
      }
      final events = raw['events'] ?? const [];
      final status = raw['status'] ?? 'active';
      if (!raw.containsKey('state') ||
          events is! List ||
          events.length > 64 ||
          !_statuses.contains(status)) {
        throw const Refused(422, 'Invalid referee output.');
      }
      final state = canonicalRulesJson(raw['state']);
      final common = {
        'scope': scope,
        'release': release,
        'moduleHash': hash,
        'moduleCid': field(body, 'moduleCid'),
        'build': field(body, 'build'),
        'abi': 1,
        'sequence': old == null ? 0 : integer(old['sequence']) + 1,
        'referee': repo.did,
        'profile': 'integer-v1',
      };
      final ruling = {
        r'$type': _receipt,
        ...common,
        'match': uri,
        'action': reference,
        'actor': actor,
        'input': input,
        'operation': operation,
        'stateHash': sha(utf8.encode(state)),
        'kind': data['kind'],
        'checkpoint': state,
        'events': canonicalRulesJson(events),
        'status': status,
        if (old != null) ...{
          'previous': prior!['cid'],
          'previousReceipt': old['receipt'],
        },
      };
      final next = {
        r'$type': _match,
        ...common,
        'state': state,
        'status': status,
        'receipt': 'at://${repo.did}/$_receipt/$receipt',
        if (resource != null) 'resource': resource,
      };
      try {
        await repo.apply(head, [
          _write('create', _receipt, receipt, ruling),
          _write(old == null ? 'create' : 'update', _match, match, next),
        ]);
      } catch (error) {
        if (!unconfirmedWrite(error)) rethrow;
        final found = await repo.record(_receipt, receipt);
        if (matches(found)) return found!;
        if (error is RpcError &&
            {'InvalidSwap', 'RecordAlreadyExists'}.contains(error.code))
          continue;
        throw const Refused(
          503,
          'PDS did not confirm the ruling. Redeliver the same action.',
        );
      }
      final found = await repo.record(_receipt, receipt);
      if (matches(found)) return found!;
      throw const Refused(
        503,
        'Receipt unavailable. Redeliver the same action.',
      );
    }
    throw const Refused(409, 'Repository is busy. Redeliver this action.');
  }
}
