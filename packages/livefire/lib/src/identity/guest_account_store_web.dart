import 'dart:convert';

import 'package:web/web.dart' as web;

import 'guest_account_store.dart';

/// Browser guest-account storage: origin-scoped `localStorage`, one
/// record under [key]. Simple and synchronous; a real browser app that
/// wants per-profile isolation can pass its own [GuestAccountStore].
final class WebGuestAccountStore implements GuestAccountStore {
  WebGuestAccountStore({this.key = 'livefire.guest-account'});

  final String key;

  @override
  Future<GuestDeviceAccount?> load() async {
    final raw = web.window.localStorage.getItem(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      return GuestDeviceAccount.decode(raw);
    } on FormatException {
      return null; // corrupt record: start over rather than break
    }
  }

  @override
  Future<void> save(GuestDeviceAccount account) async {
    web.window.localStorage.setItem(key, jsonEncode(account.toJson()));
  }

  @override
  Future<void> clear() async {
    web.window.localStorage.removeItem(key);
  }
}

GuestAccountStore defaultGuestAccountStore() => WebGuestAccountStore();
