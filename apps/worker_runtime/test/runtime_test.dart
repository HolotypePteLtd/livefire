import 'dart:convert';
import 'dart:io';

import 'package:livefire_worker_runtime/src/admin.dart';
import 'package:livefire_worker_runtime/src/authority.dart';
import 'package:livefire_worker_runtime/src/common.dart';
import 'package:livefire_worker_runtime/src/jobs.dart';
import 'package:livefire_worker_runtime/src/referee.dart';
import 'package:livefire_worker_runtime/src/rooms.dart';
import 'package:livefire_worker_runtime/src/runtime_state.dart';
import 'package:livefire_worker_runtime/src/wasm_host.dart';
import 'package:livefire_worker_runtime/worker_runtime.dart';
import 'package:test/test.dart';

const _scope = 'g/did:web:studio.example.com/example';
const _actor = 'did:web:player.example.com';
final _release = 'bafyrei${'a' * 52}';
final _build = {
  'uri': 'at://did:web:studio.example.com/sg.com.holotype.game.build/a',
  'cid': _release,
};
final _binary =
    Platform.environment['WORKER_WASM_HOST'] ??
    File('wasm_host/target/debug/livefire-wasm-host').absolute.path;
final _key = base64UrlEncode(List<int>.generate(32, (index) => index));

List<int> _fixture(String name) =>
    File('test/fixtures/$name.wasm').readAsBytesSync();

Json _job(
  String module, {
  String actor = _actor,
  String scope = _scope,
  String id = 'request-20261205-01',
  List<String> capabilities = const [],
}) => {
  'scope': scope,
  'release': _release,
  'actor': actor,
  'requestId': id,
  'module': base64Encode(_fixture(module)),
  'operation': 'compute',
  'input': {},
  'capabilities': capabilities,
};

final _refusal = isA<Refused>();
Matcher _status(int status) =>
    _refusal.having((e) => e.status, 'status', status);

