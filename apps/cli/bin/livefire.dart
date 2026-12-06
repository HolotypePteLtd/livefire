import 'dart:io';

import 'package:livefire_cli/livefire_cli.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await run(arguments);
}
