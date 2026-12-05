import 'dart:io';

import 'package:livefire_cli/src/build_folder.dart';
import 'package:test/test.dart';

void main() {
  test(
    'folder check rejects a source tree and excludes compiler metadata',
    () async {
      final dir = await Directory.systemTemp.createTemp('livefire-build-');
      addTearDown(() => dir.delete(recursive: true));
      await File('${dir.path}/index.html').writeAsString('<html></html>');
      await File('${dir.path}/index.js.map').writeAsString('unused');
      expect((await readBuild(dir.path)).build.files.keys, ['index.html']);
      await Directory('${dir.path}/node_modules').create();
      await expectLater(readBuild(dir.path), throwsFormatException);
    },
  );
}