void main() {
  late Directory directory;
  late _State state;
  late Authorities authorities;
  late JobHosts hosts;
  late Jobs jobs;
  late Map<String, String> env;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('livefire-worker-test-');
    final profiles = File('${directory.path}/profiles.json');
    await profiles.writeAsString(
      jsonEncode({
        'default': {
          'url': 'https://provider.example/work',
          'resultField': 'data',
        },
      }),
    );
    env = {
      'WORKER_DATA': directory.path,
      'WORKER_ENCRYPTION_KEY': _key,
      'WORKER_WASM_HOST': _binary,
      'WORKER_PROFILES': profiles.path,
    };
    state = _State(env);
    hosts = JobHosts(state.binary);
    authorities = Authorities(state);
    jobs = Jobs(state, hosts, authorities);
  });

  tearDown(() async {
    await hosts.close();
    state.close();
    await directory.delete(recursive: true);
  });

  test(
    'fresh job instances keep the worker ABI and authenticated actor',
    () async {
      final host = hosts.next;
      final input = {
        'operation': 'echo',
        'actor': _actor,
        'input': {'n': 7},
      };
      expect((await host.run(_fixture('echo'), input)).result, input);
      expect((await host.run(_fixture('counter'), input)).result, 1);
      expect((await host.run(_fixture('counter'), input)).result, 1);
      await expectLater(
        host.validate(_fixture('host-call'), 'room'),
        throwsA(isA<WasmFailure>()),
      );
      await expectLater(
        host.validate(_fixture('float-result'), 'rules'),
        throwsA(isA<WasmFailure>()),
      );
    },
  );

  test(
    'provider key stays on the host and a retry returns the same effect',
    () async {
      final body = _job('host-call', capabilities: ['provider:sample']);
      jobs.configure({
        ...body,
        'binding': 'sample',
        'secret': 'fixture-key',
        'profile': 'default',
      });
      expect(await jobs.invoke(body), {
        'result': {'accepted': true},
      });
      expect(await jobs.invoke(body), {
        'result': {'accepted': true},
      });
      expect(state.calls, 1);
      expect(state.authorization, 'Bearer fixture-key');
      expect(
        jobs.snapshot(
          jobs.accept(body, asynchronous: false),
        )['confirmedEffects'],
        1,
      );
      expect(
        () => jobs.accept({...body, 'input': 2}, asynchronous: false),
        throwsA(_status(409)),
      );
      await expectLater(
        jobs.invoke({
          ...body,
          'requestId': 'unauthorized-effect-01',
          'capabilities': [],
        }),
        throwsA(_status(403)),
      );
    },
  );

  test(
    'an unconfirmed provider call requires reconciliation before resuming',
    () async {
      final body = _job('host-call', capabilities: ['provider:sample']);
      jobs.configure({
        ...body,
        'binding': 'sample',
        'secret': 'fixture-key',
        'profile': 'default',
      });
      state.failProvider = true;
      final id = jobs.accept(body, asynchronous: true);
      await jobs.executeOne(id);
      expect(jobs.snapshot(id)['status'], 'uncertain');
      state.db.execute("UPDATE jobs SET status='running',lease=0 WHERE id=?", [
        id,
      ]);
      await jobs.executeOne(id);
      expect(state.calls, 1);
      expect(jobs.snapshot(id)['status'], 'uncertain');
      reconcile(state, id, '{"confirmed":true}');
      await jobs.executeOne(id);
      expect(jobs.snapshot(id)['result'], {'confirmed': true});
      expect(state.calls, 1);
    },
  );

  test(
    'an idempotent provider recovers an interrupted request with the same key',
    () async {
      final body = _job('host-call', capabilities: ['provider:sample']);
      await File(env['WORKER_PROFILES']!).writeAsString(
        jsonEncode({
          'default': {
            'url': 'https://provider.example/work',
            'resultField': 'data',
            'idempotent': true,
          },
        }),
      );
      jobs.configure({
        ...body,
        'binding': 'sample',
        'secret': 'fixture-key',
        'profile': 'default',
      });
      state.failProvider = true;
      final id = jobs.accept(body, asynchronous: true);
      await jobs.executeOne(id);
      state.db.execute("UPDATE jobs SET status='running',lease=0 WHERE id=?", [
        id,
      ]);
      state.failProvider = false;
      await jobs.executeOne(id);
      expect(jobs.snapshot(id)['result'], {'accepted': true});
      expect(state.ids, hasLength(2));
      expect(state.ids.toSet(), hasLength(1));
    },
  );

  test(
    'private state rejects stale writes and is isolated per actor and scope',
    () async {
      final write = _job('state-write', capabilities: ['state.write']);
      expect(await jobs.invoke(write), {
        'result': {'version': 1},
      });
      expect(await jobs.invoke(write), {
        'result': {'version': 1},
      });
      await expectLater(
        jobs.invoke({...write, 'requestId': 'another-state-write-01'}),
        throwsA(_status(409)),
      );
      final read = _job(
        'state-read',
        id: 'first-state-read-01',
        capabilities: ['state.read'],
      );
      expect(await jobs.invoke(read), {
        'result': {'version': 1, 'value': 7},
      });
      expect(
        await jobs.invoke({...read, 'actor': 'did:web:other.example.com'}),
        {
          'result': {'version': 0, 'value': null},
        },
      );
      expect(
        await jobs.invoke({
          ...read,
          'scope': 'g/did:web:other.example.com/other',
        }),
        {
          'result': {'version': 0, 'value': null},
        },
      );
      await expectLater(
        jobs.invoke({...read, 'actor': ''}),
        throwsA(_status(400)),
      );
    },
  );

  test(
    'SQLite backup and restore resume a checkpoint in a fresh host',
    () async {
      final body = _job('checkpoint');
      final id = jobs.accept(body, asynchronous: true);
      await jobs.executeOne(id);
      expect(jobs.snapshot(id)['step'], 1);
      final saved = File('${directory.path}/backup.sqlite3');
      final restore = await Directory('${directory.path}/restore').create();
      await backup(File('${directory.path}/workers.sqlite3'), saved);
      await backup(saved, File('${restore.path}/workers.sqlite3'));
      final recovered = RuntimeState({...env, 'WORKER_DATA': restore.path});
      final newHosts = JobHosts(state.binary);
      try {
        final restarted = Jobs(recovered, newHosts, Authorities(recovered));
        expect(restarted.accept(body, asynchronous: true), id);
        await restarted.executeOne(id);
        expect(restarted.snapshot(id)['result'], {'done': true});
      } finally {
        await newHosts.close();
        recovered.close();
      }
      expect(
        jobs.owned({...body, 'jobId': id}, cancel: true)['status'],
        'cancelled',
      );
    },
  );

  test('paused jobs require the correct owner and step', () async {
    final body = _job('pause');
    final id = jobs.accept(body, asynchronous: true);
    await jobs.executeOne(id);
    expect(jobs.snapshot(id)['status'], 'paused');
    expect(await jobs.executeOne(id), false);
    final control = {...body, 'jobId': id, 'step': 1};
    expect(
      () => jobs.owned({...control, 'actor': 'other'}, resume: true),
      throwsA(_status(404)),
    );
    expect(
      () => jobs.owned({...control, 'step': 2}, resume: true),
      throwsA(_status(409)),
    );
    expect(jobs.owned(control, resume: true)['status'], 'queued');
    await jobs.executeOne(id);
    expect(jobs.snapshot(id)['result'], {'done': true});
  });

  test(
    'room snapshots share state across players and different releases get a new store',
    () async {
      final rooms = Rooms(WasmHost(_binary));
      final body = {
        'publisher': 'did:web:studio.example.com',
        'scope': _scope,
        'release': _release,
        'room': 'a' * 64,
        'actor': _actor,
        'lifetime': 30,
        'module': base64Encode(_fixture('counter')),
        'capacity': 2,
        'tickHz': 5,
      };
      try {
        final first = await rooms.join(body);
        await expectLater(rooms.join(body), throwsA(_status(409)));
        final second = await rooms.join({
          ...body,
          'actor': 'did:web:second.example.com',
        });
        await expectLater(
          rooms.join({...body, 'actor': 'did:web:third.example.com'}),
          throwsA(_status(409)),
        );
        final streams = await Future.wait([
          rooms.stream(first['ticket'] as String),
          rooms.stream(second['ticket'] as String),
        ]);
        expect(
          await Future.wait(streams.map((stream) => stream.first)),
          everyElement(isNotEmpty),
        );
        final third = await rooms.join({
          ...body,
          'release': 'bafyrei${'b' * 52}',
        });
        expect(third['ticket'], isNot(first['ticket']));
        await expectLater(
          rooms.validate({'module': base64Encode(_fixture('host-call'))}),
          throwsA(_status(422)),
        );
      } finally {
        await rooms.close();
      }
    },
  );

  test(
    'referee publishes a receipt once and rejects an outdated revision',
    () async {
      final referee = Referee(state, authorities, hosts);
      final repository = _Repo(authorities);
      Json action(
        String id, {
        String kind = 'create',
        String? previous,
        String? match,
      }) => {
        'scope': _scope,
        'actor': _actor,
        'release': _release,
        'operation': 'move',
        'module': base64Encode(_fixture('ruling')),
        'moduleCid': _release,
        'build': _build,
        'action': {
          'uri': 'at://$_actor/sg.com.holotype.game.action/$id',
          'cid': _release,
          'value': {
            'kind': kind,
            'requestId': id,
            'operation': 'move',
            'payload': '{}',
            'scope': _scope,
            'release': _release,
            if (previous != null) 'previous': previous,
            if (match != null) 'match': match,
          },
        },
      };
      final create = action('create-one');
      final receipt = await referee.decide(create, repository);
      expect(await referee.decide(create, repository), receipt);
      final receiptValue = object(receipt['value']);
      final match = string(receiptValue['match']).split('/').last;
      final prior = await repository.record(
        'sg.com.holotype.game.match',
        match,
      );
      final previous = string(prior!['cid']);
      await referee.decide(
        action(
          'transition-one',
          kind: 'transition',
          previous: previous,
          match: match,
        ),
        repository,
      );
      await expectLater(
        referee.decide(
          action(
            'transition-two',
            kind: 'transition',
            previous: previous,
            match: match,
          ),
          repository,
        ),
        throwsA(_status(409)),
      );
    },
  );

  test(
    'operator routes require a distinct token and omit sensitive data',
    () async {
      final runtime = WorkerRuntime({
        ...env,
        'WORKER_EXECUTOR_TOKEN': 'a' * 40,
        'WORKER_OPERATOR_TOKEN': 'b' * 40,
      });
      final port = (await runtime.start(
        InternetAddress.loopbackIPv4,
        0,
        0,
      )).executor;
      final client = HttpClient();
      Future<(int, Json)> get(
        String path,
        String token, {
        String method = 'GET',
      }) async {
        final request = await client.openUrl(
          method,
          Uri.parse('http://127.0.0.1:$port$path'),
        );
        request.headers.set('Authorization', "Bearer ${token * 40}");
        final reply = await request.close();
        return (
          reply.statusCode,
          object(jsonDecode(await reply.transform(utf8.decoder).join())),
        );
      }

      try {
        final id = runtime.jobs.accept(_job('echo'), asynchronous: false);
        expect((await get('/operator/health', 'a')).$1, 401);
        final health = await get('/operator/health', 'b');
        expect(health.$1, 200);
        expect(health.$2, {'database': 'ready'});
        expect((await get('/operator/jobs', 'b', method: 'POST')).$1, 405);
        expect((await get('/operator/jobs?status=invalid', 'b')).$1, 400);
        final data = (await get('/operator/jobs?status=queued', 'b')).$2;
        final row = object((data['jobs'] as List).single);
        expect(row['id'], id);
        expect(
          row.keys,
          unorderedEquals([
            'id',
            'scope',
            'release',
            'status',
            'step',
            'created',
          ]),
        );
      } finally {
        client.close();
        await runtime.close();
      }
    },
  );
}

