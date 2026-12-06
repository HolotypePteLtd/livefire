library;

import 'dart:io';

import 'package:livefire_hosting/asset_upload.dart';
import 'package:livefire_hosting/livefire_hosting.dart';

import 'src/archive.dart';
import 'src/asset_credentials.dart';
import 'src/gateway.dart';
import 'src/shared_room.dart';

export 'src/archive.dart';
export 'src/asset_credentials.dart';
export 'src/game_shell.dart';
export 'src/gateway.dart';
export 'src/invoke.dart';
export 'src/shared_room.dart';

final _upload = RegExp(r'^/api/asset-uploads(?:/([a-z0-9]+))?$');

HostHandler createGatewayHandler(
  HostEnv env, {
  ReleaseArchive? archive,
  RoomStore? rooms,
  Directory? playerAssetsDir,
}) {
  final gateway = Gateway(
    env,
    archive: archive,
    rooms: rooms,
    playerAssetsDir: playerAssetsDir,
  );
  return (HostRequest request) {
    final upload = _upload.firstMatch(request.url.path);
    if (upload == null) return gateway.fetch(request);
    return AssetUploads(env, assetToken).handle(
      request,
      upload[1] == null ? const [] : [upload[1]!],
    );
  };
}
