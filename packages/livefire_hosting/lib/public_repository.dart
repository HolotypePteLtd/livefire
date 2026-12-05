import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:livefire_publishing/livefire_publishing.dart' show validDid;
import 'package:web/web.dart' as web;

import 'livefire_hosting.dart';

final _domain = RegExp(
  r'^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]*$',
);
final _internal = RegExp(
  r'\.(?:local|localhost|internal|arpa|onion|test|invalid)$',
);

Future<Uint8List> publicBytes(
  web.ReadableStream? stream,
  web.Headers headers,
  int limit,
) {
  if ((int.tryParse(headers.get('content-length') ?? '') ?? 0) > limit) {
    throw const BodyTooLarge();
  }
  return readBody(stream, limit);
}

Future<web.Response> fetchWithoutRedirects(
  Uri url,
  web.RequestInit options, [
  JSFunction? transport,
]) async {
  final config = _assign(JSObject(), options) as web.RequestInit;
  config.redirect = 'manual';
  final response = await fetchUsing(url, config, transport);
  if (response.status >= 300 && response.status < 400) {
    await response.body?.cancel().toDart;
    throw StateError('Unexpected upstream redirect.');
  }
  return response;
}

@JS('Object.assign')
external JSObject _assign(JSObject target, JSObject source);

Future<String> publisherPds(String did, [JSFunction? transport]) async {
  if (!validDid(did)) throw StateError('Invalid AT Protocol DID.');
  final target = Uri.parse(
    did.startsWith('did:plc:')
        ? 'https://plc.directory/$did'
        : 'https://${did.substring(8)}/.well-known/did.json',
  );
  final options = web.RequestInit(signal: web.AbortSignal.timeout(8000));
  (options as JSObject)['cf'] = {
    'cacheTtlByStatus': {'200-299': 60, '400-599': 0},
    'cacheEverything': true,
  }.jsify();
  final reply = await fetchWithoutRedirects(target, options, transport);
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
