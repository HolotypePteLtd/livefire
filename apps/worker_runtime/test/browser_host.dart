import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:livefire_worker_runtime/src/common.dart';
import 'package:livefire_worker_runtime/worker_runtime.dart';

Future<void> main(List<String> args) async {
  final directory = Directory(args.single);
  final certificate = '${directory.path}/cert.pem';
  final key = '${directory.path}/key.pem';
  final tls = SecurityContext()
    ..useCertificateChain(certificate)
    ..usePrivateKey(key);
  final provider = await HttpServer.bindSecure(
    InternetAddress.loopbackIPv4,
    0,
    tls,
  );
  var calls = 0;
  provider.listen((request) async {
    final body = await request.cast<List<int>>().transform(utf8.decoder).join();
    if (request.headers.value(HttpHeaders.authorizationHeader) !=
            'Bearer fixture-private-key' ||
        body != '{}') {
      request.response.statusCode = 400;
    } else {
      request.response.headers.contentType = ContentType.json;
      request.response.add(
        encode({
          'selected': {'calls': ++calls},
          'other': 'not returned',
        }),
      );
    }
    await request.response.close();
  });
  final profiles = File('${directory.path}/profiles.json');
  await profiles.writeAsBytes(
    encode({
      'fixture': {
        'url': 'https://localhost:${provider.port}/work',
        'resultField': 'selected',
      },
    }),
  );
  final pinned = base64Decode(
    (await File(certificate).readAsString())
        .split('\n')
        .where((line) => !line.startsWith('-----'))
        .join(),
  );
  final client = HttpClient()
    ..badCertificateCallback = (certificate, host, port) =>
        host == 'localhost' &&
        port == provider.port &&
        equalBytes(certificate.der, pinned);
  final runtime = WorkerRuntime({
    ...Platform.environment,
    'WORKER_DATA': directory.path,
    'WORKER_PROFILES': profiles.path,
    'WORKER_ENCRYPTION_KEY': unpadded(randomBytes(32)),
  }, client: client);
  final ports = await runtime.start(InternetAddress.loopbackIPv4, 0, 0);
  stdout.writeln(
    '{"executorPort":${ports.executor},"roomPort":${ports.rooms}}',
  );
  await ProcessSignal.sigterm.watch().first;
  await runtime.close();
  await provider.close(force: true);
}
