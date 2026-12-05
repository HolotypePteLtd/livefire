/// A DAG-CBOR decoder for the atproto firehose: the frames
/// `com.atproto.sync.subscribeRepos` sends are a header map plus, for
/// commits, a message whose `blocks` field is an array of length-prefixed
/// CID+CBOR blocks — the records themselves. The SDK's encoder
/// (`multiformats`' `dagCborEncode`) has no decoder; this is the subset
/// DAG-CBOR allows (no indefinite lengths, text keys only, CID links as
/// tag 42), decoded into the atproto JSON shapes: links `{"/": cid}`,
/// byte strings [Uint8List].
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:multiformats/multiformats.dart';

/// A decoded value at [offset]: the value and where the next item starts.
typedef DecodedAt = (Object? value, int offset);

/// Decodes one DAG-CBOR item at [offset]; [FormatException] when the bytes
/// are not DAG-CBOR.
DecodedAt decodeAt(Uint8List bytes, int offset) {
  if (offset >= bytes.length) {
    throw const FormatException('DAG-CBOR: unexpected end of input');
  }
  final initial = bytes[offset++];
  final major = initial >> 5, info = initial & 0x1f;
  switch (major) {
    case 0:
      final (value, next) = _uint(bytes, offset, info);
      return (value, next);
    case 1:
      final (value, next) = _uint(bytes, offset, info);
      return (-1 - value, next);
    case 2:
      final (length, start) = _length(bytes, offset, info);
      final end = start + length;
      if (end > bytes.length) {
        throw const FormatException('DAG-CBOR: byte string runs past the end');
      }
      return (Uint8List.sublistView(bytes, start, end), end);
    case 3:
      final (length, start) = _length(bytes, offset, info);
      final end = start + length;
      if (end > bytes.length) {
        throw const FormatException('DAG-CBOR: text runs past the end');
      }
      return (
        utf8.decode(bytes.sublist(start, end), allowMalformed: false),
        end,
      );
    case 4:
      return _sequence(bytes, offset, info, major);
    case 5:
      return _sequence(bytes, offset, info, major);
    case 6:
      // Only the CID link tag (42); its number is a uint argument.
      final (tag, afterTag) = _uint(bytes, offset, info);
      if (tag != 42) {
        throw FormatException('DAG-CBOR: tag $tag is not allowed');
      }
      final (inner, next) = decodeAt(bytes, afterTag);
      final link = _cidLink(inner);
      return (link, next);
    case 7:
      return _simple(bytes, offset, info);
    default:
      throw const FormatException('DAG-CBOR: invalid major type');
  }
}

/// Decodes exactly one item covering all of [bytes].
Object? dagCborDecode(Uint8List bytes) {
  final (value, next) = decodeAt(bytes, 0);
  if (next != bytes.length) {
    throw const FormatException('DAG-CBOR: trailing bytes');
  }
  return value;
}

(Object?, int) _sequence(Uint8List bytes, int offset, int info, int major) {
  final length = info == 31
      ? -1
      : info <= 23
      ? info
      : null;
  if (length == -1) {
    throw const FormatException('DAG-CBOR: indefinite lengths are not allowed');
  }
  var (count, at) = length == null
      ? _uint(bytes, offset, info)
      : (length, offset);
  if (major == 4) {
    final items = <Object?>[];
    for (var i = 0; i < count; i++) {
      final (item, next) = decodeAt(bytes, at);
      items.add(item);
      at = next;
    }
    return (items, at);
  }
  final map = <String, dynamic>{};
  for (var i = 0; i < count; i++) {
    final (key, afterKey) = decodeAt(bytes, at);
    if (key is! String) {
      throw const FormatException('DAG-CBOR: map keys must be text');
    }
    final (value, next) = decodeAt(bytes, afterKey);
    map[key] = value;
    at = next;
  }
  return (map, at);
}

(Object?, int) _simple(Uint8List bytes, int offset, int info) {
  switch (info) {
    case 20:
      return (false, offset);
    case 21:
      return (true, offset);
    case 22:
    case 23:
      return (null, offset);
    case 25:
      _need(bytes, offset, 2);
      final half = ByteData.sublistView(bytes, offset, offset + 2).getUint16(0);
      return (_halfToDouble(half), offset + 2);
    case 26:
      _need(bytes, offset, 4);
      return (
        ByteData.sublistView(bytes, offset, offset + 4).getFloat32(0),
        offset + 4,
      );
    case 27:
      _need(bytes, offset, 8);
      return (
        ByteData.sublistView(bytes, offset, offset + 8).getFloat64(0),
        offset + 8,
      );
    default:
      throw const FormatException('DAG-CBOR: invalid simple value');
  }
}

double _halfToDouble(int half) {
  final sign = (half & 0x8000) != 0 ? -1.0 : 1.0;
  final exponent = (half >> 10) & 0x1f;
  final fraction = half & 0x3ff;
  if (exponent == 0) return sign * fraction * 1.0 / (1 << 24);
  if (exponent == 31) {
    return fraction == 0 ? sign * double.infinity : double.nan;
  }
  return sign * (1 + fraction / 1024) * _pow2(exponent - 15);
}

