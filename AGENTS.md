# Livefire platform boundary

Every game enters Livefire through the public publisher under its developer’s DID. Keep game clients, assets, guides, record schemas, native authorities and presentation in the game’s own project and release. Shared platform code discovers release capabilities from validated manifests. Apply this to the SDK, gateway, directory, website, build scripts and deployments. Use isolated test fixtures to exercise the public contract.

Put runnable Livefire applications under `apps/` and reusable Dart libraries under `packages/`. Keep deployment configuration in `deploy/`.
