import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:livefire/engine.dart';

/// Keep only image chunks. Limit both input and inflated data before passing
/// them to the pixel decoder. Ancillary compressed metadata is never decoded.
({Uint8List bytes, int size}) validateAtlasPng(Uint8List input) {
  Never invalid() => throw const FormatException(
    'Use an opaque, square PNG up to 1024 pixels and 1 MiB.',
  );
  const signature = [137, 80, 78, 71, 13, 10, 26, 10];
  if (input.length < 45 || input.length > WorldAtlas.maxBytes) invalid();
  for (var i = 0; i < signature.length; i++) {
    if (input[i] != signature[i]) invalid();
  }
  final data = ByteData.sublistView(input);
  final clean = BytesBuilder(copy: false)..add(signature);
  var size = 0, ended = false, hasImage = false;
  var expectedBytes = 0;
  final compressed = BytesBuilder(copy: false);
  for (var at = 8; at < input.length;) {
    if (input.length - at < 12) invalid();
    final length = data.getUint32(at);
    final end = at + 12 + length;
    if (end > input.length) invalid();
    final type = String.fromCharCodes(input, at + 4, at + 8);
    if (at == 8 && type != 'IHDR') invalid();
    if (type == 'IHDR') {
      if (at != 8 || length != 13) invalid();
      size = data.getUint32(at + 8);
      if (size < 1 ||
          size > WorldAtlas.maxSize ||
          data.getUint32(at + 12) != size) {
        invalid();
      }
      final depth = input[at + 16], color = input[at + 17];
      final channels = const {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[color];
      if (channels == null ||
          !const [1, 2, 4, 8, 16].contains(depth) ||
          (color == 3 && depth == 16) ||
          (color != 0 && color != 3 && depth < 8) ||
          input[at + 18] != 0 ||
          input[at + 19] != 0 ||
          input[at + 20] > 1) {
        invalid();
      }
      final passes = input[at + 20] == 0
          ? const [(0, 0, 1, 1)]
          : const [
              (0, 0, 8, 8),
              (4, 0, 8, 8),
              (0, 4, 4, 8),
              (2, 0, 4, 4),
              (0, 2, 2, 4),
              (1, 0, 2, 2),
              (0, 1, 1, 2),
            ];
      for (final (x, y, dx, dy) in passes) {
        if (x >= size || y >= size) continue;
        final columns = (size - x + dx - 1) ~/ dx;
        final rows = (size - y + dy - 1) ~/ dy;
        expectedBytes += rows * (1 + ((columns * channels * depth + 7) ~/ 8));
      }
    }
    if (type == 'IDAT') {
      hasImage = true;
      compressed.add(Uint8List.sublistView(input, at + 8, end - 4));
    }
    if (type == 'IEND') {
      if (end != input.length ||
          length != 0 ||
          data.getUint32(end - 4) != 0xae426082) {
        invalid();
      }
      ended = true;
    }
    if (const {'IHDR', 'PLTE', 'tRNS', 'IDAT', 'IEND'}.contains(type)) {
      clean.add(Uint8List.sublistView(input, at, end));
    } else if (type == 'acTL' || (input[at + 4] & 32) == 0) {
      invalid();
    }
    at = end;
  }
  if (!ended || !hasImage) invalid();
  final bytes = clean.takeBytes();
  try {
    final limit = _InflateLimit(expectedBytes);
    final inflater = zlib.decoder.startChunkedConversion(limit);
    final idat = compressed.takeBytes();
    for (var at = 0; at < idat.length; at += 1024) {
      inflater.add(
        Uint8List.sublistView(idat, at, (at + 1024).clamp(0, idat.length)),
      );
    }
    inflater.close();
    if (limit.remaining != 0) invalid();
    final pixels = img.decodePng(bytes);
    if (pixels == null || pixels.width != size || pixels.height != size) {
      invalid();
    }
    for (final pixel in pixels) {
      if (pixel.aNormalized != 1.0) invalid();
    }
  } catch (_) {
    invalid();
  }
  return (bytes: bytes, size: size);
}

class _InflateLimit implements Sink<List<int>> {
  _InflateLimit(this.remaining);
  int remaining;
  @override
  void add(List<int> bytes) {
    remaining -= bytes.length;
    if (remaining < 0) {
      throw const FormatException('Oversized PNG pixel stream');
    }
  }

  @override
  void close() {}
}
