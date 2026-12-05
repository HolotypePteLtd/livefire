import 'dart:convert';
import 'dart:typed_data';

Never _invalid() => throw const FormatException(
  'Use Wasm ABI 1 with exported memory, alloc(i32) → i32 and '
  'invoke(i32,i32) → i64. The only optional import is livefire.call.',
);

class _Reader {
  _Reader(this.bytes);
  final Uint8List bytes;
  int position = 0;
  bool get done => position == bytes.length;
  int byte() => position < bytes.length ? bytes[position++] : _invalid();
  int uint() {
    var value = 0;
    for (var i = 0; i < 5; i++) {
      final chunk = byte();
      if (i == 4 && chunk > 15) _invalid();
      value |= (chunk & 127) << (i * 7);
      if (chunk < 128) return value;
    }
    return _invalid();
  }

  Uint8List take(int size) {
    if (size > bytes.length - position) _invalid();
    final start = position;
    position += size;
    return Uint8List.sublistView(bytes, start, position);
  }

  String name() => utf8.decode(take(uint()));
  List<T> vector<T>(T Function() read) {
    final count = uint();
    if (count > bytes.length - position) _invalid();
    return List.generate(count, (_) => read(), growable: false);
  }
}

void validateWorker(Uint8List bytes, {bool allowHostCalls = true}) {
  final input = _Reader(bytes);
  if (input.take(8).join(',') != '0,97,115,109,1,0,0,0') _invalid();
  final types = <String>[], functions = <int>[];
  final exports = <String, (int, int)>{};
  final seen = <int>{};
  var imported = 0, definitions = 0, code = 0, memory = 0;
  while (!input.done) {
    final id = input.byte(), section = _Reader(input.take(input.uint()));
    if (id != 0 && (!seen.add(id) || id > 13)) _invalid();
    switch (id) {
      case 1:
        types.addAll(
          section.vector(() {
            if (section.byte() != 0x60) _invalid();
            final params = section.vector(section.byte);
            final results = section.vector(section.byte);
            return '${params.join(',')}:${results.join(',')}';
          }),
        );
      case 2:
        functions.addAll(
          section.vector(() {
            if (section.name() != 'livefire' ||
                section.name() != 'call' ||
                section.byte() != 0) {
              _invalid();
            }
            final index = section.uint();
            if (index >= types.length ||
                types[index] != '127,127,127,127,127,127:127' ||
                ++imported > 1) {
              _invalid();
            }
            return index;
          }),
        );
      case 3:
        final list = section.vector(section.uint);
        definitions = list.length;
        functions.addAll(list);
      case 5:
        memory = section.vector(() {
          final flags = section.uint(), min = section.uint();
          if (flags > 1 || min > 128) _invalid();
          if (flags == 1 && section.uint() < min) _invalid();
          return min;
        }).length;
      case 7:
        section.vector(() {
          final name = section.name(),
              kind = section.byte(),
              index = section.uint();
          if (exports.containsKey(name)) _invalid();
          exports[name] = (kind, index);
          return name;
        });
      case 10:
        code = section.vector(() {
          final body = section.take(section.uint());
          if (body.isEmpty || body.last != 0x0b) _invalid();
          return true;
        }).length;
      default:
        continue;
    }
    if (!section.done) _invalid();
  }
  if (!allowHostCalls && imported > 0) {
    throw const FormatException(
      'Room worker modules must have no host imports.',
    );
  }
  bool matches(String name, String type) {
    final export = exports[name];
    if (export == null || export.$1 != 0 || export.$2 >= functions.length) {
      return false;
    }
    final index = functions[export.$2];
    return index < types.length && types[index] == type;
  }

  if (memory != 1 ||
      definitions != code ||
      exports['memory'] != (2, 0) ||
      functions.any((index) => index >= types.length) ||
      !matches('alloc', '127:127') ||
      !matches('invoke', '127,127:126')) {
    _invalid();
  }
}
