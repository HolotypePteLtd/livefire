import 'dart:convert';
import 'dart:typed_data';

import 'package:atproto/atproto.dart' as atp;
import 'package:atproto_core/atproto_core.dart' as core;
import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart'
    show maxManifest, validDid, validRecordCid;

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

atp.ATProto hostAtProto(
  String pds, {
  String? did,
  String? accessToken,
  Duration timeout = const Duration(seconds: 12),
  int maxResponseBytes = maxManifest + 16384,
  HostTransport? transport,
}) {
  final origin = Uri.parse(pds);
  final protocol = origin.scheme == 'http'
      ? core.Protocol.http
      : core.Protocol.https;

  Future<http.Response> send(
    String method,
    Uri url, {
    Map<String, String>? headers,
    Object? body,
  }) async {
    Uint8List? bodyBytes;
    String? bodyText;
    if (body is Uint8List) {
      bodyBytes = body;
    } else if (body is List<int>) {
      bodyBytes = Uint8List.fromList(body);
    } else if (body is String) {
      bodyText = body;
    }
    final reply = await fetchWithoutRedirects(
      url,
      method: method,
      headers: headers ?? const {},
      bodyBytes: bodyBytes,
      bodyText: bodyText,
      timeout: timeout,
      transport: transport,
    );
    final limit = reply.ok
        ? maxResponseBytes
        : (maxResponseBytes > 65536 ? maxResponseBytes : 65536);
    final bytes = await publicBytes(reply.body, reply.headers, limit);
    return http.Response.bytes(
      bytes,
      reply.status,
      headers: reply.headers.toMap(),
      request: http.Request(method, url),
    );
  }

  Future<http.Response> getClient(
    Uri url, {
    Map<String, String>? headers,
  }) => send('GET', url, headers: headers);

  Future<http.Response> postClient(
    Uri url, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
  }) => send('POST', url, headers: headers, body: body);

  if (accessToken != null && accessToken.isNotEmpty) {
    return atp.ATProto.fromSession(
      core.Session(
        did: did ?? '',
        handle: '',
        accessJwt: accessToken,
        refreshJwt: '',
      ),
      protocol: protocol,
      service: origin.authority,
      getClient: getClient,
      postClient: postClient,
    );
  }
  return atp.ATProto.anonymous(
    protocol: protocol,
    service: origin.authority,
    getClient: getClient,
    postClient: postClient,
  );
}

Future<HostJson?> fetchPublicRecord(
  String pds,
  String did,
  String collection,
  String key, {
  Duration timeout = const Duration(seconds: 12),
  int maxBytes = maxManifest + 16384,
  HostTransport? transport,
}) async {
  try {
    final res = await hostAtProto(
      pds,
      timeout: timeout,
      maxResponseBytes: maxBytes,
      transport: transport,
    ).repo.getRecord(repo: did, collection: collection, rkey: key);
    final address = res.data.uri.toString();
    final cid = res.data.cid;
    final value = res.data.value;
    if (address != 'at://$did/$collection/$key' ||
        !validRecordCid(cid) ||
        value[r'$type'] != collection) {
      throw StateError('Unexpected record.');
    }
    return {'uri': address, 'cid': cid, 'value': value};
  } on core.XRPCException catch (error) {
    final status = error.response.status.code;
    if (status == 404 ||
        (status == 400 && error.response.data.error == 'RecordNotFound')) {
      return null;
    }
    throw StateError('PDS returned $status');
  } on FormatException {
    throw StateError('Unexpected record.');
  }
}

Future<({int status, Uint8List? bytes})> fetchPublicBlob(
  String pds,
  String did,
  String cid, {
  required int maxBytes,
  Duration timeout = const Duration(seconds: 12),
  HostTransport? transport,
}) async {
  try {
    final res = await hostAtProto(
      pds,
      timeout: timeout,
      maxResponseBytes: maxBytes,
      transport: transport,
    ).sync.getBlob(did: did, cid: cid);
    return (status: 200, bytes: res.data);
  } on core.XRPCException catch (error) {
    return (status: error.response.status.code, bytes: null);
  }
}
