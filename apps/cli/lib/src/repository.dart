import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart' as net;

/// The CLI's only credentialed client. Authorization follows the verified PDS
/// in the OAuth session and is limited to the three publishing collections.
class PublisherTransport extends http.BaseClient {
  PublisherTransport(this.transport, this.session, this.did);
  final http.Client transport;
  final OAuthSessionManager session;
  final String did;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest original) async {
    if (original is! http.Request)
      throw StateError('Unsupported repository request.');
    for (var attempt = 0; attempt < 3; attempt++) {
      final active = await session.getSession();
      if (active.sub != did ||
          Uri.parse(active.pds).origin != original.url.origin) {
        throw StateError('The authorized repository changed. Sign in again.');
      }
      final req = net.request(
        original.method,
        original.url,
        headers: original.headers,
        body: original.bodyBytes,
      );
      if (req.method != 'GET') {
        req.headers.addAll(await session.buildAuthHeaders(req.url, req.method));
      }
      final reply = await net.response(
        transport,
        req,
        max: 128 * 1024,
        timeout: const Duration(seconds: 60),
      );
      final nonce = reply.headers['dpop-nonce'];
      if (nonce != null) await session.reportDpopNonce(req.url, nonce);
      if (req.method != 'GET' &&
          (reply.statusCode == 400 || reply.statusCode == 401)) {
        if (nonce != null && net.decode(reply)?['error'] == 'use_dpop_nonce')
          continue;
        if (reply.statusCode == 401 &&
            await session.refreshOnUnauthorized(
              usedAccessToken: active.accessToken,
            ))
          continue;
      }
      return http.StreamedResponse(
        Stream.value(reply.bodyBytes),
        reply.statusCode,
        headers: reply.headers,
      );
    }
    throw const net.PublishingException(
      'Repository authorization expired. Run livefire login.',
    );
  }
}
