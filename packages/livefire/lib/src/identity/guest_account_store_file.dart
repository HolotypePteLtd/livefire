import 'dart:io';

import 'guest_account_store.dart';

/// File-backed durable guest-account storage for native apps: one JSON
/// file in [directory] (the app's documents/support directory), created
/// on first save. Native counterpart of `WebGuestAccountStore`; reached
/// through `package:livefire/livefire_io.dart` (the one `dart:io` import,
/// so the web build never sees it).
final class FileGuestAccountStore implements GuestAccountStore {
  FileGuestAccountStore(this.directory, {this.fileName = 'livefire-guest-account.json'});

  final Directory directory;
  final String fileName;

  File get _file => File('${directory.path}${Platform.pathSeparator}$fileName');

  @override
  Future<GuestDeviceAccount?> load() async {
    final file = _file;
    if (!await file.exists()) return null;
    try {
      return GuestDeviceAccount.decode(await file.readAsString());
    } on FormatException {
      return null; // corrupt record: start over rather than break
    }
  }

  @override
  Future<void> save(GuestDeviceAccount account) async {
    if (!await directory.exists()) await directory.create(recursive: true);
    await _file.writeAsString(account.encode());
  }

  @override
  Future<void> clear() async {
    final file = _file;
    if (await file.exists()) await file.delete();
  }
}
