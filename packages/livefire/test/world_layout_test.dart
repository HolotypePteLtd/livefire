import 'package:livefire/engine.dart';
import 'package:test/test.dart';

void main() {
  group('WorldLayout (spec v1, exact)', () {
    test('plot bounds are 1000 cm wide with the 1200 cm pitch', () {
      // The spec's worked example: plot (i,j) covers
      // [1200i-600, 1200i+400] on both axes.
      expect(WorldLayout.plotMinX(0), -600);
      expect(WorldLayout.plotMaxX(0), 400);
      expect(WorldLayout.plotMinX(2), 1800);
      expect(WorldLayout.plotMaxX(2), 2800);
      expect(WorldLayout.plotMinZ(-3), -4200);
      expect(WorldLayout.plotMaxZ(-3), -3200);
      // Exactly 100 sqm (1000x1000 cm).
      expect(
        WorldLayout.plotMaxX(5) - WorldLayout.plotMinX(5) + 1 - 1,
        WorldLayout.plotSizeCm,
      );
      expect(WorldLayout.plotSizeCm * WorldLayout.plotSizeCm, 1000000);
    });

    test('plots overlapping the town square do not exist', () {
      for (var i = -2; i <= 2; i++) {
        for (var j = -2; j <= 2; j++) {
          expect(
            WorldLayout.plotExists(i, j),
            !(i.abs() <= 1 && j.abs() <= 1),
            reason: 'plot ($i,$j)',
          );
        }
      }
      // ...and everything with max(|i|,|j|) >= 2 does — including
      // edge-adjacent plots like (0,2) whose x range starts at -600.
      expect(WorldLayout.plotExists(2, 2), isTrue);
      expect(WorldLayout.plotExists(0, 2), isTrue);
      expect(WorldLayout.plotExists(-2, 5), isTrue);
      expect(WorldLayout.plotExists(-3, -1), isTrue);
      expect(WorldLayout.plotExists(1, -4), isTrue);
    });

    test('town square membership', () {
      expect(WorldLayout.inTownSquare(0, 0), isTrue);
      expect(WorldLayout.inTownSquare(-1000, 1000), isTrue); // inclusive
      expect(WorldLayout.inTownSquare(1001, 0), isFalse);
      expect(WorldLayout.inTownSquare(0, -1001), isFalse);
    });

    test('plotAt maps world points to plots; square and paths map null',
        () {
      expect(WorldLayout.plotAt(0, 0), isNull); // square centre
      expect(WorldLayout.plotAt(1000, 1000), isNull); // square corner
      // On plot (2,2)'s ground.
      expect(WorldLayout.plotAt(1800, 1800), (2, 2));
      expect(WorldLayout.plotAt(2800, 2400), (2, 2));
      // On plot (-3, 4).
      expect(WorldLayout.plotAt(-4200, 4200), (-3, 4));
      // The path strip between plots (2,2) and (3,2): x in (2800,3000).
      expect(WorldLayout.plotAt(2900, 1800), isNull);
      // Inside the square's nonexistent inner ring.
      expect(WorldLayout.plotAt(200, 200), isNull);
      // A coordinate on an existing plot's ground maps to it.
      expect(WorldLayout.plotAt(-600, 1800), (0, 2));
    });

    test('caps are the spec numbers', () {
      expect(WorldLayout.maxTriCountPerPlot, 100000);
      expect(WorldLayout.maxObjectsPerPlot, 200);
      expect(WorldLayout.maxMeshBytes, 2 * 1024 * 1024);
      expect(WorldLayout.maxBuildEventsPerMinute, 30);
    });
  });

  group('WorldLayout.plotSpiral (auto-assignment order)', () {
    test('is deterministic, complete and within the bound', () {
      final spiral = WorldLayout.plotSpiral;
      // Same cached instance: a pure function of the constants.
      expect(identical(WorldLayout.plotSpiral, spiral), isTrue);
      // Every plot in the bound appears exactly once.
      expect(spiral.toSet().length, spiral.length);
      final maxRing = spiral
          .map((p) => p.$1.abs() > p.$2.abs() ? p.$1.abs() : p.$2.abs())
          .reduce((a, b) => a > b ? a : b);
      expect(maxRing, WorldLayout.spiralRingBound);
      expect(
        spiral.length,
        (2 * WorldLayout.spiralRingBound + 1) *
                (2 * WorldLayout.spiralRingBound + 1) -
            9, // minus the inner 3x3
      );
    });

    test('starts on ring 2, sweeping clockwise from east', () {
      final spiral = WorldLayout.plotSpiral;
      // Ring 2 first: the 16 plots with max(|i|,|j|) == 2, hugging the
      // square. atan2(zCentre, xCentre) ascending = clockwise in the
      // top-down view, starting just north of west: (-2,0), winding
      // west -> north -> east -> south. The exact order is pinned so
      // node and client can never disagree.
      final ring2 =
          spiral.take(16).map((p) => '(${p.$1},${p.$2})').join(' ');
      expect(
        ring2,
        '(-2,0) (-2,-1) (-2,-2) (-1,-2) (0,-2) (1,-2) (2,-2) (2,-1) '
        '(2,0) (2,1) (2,2) (1,2) (0,2) (-1,2) (-2,2) (-2,1)',
      );
      // ...then ring 3 continues the sweep at (-3,0).
      expect('(${spiral[16].$1},${spiral[16].$2})', '(-3,0)');
    });

    test('lease TTL and ring bound are the spec values', () {
      expect(WorldLayout.leaseTtl, const Duration(hours: 1));
      expect(WorldLayout.spiralRingBound, greaterThanOrEqualTo(64));
    });
  });
}
