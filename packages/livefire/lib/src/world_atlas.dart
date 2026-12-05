/// Shared contract for plot colour atlases. Region rectangles use normalized
/// [left, top, right, bottom] coordinates with (0,0) at the PNG's top left.
class WorldAtlas {
  static const maxBytes = 1024 * 1024;
  static const maxSize = 1024;
  static const collection = 'com.holotype.world.plotAtlas';
  static String recordKey(int i, int j) => 'plot-${i}_$j';

  static Map<String, List<double>> regions(Object? value) {
    if (value == null) return {};
    if (value is! Map || value.length > 64) {
      throw const FormatException('Supply at most 64 named atlas regions.');
    }
    final result = <String, List<double>>{};
    for (final entry in value.entries) {
      final name = entry.key, rect = entry.value;
      if (name is! String ||
          !RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]{0,31}$').hasMatch(name) ||
          rect is! List ||
          rect.length != 4 ||
          !rect.every((n) => n is num && n.isFinite && n >= 0 && n <= 1)) {
        throw const FormatException(
          'Each region needs a name and [left, top, right, bottom] in 0..1.',
        );
      }
      final bounds = rect.cast<num>().map((n) => n.toDouble()).toList();
      final fixed = bounds.map((v) => (v * 65535).round()).toList();
      if (fixed[0] >= fixed[2] || fixed[1] >= fixed[3]) {
        throw const FormatException(
          'An atlas region must have positive width and height.',
        );
      }
      result[name] = bounds;
    }
    return result;
  }

  // AT Protocol record values allow integers, not floats.
  static Map<String, List<int>> encodeRegions(
    Map<String, List<double>> regions,
  ) => {
    for (final entry in regions.entries)
      entry.key: entry.value.map((v) => (v * 65535).round()).toList(),
  };
}