double _pow2(int exponent) {
  var result = 1.0;
  for (var i = 0; i < exponent.abs(); i++) {
    result = exponent > 0 ? result * 2 : result / 2;
  }
  return result;
}

void _need(Uint8List bytes, int offset, int count) {
  if (offset + count > bytes.length) {
    throw const FormatException('DAG-CBOR: unexpected end of input');
  }
}

/// An unsigned integer argument: the additional info itself (0-23) or the
/// next 1/2/4/8 bytes (24-27). Returns (value, next offset).
(int, int) _uint(Uint8List bytes, int offset, int info) {
  switch (info) {
    case < 24:
      return (info, offset);
    case 24:
      _need(bytes, offset, 1);
      return (bytes[offset], offset + 1);
    case 25:
      _need(bytes, offset, 2);
      return (
        ByteData.sublistView(bytes, offset, offset + 2).getUint16(0),
        offset + 2,
      );
    case 26:
      _need(bytes, offset, 4);
      return (
        ByteData.sublistView(bytes, offset, offset + 4).getUint32(0),
        offset + 4,
      );
    case 27:
      _need(bytes, offset, 8);
      final value = ByteData.sublistView(
        bytes,
        offset,
        offset + 8,
      ).getUint64(0);
      if (value > 0x7fffffffffffffff) {
        throw const FormatException('DAG-CBOR: integer too large');
      }
      return (value, offset + 8);
    default:
      throw const FormatException('DAG-CBOR: invalid integer encoding');
  }
}

(int, int) _length(Uint8List bytes, int offset, int info) {
  if (info == 31) {
    throw const FormatException('DAG-CBOR: indefinite lengths are not allowed');
  }
  return _uint(bytes, offset, info);
}

/// Tag 42 carries a CID: the bytes start with the multibase identity prefix
/// (0x00) followed by the raw CID. Links come back in the JSON form the
/// SDK's encoder writes them (`{r'$link': cid}`), so records round-trip.
Map<String, String> _cidLink(Object? inner) {
  if (inner is! Uint8List || inner.isEmpty || inner[0] != 0) {
    throw const FormatException(
      'DAG-CBOR: a CID link must be a 0x00-prefixed byte string',
    );
  }
  final cid = CID.fromList(inner.sublist(1)).toString();
  return {r'$link': cid};
}

/// The commit's `blocks`: a CAR v1 file — a varint-prefixed DAG-CBOR header
/// (`{roots: [commitCid], version: 1}`), then entries of `varint length`,
/// raw CID bytes and the block itself. Returns CID string → decoded block.
Map<String, Map<String, dynamic>> decodeBlockArray(Uint8List car) {
  var offset = 0;
  // Header.
  final (headerLength, headerStart) = _varint(car, offset);
  final headerEnd = headerStart + headerLength;
  if (headerEnd > car.length) {
    throw const FormatException('CAR: header runs past the end');
  }
  final (header, afterHeader) = decodeAt(car, headerStart);
  if (afterHeader != headerEnd || header is! Map || header['version'] != 1) {
    throw const FormatException('CAR: not a version 1 header');
  }
  offset = headerEnd;
  // Entries.
  final out = <String, Map<String, dynamic>>{};
  while (offset < car.length) {
    final (length, start) = _varint(car, offset);
    final end = start + length;
    if (end > car.length) {
      throw const FormatException('CAR: a block runs past the end');
    }
    // The raw CIDv1: version varint (1), codec varint, multihash code
    // varint, hash-size varint, hash bytes.
    final (version, afterVersion) = _varint(car, start);
    if (version != 1) {
      throw const FormatException('CAR: only CIDv1 blocks are used');
    }
    final (_, afterCodec) = _varint(car, afterVersion);
    final (_, afterCode) = _varint(car, afterCodec);
    final (hashSize, afterSize) = _varint(car, afterCode);
    final cidEnd = afterSize + hashSize;
    if (cidEnd > end) {
      throw const FormatException('CAR: malformed CID');
    }
    final cid = CID.fromList(car.sublist(start, cidEnd)).toString();
    final (value, next) = decodeAt(car, cidEnd);
    if (next != end || value is! Map<String, dynamic>) {
      throw const FormatException('CAR: a block is not a CBOR map');
    }
    out[cid] = value;
    offset = end;
  }
  return out;
}

(int, int) _varint(Uint8List bytes, int offset) {
  var result = 0, shift = 0;
  while (true) {
    if (offset >= bytes.length) {
      throw const FormatException('varint runs past the end');
    }
    final byte = bytes[offset++];
    result |= (byte & 0x7f) << shift;
    if (byte & 0x80 == 0) return (result, offset);
    shift += 7;
    if (shift > 63) throw const FormatException('varint too long');
  }
}
