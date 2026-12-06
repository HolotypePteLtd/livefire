import 'dart:io';

void copyBuildEntry(FileSystemEntity source, String destination) {
  if (source is File) {
    final output = File(destination);
    output.parent.createSync(recursive: true);
    source.copySync(output.path);
    return;
  }
  if (source is Directory) {
    Directory(destination).createSync(recursive: true);
    for (final child in source.listSync(followLinks: false)) {
      copyBuildEntry(
        child,
        '$destination/${child.uri.pathSegments.lastWhere((segment) => segment.isNotEmpty)}',
      );
    }
    return;
  }
  throw FileSystemException(
    'Expected a regular build file or directory',
    source.path,
  );
}
