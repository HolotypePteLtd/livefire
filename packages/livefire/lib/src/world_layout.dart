/// World layout for the shared-world demo (the "live fire" world):
/// ONE source of truth for the node (`/v1/world/*` routes) and the
/// client — the zombie_golf demo imports this via its sibling path
/// dependency, so both sides implement the same math.
///
/// Spec v1 (keep exact):
/// - Integers only in records/events (atproto rejects floats).
///   Centimetres for world coords, millimetres for mesh-local
///   vertices, integer degrees for yaw.
/// - Flat world, +Y up, origin at the town-square centre.
/// - Town square: 2000x2000 cm centred on origin (x,z in
///   [-1000,+1000] cm). No claims, no objects — ever.
/// - Plot (i,j) covers x in [1200*i - 600, 1200*i + 400] and z in
///   [1200*j - 600, 1200*j + 400] (pitch 1200 cm = 10 m plot + 2 m
///   path). Exactly 100 sqm each. Plots with max(|i|,|j|) <= 1 do NOT
///   exist (they would overlap the square).
/// - Caps per plot: total triCount <= 100000, <= 200 objects, mesh
///   blob <= 2 MiB, <= 30 build events/minute per DID.
library;

import 'dart:math' as math;

/// Pure constants + arithmetic; no IO, no Flutter, no server deps.
final class WorldLayout {
  WorldLayout._();

  /// Town square half-extent, cm: the square is [-1000,+1000]².
  static const int squareHalfCm = 1000;

  /// Plot pitch, cm: 10 m plot + 2 m path.
  static const int plotPitchCm = 1200;

  /// Plot side, cm (1000 cm x 1000 cm = exactly 100 sqm).
  static const int plotSizeCm = 1000;

  /// Max total triangles per plot.
  static const int maxTriCountPerPlot = 100000;

  /// Max objects per plot.
  static const int maxObjectsPerPlot = 200;

  /// Max mesh blob size, bytes (2 MiB).
  static const int maxMeshBytes = 2 * 1024 * 1024;

  /// Max build events per minute per DID (enforced in-process on the
  /// node; the client mirrors it to avoid surprises).
  static const int maxBuildEventsPerMinute = 30;

  /// The client-side plot LEASE lifetime for its auto-assignment UX:
  /// after choosing a plot, the client treats its hold as expiring
  /// after 1 h (purely local state — the server has no lease
  /// knowledge; claiming is first-come-first-serve).
  static const Duration leaseTtl = Duration(hours: 1);

  /// How many rings the spiral enumerates (ring r = max(|i|,|j|), so
  /// this covers |i|,|j| <= spiralRingBound): rings 2..64 hold
  /// 16624 plots — far beyond any demo world. The enumeration is
  /// deterministic and pure.
  static const int spiralRingBound = 64;

  /// Whether plot (i,j) exists at all: plots with max(|i|,|j|) <= 1
  /// would overlap the town square and do not exist — claim/build is
  /// rejected for them. So (2,2), (0,2) and (-3,-1) exist; (1,1),
  /// (0,-1), (1,0) do not.
  static bool plotExists(int i, int j) =>
      i.abs() > 1 || j.abs() > 1;

  /// Whether the world point (x,z) is inside the town square.
  static bool inTownSquare(int x, int z) =>
      x >= -squareHalfCm &&
      x <= squareHalfCm &&
      z >= -squareHalfCm &&
      z <= squareHalfCm;

  /// Inclusive lower x bound of plot i's ground.
  static int plotMinX(int i) => plotPitchCm * i - 600;

  /// Inclusive upper x bound of plot i's ground.
  static int plotMaxX(int i) => plotPitchCm * i + 400;

  /// Inclusive lower z bound of plot j's ground.
  static int plotMinZ(int j) => plotPitchCm * j - 600;

  /// Inclusive upper z bound of plot j's ground.
  static int plotMaxZ(int j) => plotPitchCm * j + 400;

  /// Whether world point (x,z) lies on the ground of plot (i,j).
  static bool inPlot(int x, int z, int i, int j) =>
      x >= plotMinX(i) && x <= plotMaxX(i) && z >= plotMinZ(j) && z <= plotMaxZ(j);

  /// The plot containing world point (x,z), or null for the town
  /// square (and any path strip between plots — a point is "on a
  /// plot" only within its [plotMin,plotMax] ground box).
  static (int, int)? plotAt(int x, int z) {
    if (inTownSquare(x, z)) return null;
    final i = ((x + 600) / plotPitchCm).floor();
    final j = ((z + 600) / plotPitchCm).floor();
    if (!inPlot(x, z, i, j)) return null; // on a path strip
    return plotExists(i, j) ? (i, j) : null;
  }

  /// The centre of plot (i,j), cm.
  static (int, int) plotCentre(int i, int j) =>
      (plotMinX(i) + plotSizeCm ~/ 2, plotMinZ(j) + plotSizeCm ~/ 2);

  /// The spiral enumeration of every plot, innermost ring first: the
  /// CLIENT's auto-assignment order — pick the first plot in this
  /// enumeration that GET /v1/world/plots shows as free (the server
  /// stays first-come-first-serve by claim arrival).
  ///
  /// A plot's ring is max(|i|,|j|) — ring 2 hugs the town square, and
  /// the spiral winds outward from there ("inward … around the
  /// square": successive players are placed as close to the square as
  /// there is room). Within a ring, plots are ordered by
  ///
  /// 1. angle atan2(zCentre, xCentre), ascending — a clockwise sweep
  ///    in the demo's top-down view (x east, z south), starting at
  ///    east;
  /// 2. then distance from the origin,
  /// 3. then (i, j) — fully deterministic, no ties left.
  ///
  /// The order is a pure function of the layout constants, so node
  /// and client agree plot-for-plot. Materialized once and cached.
  static List<(int, int)> get plotSpiral => _spiral ??= _buildSpiral();

  static List<(int, int)>? _spiral;

  static List<(int, int)> _buildSpiral() {
    final plots = <(int, int)>[];
    for (var i = -spiralRingBound; i <= spiralRingBound; i++) {
      for (var j = -spiralRingBound; j <= spiralRingBound; j++) {
        if (plotExists(i, j)) plots.add((i, j));
      }
    }
    int compare((int, int) a, (int, int) b) {
      final ringA = maxRing(a.$1, a.$2);
      final ringB = maxRing(b.$1, b.$2);
      if (ringA != ringB) return ringA.compareTo(ringB);
      final angleA = _angleOf(a);
      final angleB = _angleOf(b);
      if (angleA != angleB) return angleA.compareTo(angleB);
      final distA = _distanceOf(a);
      final distB = _distanceOf(b);
      if (distA != distB) return distA.compareTo(distB);
      if (a.$1 != b.$1) return a.$1.compareTo(b.$1);
      return a.$2.compareTo(b.$2);
    }

    plots.sort(compare);
    return List.unmodifiable(plots);
  }

  static int maxRing(int i, int j) => i.abs() > j.abs() ? i.abs() : j.abs();

  static double _angleOf((int, int) plot) {
    final (x, z) = plotCentre(plot.$1, plot.$2);
    return math.atan2(z.toDouble(), x.toDouble());
  }

  static double _distanceOf((int, int) plot) {
    final (x, z) = plotCentre(plot.$1, plot.$2);
    final fx = x.toDouble();
    final fz = z.toDouble();
    return math.sqrt(fx * fx + fz * fz);
  }

}
