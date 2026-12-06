/// Web JS/Wasm stand-in for the desktop [OAuthLoopback] (see
/// `oauth_loopback_entry.dart`). The loopback redirect server needs
/// `dart:io`; on the web, sign in through the node's `/auth/*` flow
/// (`NodeAuthClient`) instead.
final class OAuthLoopback {
  OAuthLoopback._();

  static const path = '/oauth/callback';

  static Never _unsupported() => throw UnsupportedError(
      'OAuth loopback sign-in requires dart:io (desktop). On the web, '
      'use the node /auth/* flow (NodeAuthClient).');

  static Future<OAuthLoopback> open({
    required Future<bool> Function(Uri) accept,
    String applicationName = 'the application',
  }) async => _unsupported();

  Uri get redirectUri => _unsupported();

  Future<Uri> get callback => _unsupported();

  Future<void> close() async {}
}
