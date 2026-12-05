import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire/livefire.dart' show Es256KeyPair;
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart' show object;
import 'package:web/web.dart' as web;

({String account, String token, DateTime expires})? _cached;

Future<({bool ok, HostJson body})> _request(Uri url, [HostJson? body]) async {
  final response = await fetchWithoutRedirects(
    url,
    web.RequestInit(
      method: body == null ? 'GET' : 'POST',
      signal: web.AbortSignal.timeout(15000),
      headers:
          {if (body != null) 'Content-Type': 'application/json'}.jsify()
              as web.HeadersInit,
      body: body == null ? null : jsonEncode(body).toJS,
    ),
  );
  final bytes = await publicBytes(response.body, response.headers, 65536);
  return (ok: response.ok, body: hostObject(jsonDecode(utf8.decode(bytes)))!);
}

Future<String> assetToken(HostEnv env, bool refresh) async {
  final did = env.text('ASSET_DID')!;
  final pds = env.text('ASSET_PDS_ORIGIN') ?? 'https://pds.example.com';
  final node = Uri.parse(
    env.text('ASSET_NODE_ORIGIN') ?? 'https://node.example.com',
  );
  final account = '$did $pds ${node.origin}';
  final cached = _cached;
  if (!refresh &&
      cached?.account == account &&
      cached!.expires.isAfter(DateTime.now())) {
    return cached.token;
  }
  final secret = Es256KeyPair.fromPrivateJwk(
    object(jsonDecode(env.text('ASSET_SIGNING_KEY')!)),
  );
  for (var attempt = 0; attempt < 3; attempt++) {
    final challenge = await _request(
      node.resolve('/ident/nonce').replace(queryParameters: {'did': did}),
    );
    final nonce = challenge.body['nonce'];
    if (!challenge.ok || nonce is! String || nonce.isEmpty) break;
    final response = await _request(node.resolve('/ident/recover'), {
      'did': did,
      'nonce': nonce,
      'assertion': secret.signAssertion(
        did: did,
        nonce: nonce,
        now: DateTime.now(),
      ),
    });
    final token = response.body['accessJwt'];
    if (response.ok &&
        response.body['did'] == did &&
        token is String &&
        token.isNotEmpty &&
        (response.body['pdsUrl'] as String?)?.replaceFirst(RegExp(r'/$'), '') ==
            pds) {
      _cached = (
        account: account,
        token: token,
        expires: DateTime.now().add(const Duration(minutes: 2)),
      );
      return token;
    }
    if (hostObject(response.body['error'])?['code'] != 'invalid_nonce') break;
  }
  throw StateError('Asset account is temporarily unavailable.');
}
