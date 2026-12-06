# Livefire publishing SDK

Import `package:livefire_publishing/livefire_publishing.dart` to validate a game build, upload its files, check release readiness, and publish a listing under the developer’s DID. The package also provides the catalog and directory types used by the Livefire node.

The [Dart CLI](../../apps/cli) and the [browser publisher](../../apps/publisher) supply files and an authorized repository transport. Both use the same release and listing APIs. The package runs on Dart VM, web JavaScript, and web Wasm. Its dependencies are HTTP, hashing, and CID libraries.

- [Developer publishing workflow](../../docs/game_publishing.md)
- [Catalog and directory API](../../docs/games_hub.md)
- [Publishing lexicons](lexicons)
