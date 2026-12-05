import 'dart:js_interop';

import 'package:livefire_hosting/node_host.dart';
import 'package:livefire_publishing/livefire_publishing.dart';

import '../lib/src/archive.dart';

@JS('__livefireModule')
external set _module(JSFunction value);

void _remove(JSFunction open, JSArray<JSString> arguments) {
  final args = arguments.toDart.map((value) => value.toDart).toList();
  final scope = args.elementAtOrNull(1) ?? '';
  final key = args.elementAtOrNull(2) ?? '';
  final parts = scope.split('/');
  if (args.length != 3 ||
      args.first.isEmpty ||
      parts.length != 3 ||
      parts[0] != 'g' ||
      !validDid(parts[1]) ||
      !isTid(parts[2]) ||
      !RegExp(r'^[0-9a-f]{32}$').hasMatch(key)) {
    throw ArgumentError(
      'Supply the database path, production game scope and exact build key.',
    );
  }
  final db = open.callAsFunction(null, args.first.toJS) as NodeDatabase;
  try {
    final archive = ReleaseArchive(db as ArchiveDatabase, 1 << 30);
    if (archive.get(scope, key) == null) {
      throw StateError('The retained release was not found.');
    }
    archive.remove(scope, key);
  } finally {
    db.close();
  }
}

void main() => _module = _remove.toJS;
