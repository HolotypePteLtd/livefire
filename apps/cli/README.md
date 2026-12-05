# Livefire CLI

The CLI uses Dart 3.12 or later and the system SQLite library. From the Livefire SDK checkout, build the executable and put it on your PATH.

```sh
cd apps/cli
dart pub get
mkdir -p build
dart compile exe bin/livefire.dart -o build/livefire
./build/livefire --help
```

You can also run `dart run bin/livefire.dart` from `apps/cli` during development. Both forms use the same config and local publishing state. The CLI and browser share [build validation and publishing in the Dart SDK](../../packages/livefire_publishing/lib/livefire_publishing.dart).

## Developer workflow

Use `--context livefire` for the official service. For your own installation, configure a context with its publisher, gateway, and asset DID. Set `defaultContext` in the config to select it automatically.


```sh
livefire login your.handle --context livefire
livefire whoami --context livefire
livefire check ./build/web
livefire preview ./build/web --json --context livefire
livefire publish RELEASE_ID --name "My game" --yes --context livefire
livefire status GAME_ID --context livefire
```

The first command opens AT Protocol authorization. For a coding agent or a terminal without an automatic browser launcher, use `login your.handle --no-browser` and open the emitted URL on the machine running the CLI. The callback returns to a temporary loopback listener. The issuer must support AT Protocol's localhost client. PKCE and DPoP stay with the CLI. `logout` clears the CLI session and requests revocation if the issuer supports it.

`check` checks the folder and worker ABI locally. If the release declares public match rules, install the SDK's `livefire-rules-profile` on PATH or pass `--rules-validator /path/to/livefire-rules-profile` to also verify the integer-only profile locally. The hosted referee checks this profile before granting access.

`preview` creates a public, immutable release. Browser code and the manifest live in the publisher's PDS. Livefire hosts the other assets. Use the returned preview URL to play the exact release. If a worker needs credentials or a public referee, use **Player account → Worker credentials** on that preview, select **Production**, and approve the listed access. Use its retention control to keep a version-specific match URL on an archive-enabled gateway.

`publish` promotes the preview for that game ID using the catalog record's previous CID. The stable play URL survives updates. To update a listing from a different folder or checkout, pass its game ID to `preview --game GAME_ID`. To reuse one build across listings, pass `--game GAME_ID` to disambiguate promotion. The directory may take time to index repository writes. To withdraw a listing, run `unpublish GAME_ID --expect-cid LISTING_CID --yes` using the CID from `status`. Existing public records and retained match releases have their own lifetimes.

Use `--json` for automation. Standard output contains the result or structured error. Sign-in links and progress use standard error. Exit status 1 means the command failed and 2 means a read-only diagnostic returned an unhealthy or incomplete report.

## Livefire Server Admin workflow

The [Livefire Server Admin](../site/src/content/docs/docs/glossary.md#people-and-permissions) selects an installation with `--context` for every admin command. Configure contexts in `~/.config/livefire/config.json` or pass `--config PATH`. `LIVEFIRE_CONFIG_DIR` selects an isolated configuration and state directory. Admin credentials stay in the named environment variable. Paths in backup configuration refer to local snapshot files.

```json
{
  "contexts": {
    "studio": {
      "gateway": "https://games.example.com",
      "publisher": "https://publish.example.com",
      "assetDid": "did:web:assets.example.com",
      "node": "https://livefire.example.com",
      "pds": "https://pds.example.com",
      "executor": "https://executor.private.example.com",
      "operatorTokenEnv": "STUDIO_LIVEFIRE_OPERATOR_TOKEN",
      "backups": {
        "node": {"path": "/backups/node.sqlite3"},
        "gateway": {"path": "/backups/gateway.sqlite3"},
        "worker": {"path": "/backups/workers.sqlite3"},
        "pds": {"path": "/backups/pds.tar.zst"}
      }
    }
  }
}
```

```sh
livefire admin health --context studio
livefire admin game inspect https://games.example.com/g/PUBLISHER/GAME_ID/ --context studio
livefire admin jobs list --status uncertain --context studio
livefire admin backup status --context studio
```

Configure the executor with a distinct `WORKER_OPERATOR_TOKEN` of at least 32 characters and set the matching environment variable for this CLI context. The private executor serves read-only health and job metadata. The token cannot run workers, manage credentials, read job payloads, or perform mutations. Use a trusted connection to the private executor.

`health` checks the gateway and configured node, PDS and executor. `game inspect` reads the active release, or the exact release from a retained play URL. `jobs list` returns up to 100 recent jobs and accepts an exact `--scope` filter. `backup status` runs a read-only SQLite integrity check on configured SQLite snapshots and reports whether the configured PDS backup file exists. Set an optional `lastVerifiedRestore` value per backup after an independent restore drill. See the [worker runtime guide](../worker_runtime/README.md) for making snapshots and restoring them.

## Publish a player-authored record

Run `livefire agent publish record.json --client URL --check` with the
release-specific URL from the game. When the player is ready, run it without
`--check` and show them the browser approval link. The command uses a separate
temporary OAuth session for the release. Use `--handle` for a specific account.
The CLI returns the record URI and CID after writing to the player's PDS.

`dart run tool/bundle_agent.dart --target darwin-arm64 --output PATH` builds a
standalone download for Apple Silicon on a matching host. Use the corresponding
target on Intel Mac or Windows. The site build can cross-compile the Linux
downloads and reads prebuilt ZIPs from `apps/site/agent-downloads/` for other
hosts. Build those archives with the same public `GAME_ORIGIN` and
`PUBLISHER_ORIGIN` as the site.
