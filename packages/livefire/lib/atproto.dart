/// AT Protocol identity for Livefire players: desktop OAuth/account
/// APIs behind an optional entry point.
///
/// - `AtprotoAccountManager` — desktop sign-in (PKCE, PAR, DPoP, DID
///   verification through `atproto_oauth`), sessions kept inside the
///   manager, restore across restarts through an injected vault;
/// - `NodeAuthClient` — the rooms node's `/auth/*` flow for web and
///   desktop games (no `dart:io`);
/// - `OAuthLoopback` — the desktop loopback redirect server. This is
///   the one `dart:io` surface in the package, so it reaches this
///   entry point only through a conditional import: on the VM you get
///   the real loopback server, on web JS/Wasm a stub that throws
///   [UnsupportedError] (use `NodeAuthClient` there instead).
library;

export 'src/atproto/account_manager.dart';
export 'src/atproto/account_models.dart';
export 'src/atproto/node_auth.dart';
export 'src/atproto/oauth_loopback_entry.dart';
