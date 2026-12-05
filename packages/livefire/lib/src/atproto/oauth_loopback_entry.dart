/// Conditional entry for the desktop OAuth loopback server: the real
/// `dart:io` implementation on the VM, a throwing stub on web JS/Wasm
/// (where `dart:io` does not exist and the node's `/auth/*` flow is
/// the supported sign-in path).
library;

export 'oauth_loopback_unsupported.dart'
    if (dart.library.io) 'oauth_loopback.dart';