class _State extends RuntimeState {
  _State(super.values);
  var calls = 0;
  var failProvider = false;
  String? authorization;
  final ids = <String>[];

  @override
  Future<({int status, Object? value})> fetch(
    Uri target, {
    Object? body,
    String method = 'GET',
    Map<String, String> headers = const {},
    required int limit,
    bool sendNullBody = false,
  }) async {
    expect(target.origin, 'https://provider.example');
    calls++;
    authorization = headers['Authorization'];
    ids.add(headers['Idempotency-Key']!);
    if (failProvider)
      throw const SocketException('Fixture dropped the provider reply');
    return (
      status: 200,
      value: {
        'data': {'accepted': true},
      },
    );
  }
}

class _Repo extends Repository {
  _Repo(Authorities service)
    : super(
        service,
        'did:web:referee.example',
        Uri.parse('https://fixture.example'),
        null,
      );
  final _records = <String, Json>{};
  var _revision = 0;

  @override
  Future<String> head() async => '$_revision';

  @override
  Future<Json?> record(String collection, String key) async =>
      _records['$collection/$key'];

  @override
  Future<void> apply(String commit, List<Json> writes) async {
    if (commit != '$_revision') throw RpcError(400, {'error': 'InvalidSwap'});
    _revision++;
    for (final write in writes) {
      final path = "${write['collection']}/${write['rkey']}";
      _records[path] = {
        'uri': 'at://$did/$path',
        'cid': 'bafyrei${String.fromCharCode(97 + _revision) * 52}',
        'value': write['value'],
      };
    }
  }
}
