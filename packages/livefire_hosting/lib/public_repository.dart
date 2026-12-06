import 'dart:convert';
import 'dart:typed_data';

import 'package:livefire_publishing/livefire_publishing.dart' show validDid;

import 'livefire_hosting.dart';

final _domain = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _internal = RegExp(
  r'\.(?:local|localhost|internal|arpa|onion|test|invalid)$',
);

Future<Uint8List> publicBytes(
  Stream<List<int>>? stream,
  HostHeaders headers,
  int limit,
) {
  if ((int.tryParse(headers.get('content-length') ?? '') ?? 0) > limit) {
    throw const BodyTooLarge();
  }
  return readBody(stream, limit);
}

Future<HostResponse> fetchWithoutRedirects(
  Uri url, {
  String method = 'GET',
  Map<String, String> headers = const {},
  Uint8List? bodyBytes,
  String? bodyText,
  Duration timeout = const Duration(seconds: 15),
  bool streamResponse = false,
  HostTransport? transport,
}) async {
  final client = transport ?? _defaultTransport;
  final response = await client(
    HostRequest(
      method,
      url,
      headers: headers,
      bytes: bodyBytes,
      text: bodyText,
    ),
    timeout: timeout,
    streamResponse: streamResponse,
  );
  if (response.status >= 300 && response.status < 400) {
    await response.drain();
    throw StateError('Unexpected upstream redirect.');
  }
  return response;
}

final _sharedClient = HostHttpClient();
Future<HostResponse> _defaultTransport(
  HostRequest request, {
  Duration timeout = const Duration(seconds: 15),
  bool streamResponse = false,
}) => _sharedClient.call(
  request,
  timeout: timeout,
  streamResponse: streamResponse,
);

Future<String> publisherPds(String did, [HostTransport? transport]) async {
  if (!validDid(did)) throw StateError('Invalid AT Protocol DID.');
  final target = Uri.parse(
    did.startsWith('did:plc:')
        ? 'https://plc.directory/$did'
        : 'https://${did.substring(8)}/.well-known/did.json',
  );
  final reply = await fetchWithoutRedirects(
    target,
    timeout: const Duration(seconds: 8),
    transport: transport,
  );
  if (!reply.ok) throw StateError('Publisher identity unavailable.');
  final doc = hostObject(
    jsonDecode(
      utf8.decode(await publicBytes(reply.body, reply.headers, 65536)),
    ),
  );
  if (doc?['id'] != did) throw StateError('Unexpected DID document.');
  final services = doc?['service'];
  HostJson? service;
  if (services is List) {
    for (final item in services) {
      final candidate = hostObject(item);
      if (candidate?['type'] == 'AtprotoPersonalDataServer' &&
          ['$did#atproto_pds', '#atproto_pds'].contains(candidate?['id'])) {
        service = candidate;
        break;
      }
    }
  }
  final raw = service?['serviceEndpoint'];
  final url = raw is String ? Uri.tryParse(raw) : null;
  if (url == null ||
      !url.isScheme('https') ||
      !_domain.hasMatch(url.host) ||
      url.host.length > 253 ||
      _internal.hasMatch(url.host) ||
      url.userInfo.isNotEmpty ||
      (url.path.isNotEmpty && url.path != '/') ||
      url.hasQuery ||
      url.hasFragment) {
    throw StateError('Invalid public PDS endpoint.');
  }
  return url.origin;
}
