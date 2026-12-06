import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:args/args.dart';
import 'package:crypto/crypto.dart';

import '../../../tool/compile_js.dart' show dartCommand;

const targets = [
  'darwin-arm64',
  'darwin-amd64',
  'linux-arm64',
  'linux-amd64',
  'windows-arm64',
  'windows-amd64',
];

String _origin(String setting, String fallback) {
  final input = Uri.parse(Platform.environment[setting] ?? fallback);
  if (input.scheme != 'https' ||
      input.host.isEmpty ||
      input.userInfo.isNotEmpty ||
      input.hasQuery ||
      input.hasFragment ||
      (input.path.isNotEmpty && input.path != '/')) {
    throw ArgumentError('Configure an HTTPS origin for $setting.');
  }
  return input.origin;
}

Future<void> main(List<String> args) async {
  final options = ArgParser()
    ..addOption('target', allowed: targets)
    ..addOption('output', defaultsTo: '../site/dist/agents/publish')
    ..addOption('prebuilt', defaultsTo: '../site/agent-downloads');
  final opts = options.parse(args);
  if (opts.rest.isNotEmpty) throw ArgumentError(options.usage);
  final native = switch (Abi.current()) {
    Abi.macosArm64 => 'darwin-arm64',
    Abi.macosX64 => 'darwin-amd64',
    Abi.linuxArm64 => 'linux-arm64',
    Abi.linuxX64 => 'linux-amd64',
    Abi.windowsArm64 => 'windows-arm64',
    Abi.windowsX64 => 'windows-amd64',
    _ => throw UnsupportedError('Unsupported Dart host for CLI packaging.'),
  };
  final output = Directory(opts.option('output')!).absolute;
  await output.create(recursive: true);
  final prebuilt = Directory(opts.option('prebuilt')!).absolute;
  final root = File.fromUri(Platform.script).parent.parent;
  final gateway = _origin('GAME_ORIGIN', 'https://games.example.com');
  final publisher = _origin('PUBLISHER_ORIGIN', 'https://publish.example.com');
  final staging = await Directory.systemTemp.createTemp('livefire-cli-');
  try {
    final manifest = <String, Map<String, String>>{};
    final selected = opts.option('target');
    for (final target in selected == null ? targets : [selected]) {
      final name = 'livefire-$target.zip';
      final input = File('${prebuilt.path}/$name');
      final includes = File('${output.path}/$name');
      if (selected == null && await input.exists()) {
        await input.copy(includes.path);
      } else {
        final compileHere = target == native || target.startsWith('linux-');
        if (!compileHere && selected == null) continue;
        if (!compileHere) {
          throw ArgumentError('Build $target on a matching Dart host.');
        }
        final executable = target.startsWith('windows-')
            ? 'livefire.exe'
            : 'livefire';
        final binary = File('${staging.path}/$executable');
        await dartCommand(root, [
          'compile',
          'exe',
          if (target != native) ...[
            '--target-os=linux',
            '--target-arch=${target.endsWith('arm64') ? 'arm64' : 'x64'}',
          ],
          '-DLIVEFIRE_AGENT_PUBLISHER=$publisher',
          '-DLIVEFIRE_AGENT_GATEWAY=$gateway',
          '-o',
          binary.path,
          'bin/livefire.dart',
        ]);
        final file = ArchiveFile(
          executable,
          await binary.length(),
          await binary.readAsBytes(),
        )..mode = 0x81ed;
        final zip = ZipEncoder().encodeBytes(
          Archive()..addFile(file),
          modified: DateTime.utc(2020),
        );
        // The archive encoder writes the DOS host marker even for POSIX files.
        // Mark this single-entry archive as Unix so unzip honors its mode.
        if (!target.startsWith('windows-')) {
          final bytes = ByteData.sublistView(zip);
          final footer = zip.length - 22;
          final directory = bytes.getUint32(footer + 16, Endian.little);
          if (bytes.getUint32(footer, Endian.little) != 0x06054b50 ||
              bytes.getUint32(directory, Endian.little) != 0x02014b50) {
            throw StateError('Unexpected CLI ZIP directory.');
          }
          bytes.setUint8(directory + 5, 3);
        }
        await includes.writeAsBytes(zip);
      }
      manifest[target] = {
        'file': name,
        'sha256': sha256.convert(await includes.readAsBytes()).toString(),
      };
    }
    await File('${output.path}/downloads.json').writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(manifest)}\n',
    );
  } finally {
    await staging.delete(recursive: true);
  }
}
