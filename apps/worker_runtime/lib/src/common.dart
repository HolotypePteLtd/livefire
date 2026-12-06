import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

typedef Json = Map<String, Object?>;

final _random = Random.secure();

Uint8List randomBytes(int size) =>
    Uint8List.fromList(List.generate(size, (_) => _random.nextInt(256)));

String randomHex(int size) => randomBytes(
  size,
).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

int nowSeconds() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

Uint8List encode(Object? value) =>
    Uint8List.fromList(utf8.encode(jsonEncode(value)));
String sha(List<int> value) => sha256.convert(value).toString();
String unpadded(List<int> value) => base64UrlEncode(value).replaceAll('=', '');

Uint8List decodeModule(Object? value) {
  if (value is! String ||
      !RegExp(
        r'^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$',
      ).hasMatch(value)) {
    throw const FormatException('Invalid module encoding');
  }
  return base64Decode(value);
}

bool equalBytes(List<int> first, List<int> second) {
  if (first.length != second.length) return false;
  var difference = 0;
  for (var index = 0; index < first.length; index++) {
    difference |= first[index] ^ second[index];
  }
  return difference == 0;
}

bool authorized(String? token, String presented) =>
    token != null &&
    token.length >= 32 &&
    equalBytes(utf8.encode('Bearer $token'), utf8.encode(presented));

Json object(Object? value) {
  if (value is! Map<String, Object?>)
    throw const FormatException('Expected a JSON object');
  return value;
}

String string(Object? value, {String? fallback}) {
  if (value == null && fallback != null) return fallback;
  if (value is! String) throw const FormatException('Expected a string');
  return value;
}

int integer(Object? value) {
  if (value is! int) throw const FormatException('Expected an integer');
  return value;
}

Object? field(Json value, String key) {
  if (!value.containsKey(key)) throw FormatException('Missing $key');
  return value[key];
}

bool sameJson(Object? a, Object? b) => orderedJson(a) == orderedJson(b);

/// Unicode scalar ordering matches the integer-v1 referee profile.
int _compareKeys(String a, String b) {
  final left = a.runes.iterator;
  final right = b.runes.iterator;
  while (left.moveNext()) {
    if (!right.moveNext()) return 1;
    final comparison = left.current.compareTo(right.current);
    if (comparison != 0) return comparison;
  }
  return right.moveNext() ? -1 : 0;
}

Object? sortedJson(Object? value) => switch (value) {
  final Map<String, Object?> map => {
    for (final key in map.keys.toList()..sort(_compareKeys))
      key: sortedJson(map[key]),
  },
  final List<Object?> list => list.map(sortedJson).toList(),
  _ => value,
};

String orderedJson(Object? value) => jsonEncode(sortedJson(value));

String fingerprint(Object? value) {
  // Job IDs and digests share the byte format of the original worker.
  final json = orderedJson(value);
  final escaped = json.codeUnits
      .map(
        (unit) => unit >= 0x7f
            ? '\\u${unit.toRadixString(16).padLeft(4, '0')}'
            : String.fromCharCode(unit),
      )
      .join();
  return sha(utf8.encode(escaped));
}

class Refused implements Exception {
  const Refused(this.status, this.message, [this.detail = const {}]);
  final int status;
  final String message;
  final Json detail;
}

class Serial {
  Future<void> _tail = Future.value();

  Future<T> run<T>(FutureOr<T> Function() task) {
    final result = _tail.then((_) => task());
    _tail = result.then((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
