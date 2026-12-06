import 'package:livefire_publishing/livefire_publishing.dart';

/// Web compile smoke for the games hub barrel (`package:livefire_publishing/livefire_publishing.dart`):
/// the catalog record model, `HubPublisher` and `HubDirectory` must compile
/// for web JS **and** Wasm with no `dart:io` in the graph — the browser
/// publishes from the same code the VM does.
///
/// ```sh
/// dart compile js   tool/compile_smoke.dart -o /tmp/livefire-hub.js
/// dart compile wasm tool/compile_smoke.dart -o /tmp/livefire-hub.wasm
/// ```
void main() {
  final listing = GameListing(
    name: 'smoke',
    playUrl: Uri.parse('https://play.example/smoke'),
    icon: const HubImage([1, 2, 3]),
    tags: const ['test'],
    players: (min: 1, max: 2),
    updatedAt: DateTime.utc(2026),
  );
  final record = GameListing.fromRecord(
    listing.toRecord(icon: listing.icon!.descriptor('bafkrei${'a' * 52}')),
  );
  final cid = fileCid([1, 2, 3]);
  final publisher = HubPublisher();
  publisher.close();
  HubDirectory(Uri.parse('https://node.example')).close();
  print('${record.name} $cid ${tid()}');
}
