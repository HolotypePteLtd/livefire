#!/usr/bin/env dart

/// Enforces the Livefire package dependency direction (review §3):
///
///   livefire_node → livefire_server → livefire and livefire_publishing
///   CLI and browser publisher → livefire and livefire_publishing
///
/// plus the player-SDK constraints that make the direction meaningful:
///
/// - `livefire` depends on NO other Livefire package, and its `lib/`
///   never imports `dart:io` (web JS/Wasm compilability — the one
///   sanctioned conditional platform pair is `websocket_io/websocket_web`
///   selected by `dart.library.js_interop`, plus the atproto loopback
///   entry selected by `dart.library.io`);
/// - `livefire_publishing` is standalone and browser-safe;
/// - `livefire_server` depends on `livefire` and `livefire_publishing`;
/// - `livefire_node` depends on no Livefire package except
///   `livefire_server`; the native physics adapter is optional;
/// - the deprecated shims (`protocol`, `client`, `server_sdk`,
///   `rooms_node`, `rooms_atproto`) point only
///   forward at their replacement.
///
/// Run from the repo root: `dart tool/check_dependencies.dart`.
/// Exits non-zero with a report on any violation, so CI and agents can
/// rely on the direction after future extensions land.
library;

import 'dart:io';

const livefirePackages = {
  'livefire': [],
  'livefire_publishing': [],
  'livefire_server': ['livefire', 'livefire_publishing'],
  'physics_react3d': ['livefire_server'],
};

/// Shim directory → the Livefire package it may depend on.
const shims = {
  'protocol': 'livefire',
  'client': 'livefire',
  'server_sdk': 'livefire_server',
  'node': 'livefire_node',
  'atproto_identity': 'livefire',
};

const applications = {
  'apps/cli': ['livefire', 'livefire_publishing'],
  'apps/publisher': ['livefire', 'livefire_publishing'],
  'apps/livefire_node': ['livefire_server'],
  'apps/game_gateway': ['livefire', 'livefire_publishing'],
};

final problems = <String>[];

void main() {
  final livefireNames = {
    ...livefirePackages.keys,
    'livefire_cli',
    'livefire_game_gateway',
    'livefire_node',
    'games_hub_example',
  };
  final consumers = {
    for (final entry in livefirePackages.entries)
      'packages/${entry.key}': entry.value,
    ...applications,
  };
  for (final entry in consumers.entries) {
    final pubspec = File('${entry.key}/pubspec.yaml');
    if (!pubspec.existsSync()) {
      problems.add('${pubspec.path} is missing');
      continue;
    }
    final deps = _dependencies(pubspec.path);
    if (entry.key != 'packages/physics_react3d' &&
        deps.contains('reactphysics3d_dart')) {
      problems.add('${entry.key} depends on the optional native physics engine');
    }
    final allowed = entry.value.toSet();
    final missing = allowed.difference(deps.toSet());
    if (missing.isNotEmpty) {
      problems.add(
        '${entry.key} is missing these dependencies: ${missing.join(', ')}',
      );
    }
    for (final dep in deps.where(livefireNames.contains)) {
      if (entry.key.endsWith('/$dep')) {
        problems.add('${entry.key} depends on itself');
      } else if (!allowed.contains(dep)) {
        problems.add(
          '${entry.key} depends on $dep; '
          'allowed Livefire dependencies: '
          '${allowed.isEmpty ? ['(none)'] : allowed.toList()}',
        );
      }
    }
  }

  // The player SDK must stay browser/Wasm-clean: no dart:io under lib/,
  // except through a conditional export selected on dart.library.io.
  final livefireLib = Directory('packages/livefire/lib');
  final offenders = <String>[];
  for (final file in livefireLib.listSync(recursive: true).whereType<File>()) {
    final path = file.path.replaceFirst(RegExp(r'^packages/livefire/'), '');
    if (!path.endsWith('.dart')) continue;
    final text = file.readAsStringSync();
    final importsIo = RegExp(
      r"^\s*(import|export)\s+'dart:io'",
      multiLine: true,
    ).hasMatch(text);
    if (!importsIo) continue;
    // websocket_io.dart is reachable only through websocket.dart's
    // `if (dart.library.js_interop)` conditional; oauth_loopback.dart
    // only through oauth_loopback_entry.dart's `if (dart.library.io)`.
    // Both select a non-io implementation for web JS/Wasm; the compile
    // smoke proves the web graph never reaches them.
    // guest_account_store_file.dart (FileGuestAccountStore) is exported
    // only by livefire_io.dart, the native-only entry point an app imports
    // behind its own `if (dart.library.io)`; never from the web graph.
    final isCondTarget =
        path == 'lib/src/websocket_io.dart' ||
        path == 'lib/src/atproto/oauth_loopback.dart' ||
        path == 'lib/src/identity/guest_account_store_file.dart';
    if (!isCondTarget) offenders.add(path);
  }
  if (offenders.isNotEmpty) {
    problems.add(
      'livefire/lib imports dart:io outside the conditional '
      'platform pair: ${offenders.join(', ')}',
    );
  }

  final publishingLib = Directory('packages/livefire_publishing/lib');
  if (publishingLib.existsSync()) {
    final platform = RegExp(
      r'''^\s*(?:import|export)\s+['"]dart:(?:io|ffi|html|js(?:_interop(?:_unsafe)?)?)['"]''',
      multiLine: true,
    );
    for (final file
        in publishingLib.listSync(recursive: true).whereType<File>()) {
      if (file.path.endsWith('.dart') &&
          platform.hasMatch(file.readAsStringSync())) {
        problems.add(
          '${file.path} imports a platform library in the shared publishing SDK',
        );
      }
    }
  }

  for (final entry in shims.entries) {
    final pubspec = File('packages/${entry.key}/pubspec.yaml');
    if (!pubspec.existsSync()) {
      problems.add('shim packages/${entry.key} is missing');
      continue;
    }
    final deps = _dependencies(pubspec.path);
    final expected = [entry.value];
    final extra = deps
        .where(livefireNames.contains)
        .where((d) => !expected.contains(d))
        .toList();
    if (extra.isNotEmpty) {
      problems.add(
        'shim ${entry.key} depends on $extra; '
        'it must point only at ${expected.single}',
      );
    }
  }

  if (problems.isNotEmpty) {
    stderr.writeln('dependency check FAILED:');
    for (final problem in problems) {
      stderr.writeln('  - $problem');
    }
    exit(1);
  }
  stdout.writeln(
    'Dependency check passed. The publishing SDK is standalone and browser-safe.',
  );
}

/// Names of direct runtime dependencies in [pubspecPath].
List<String> _dependencies(String pubspecPath) {
  final lines = File(pubspecPath).readAsLinesSync();
  final deps = <String>[];
  var inDeps = false;
  for (final line in lines) {
    if (RegExp(r'^dependencies:\s*$').hasMatch(line)) {
      inDeps = true;
      continue;
    }
    if (RegExp(r'^\S').hasMatch(line)) inDeps = false;
    if (!inDeps) continue;
    final match = RegExp(r'^  ([A-Za-z0-9_]+):(?:\s.*)?$').firstMatch(line);
    if (match != null) deps.add(match.group(1)!);
  }
  return deps;
}
