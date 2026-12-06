import 'dart:io';

import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:path/path.dart' as paths;

Future<({String root, ReleaseBuild build})> readBuild(String directory) async {
  final root = await Directory(directory).resolveSymbolicLinks();
  final snapshot = <ReleaseFile>[];
  Future<void> walk(Directory directory) async {
    await for (final entry in directory.list(followLinks: false)) {
      final path = paths
          .split(paths.relative(entry.path, from: root))
          .join('/');
      if (skipReleasePath(path)) continue;
      validateReleasePath(path);
      if (entry is Directory) {
        await walk(entry);
        continue;
      }
      if (entry is! File)
        throw const FormatException('Choose a build folder without symlinks.');
      if (snapshot.length >= maxFiles + 1)
        throw const FormatException('Too many files in the release.');
      final size = await entry.length();
      snapshot.add(
        ReleaseFile(path, size, () async {
          final file = await entry.open();
          try {
            return await file.read(size + 1);
          } finally {
            await file.close();
          }
        }),
      );
    }
  }

  await walk(Directory(root));
  return (root: root, build: await inspectRelease(snapshot));
}
