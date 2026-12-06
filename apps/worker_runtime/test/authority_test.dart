import 'dart:convert';
import 'dart:io';

import 'package:livefire_worker_runtime/src/authority.dart';
import 'package:livefire_worker_runtime/src/common.dart';
import 'package:livefire_worker_runtime/src/fernet.dart';
import 'package:livefire_worker_runtime/src/runtime_state.dart';
import 'package:test/test.dart';

const _scope = 'g/did:web:studio.example.com/plot';
const _did = 'did:plc:abcdefghijklmnopqrstuvwx';
const _pds = 'https://pds.example.com';
const _collection = 'org.example.game.move';
const _key = 'AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=';

void main() {
  test('existing stored credentials decrypt with the original Fernet key', () {
    const fixture =
        'gAAAAABlU_EA_F7NLk_ESH7o6OL_srkpapzPeo1R6J9aTOi-U4gmqoTZRo2s7CQ9wluNJLg8pgZjz12L998scjQTw3oSbIvMJvA0755rXlrsVDd9KECtHJQ=';
    final box = Fernet(_key);
    expect(utf8.decode(box.open(ascii.encode(fixture))), 'fixture credential');
    final protected = box.seal(utf8.encode('another credential'));
    expect(utf8.decode(box.open(protected)), 'another credential');
    final tampered = base64Url.decode(ascii.decode(protected));
    tampered[24] ^= 1;
    expect(
      () => box.open(ascii.encode(base64UrlEncode(tampered))),
      throwsFormatException,
    );
  });

  test(
    'a game provisions one PDS identity and can replay an approved record write',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'livefire-authority-test-',
      );
      final state = _AuthorityState({
        'WORKER_DATA': temp.path,
        'WORKER_ENCRYPTION_KEY': _key,
        'WORKER_AUTHORITY_NODE': 'https://node.example.com',
        'WORKER_AUTHORITY_PDS': _pds,
      });
      try {
        final authorities = Authorities(state);
        final first = await Future.wait([
          authorities.open(_scope, provision: true),
          authorities.open(_scope, provision: true),
        ]);
        expect(first.map((repo) => repo.did), everyElement(_did));
        expect(state.registered, 1);
        expect((await authorities.open(_scope, readOnly: true)).token, isNull);
        expect((await authorities.open(_scope)).did, _did);
        expect(state.recovered, 2); // The fixture rejects the first nonce.

        final job = {
          'scope': _scope,
          'id': 'job',
          'step': 0,
          'actor': 'did:web:actor.example.com',
          'release': 'first',
        };
        final record = {r'$type': _collection, 'x': 5};
        await expectLater(
          authorities.createRecord(job, _collection, record),
          throwsA(
            isA<Refused>().having((error) => error.status, 'status', 403),
          ),
        );
        state.db.execute('INSERT INTO write_grants VALUES(?,?,?)', [
          _scope,
          'first',
          _collection,
        ]);
        final receipt = await authorities.createRecord(
          job,
          _collection,
          record,
        );
        expect(
          await authorities.createRecord(job, _collection, record),
          receipt,
        );
        expect(state.writes, 1);
        await expectLater(
          authorities.createRecord(job, _collection, {...record, 'x': 7}),
          throwsA(
            isA<Refused>().having((error) => error.status, 'status', 409),
          ),
        );
      } finally {
        state.close();
        await temp.delete(recursive: true);
      }
    },
  );
}

class _AuthorityState extends RuntimeState {
  _AuthorityState(super.values);
  int registered = 0, recovered = 0, writes = 0;
  Json? record;
  final _session = {'did': _did, 'pdsUrl': _pds, 'accessJwt': 'fixture-token'};

  @override
  Future<({int status, Object? value})> fetch(
    Uri target, {
    Object? body,
    String method = 'GET',
    Map<String, String> headers = const {},
    required int limit,
    bool sendNullBody = false,
  }) async {
    switch (target.path) {
      case '/ident/device-account':
        registered++;
        expect(object(object(body)['rotationPubJwk'])['crv'], 'P-256');
        return (status: 200, value: _session);
      case '/ident/nonce':
        expect(target.queryParameters['did'], _did);
        return (status: 200, value: {'nonce': 'nonce-$recovered'});
      case '/ident/recover':
        final request = object(body);
        final assertion = string(request['assertion']).split('.');
        final claims = object(
          jsonDecode(
            utf8.decode(base64Url.decode(base64Url.normalize(assertion[1]))),
          ),
        );
        expect(claims['iss'], _did);
        expect(claims['nonce'], 'nonce-$recovered');
        if (recovered++ == 0) {
          return (
            status: 409,
            value: {
              'error': {'code': 'invalid_nonce'},
            },
          );
        }
        return (status: 200, value: _session);
      case '/xrpc/com.atproto.repo.getRecord':
        expect(target.queryParameters['repo'], _did);
        return record == null
            ? (status: 400, value: {'error': 'RecordNotFound'})
            : (status: 200, value: record);
      case '/xrpc/com.atproto.repo.createRecord':
        final value = object(body);
        expect(headers['Authorization'], 'Bearer fixture-token');
        expect(value['repo'], _did);
        writes++;
        record = {
          'uri': 'at://$_did/$_collection/${value['rkey']}',
          'cid': 'bafyrei${'a' * 52}',
          'value': value['record'],
        };
        return (status: 200, value: record);
      default:
        throw StateError('Unexpected test endpoint');
    }
  }
}
