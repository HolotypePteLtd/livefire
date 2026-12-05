import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:livefire/livefire.dart';

final _did = RegExp(r'^did:plc:[a-z2-7]{24}$');

Future<String> provisionAssetAccount({
  required Uri node,
  required Uri pds,
  required String handle,
  required File keyFile,
}) async {
  final Es256KeyPair key;
  if (await keyFile.exists()) {
    if (!Platform.isWindows && (await keyFile.stat()).mode & 0x3f != 0) {
      throw StateError('Service key permissions must be 0600.');
    }
    key = Es256KeyPair.fromPrivateJwk(
      jsonDecode(await keyFile.readAsString()) as Map<String, dynamic>,
    );
  } else {
    key = Es256KeyPair.generate();
    await createPrivateFile(keyFile, jsonEncode(key.privateJwk));
  }

  final httpClient = _NoRedirectClient();
  try {
    final session = await LivefireIdentity(
      nodeUrl: node,
      httpClient: httpClient,
    ).registerGuest(key, handle: handle);
    if (session.handle != handle ||
        session.pdsUrl?.origin != pds.origin ||
        !_did.hasMatch(session.did)) {
      throw StateError(
        'Asset account registration returned an unexpected session.',
      );
    }
    return session.did;
  } finally {
    httpClient.close();
  }
}

Future<void> createPrivateFile(File file, String contents) async {
  await file.create(exclusive: true);
  try {
    if (!Platform.isWindows) {
      final chmod = await Process.run('chmod', ['600', file.absolute.path]);
      if (chmod.exitCode != 0)
        throw StateError('Could not protect ${file.path}.');
    }
    await file.writeAsString(contents, flush: true);
  } catch (_) {
    await file.delete();
    rethrow;
  }
}

class _NoRedirectClient extends http.BaseClient {
  final _client = IOClient(
    HttpClient()..connectionTimeout = const Duration(seconds: 15),
  );

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.followRedirects = false;
    return _client.send(request).timeout(const Duration(seconds: 15));
  }

  @override
  void close() => _client.close();
}

Future<void> main(List<String> args) async {
  if (args.length != 1)
    throw ArgumentError('Provide a path to the private service key file.');
  String require(String key) =>
      Platform.environment[key] ??
      (throw ArgumentError('Set $key to your installation setting.'));
  stdout.writeln(
    await provisionAssetAccount(
      node: Uri.parse(require('ASSET_NODE_ORIGIN')),
      pds: Uri.parse(require('ASSET_PDS_ORIGIN')),
      handle: require('ASSET_HANDLE'),
      keyFile: File(args.single),
    ),
  );
}
