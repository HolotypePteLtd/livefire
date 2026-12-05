import 'dart:io';
import 'dart:isolate';

import 'package:livefire_server/livefire_server.dart';
import 'package:test/test.dart';

/// Multi-connection replay-safety checks (architecture review §6,
/// "Store atomicity and cursor order"): two isolates, two independent
/// SQLite connections on ONE database file, racing claims and objects
/// through the same store API the node uses.
///
/// The contract under test: exactly one winner per plot, one event per
/// winner, gapless event seqs (the committed-prefix guarantee — a
/// reader paging `seq > after` never skips a committed event), and cap
/// arithmetic that never exceeds the limits under concurrency.
void main() {
  test('two connections racing claims: one winner, gapless committed seq',
      () async {
    final dir = await Directory.systemTemp.createTemp('world-race-');
    addTearDown(() => dir.delete(recursive: true));
    final dbPath = '${dir.path}/race.db';

    const plots = [(2, 2), (2, 3), (3, 2), (3, 3), (4, 2), (5, 5)];
    final results = await Future.wait([
      for (var worker = 0; worker < 2; worker++)
        Isolate.run(() => _raceClaims(dbPath, worker, plots)),
    ]);
    // Flatten: worker x plot -> ok?
    final outcomes = [
      for (final worker in results) ...worker,
    ];

    final store = NodeStore.open(dbPath);
    addTearDown(store.close);

    // Exactly one winner per plot.
    for (var p = 0; p < plots.length; p++) {
      final winners = outcomes
          .where((o) => o.plotIndex == p && o.ok)
          .length;
      expect(winners, 1, reason: 'plot ${plots[p]} had $winners winners');
    }
    // One event per winner, and the seqs are gapless from 1 — the
    // committed-prefix contract for `seq > after` paging.
    final plotsClaimed = store.listWorldPlots();
    expect(plotsClaimed, hasLength(plots.length));
    final events = store.worldEventsAfter(0, limit: 1000);
    expect(events, hasLength(plots.length));
    expect(events.map((e) => e.type).every((t) => t == 'claim'), isTrue);
    for (var i = 0; i < events.length; i++) {
      expect(events[i].seq, i + 1,
          reason: 'event $i broke the gapless committed prefix');
    }
  });

  test('concurrent objects on one plot: caps hold, counters match events',
      () async {
    final dir = await Directory.systemTemp.createTemp('world-race-');
    addTearDown(() => dir.delete(recursive: true));
    final dbPath = '${dir.path}/race.db';

    // Seed one claim.
    final seed = NodeStore.open(dbPath);
    final claim = seed.claimWorldPlot(
        did: 'did:plc:owner', plotI: 2, plotJ: 2, payload: {});
    expect(claim.ok, isTrue);
    seed.close();

    final outcomes = await Future.wait([
      for (var worker = 0; worker < 3; worker++)
        Isolate.run(() => _raceObjects(dbPath, worker)),
    ]);
    final attempts = [for (final worker in outcomes) ...worker];

    final store = NodeStore.open(dbPath);
    addTearDown(store.close);
    final plot = store.worldPlotAt(2, 2)!;
    expect(plot.objectCount, lessThanOrEqualTo(200));
    expect(plot.triCount, lessThanOrEqualTo(100000));

    // Counters == successful object events (they commit together).
    final objectEvents =
        store.worldEventsAfter(0, limit: 1000).where((e) => e.type == 'object');
    expect(objectEvents.length, plot.objectCount);
    expect(plot.triCount, 60000 * plot.objectCount);
    // Every attempt either committed exactly one event or was refused.
    expect(attempts.where((o) => o.ok).length, plot.objectCount);
    // The over-cap attempts were domain refusals, never errors.
    expect(
      attempts.where((o) => !o.ok).map((o) => o.code).toSet(),
      {'tri_limit'},
    );
    // Gapless prefix again (claim + objects).
    final events = store.worldEventsAfter(0, limit: 1000);
    for (var i = 0; i < events.length; i++) {
      expect(events[i].seq, i + 1);
    }
  });
}

class _Outcome {
  _Outcome(this.plotIndex, this.ok, this.seq, this.code);
  final int plotIndex;
  final bool ok;
  final int? seq;
  final String? code;
}

/// Runs in its own isolate: its OWN NodeStore connection on the shared
/// file, claiming every plot with a DID unique to this worker.
Future<List<_Outcome>> _raceClaims(
    String dbPath, int worker, List<(int, int)> plots) async {
  final store = NodeStore.open(dbPath);
  try {
    final outcomes = <_Outcome>[];
    for (var i = 0; i < plots.length; i++) {
      final (i0, j0) = plots[i];
      final result = store.claimWorldPlot(
        did: 'did:plc:w$worker-p$i',
        plotI: i0,
        plotJ: j0,
        payload: {'worker': worker},
      );
      outcomes.add(_Outcome(i, result.ok, result.seq, result.code));
    }
    return outcomes;
  } finally {
    store.close();
  }
}

/// Runs in its own isolate: 3 x 60000-triangle objects (cap 100000 →
/// at most ONE succeeds).
Future<List<_Outcome>> _raceObjects(String dbPath, int worker) async {
  final store = NodeStore.open(dbPath);
  try {
    final outcomes = <_Outcome>[];
    for (var i = 0; i < 3; i++) {
      final result = store.addWorldObject(
        did: 'did:plc:owner',
        plotI: 2,
        plotJ: 2,
        triCount: 60000,
        payload: {'worker': worker, 'i': i},
      );
      outcomes.add(_Outcome(0, result.ok, result.seq, result.code));
    }
    return outcomes;
  } finally {
    store.close();
  }
}
