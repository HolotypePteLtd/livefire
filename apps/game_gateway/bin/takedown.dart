import 'dart:io';

import 'package:livefire_game_gateway/game_gateway.dart';
import 'package:livefire_hosting/livefire_hosting.dart';

void main(List<String> args) {
  if (args.length != 3) {
    stderr.writeln('Usage: livefire-takedown <db-path> <scope> <release-key>');
    exit(64);
  }
  final db = HostDatabase.open(args[0]);
  try {
    ReleaseArchive(db.raw).remove(args[1], args[2]);
    stdout.writeln('Removed the retained release.');
  } finally {
    db.close();
  }
}
