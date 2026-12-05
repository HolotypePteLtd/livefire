# Publish a game to the Livefire hub

A browser publisher for the Livefire games directory. Choose your built game folder, upload it, and try the generated preview. Review and publish to get a stable player link. The shared gateway supplies browser storage and shared room state. The service declaration in a prepared folder identifies additional runtime needs before uploading. **Start with a game idea** generates a prompt for a coding agent. Drafts stay in this browser.

```sh
python3 tool/build.py
python3 -m http.server 8899 --bind 127.0.0.1 -d build/web
```

Open `http://127.0.0.1:8899/` and sign in to start a blank listing. Choose a saved draft under **Your listings on this device** to continue editing it. Signing back in after a reload resumes the selected draft. Choose **Start with a game idea** for a coding prompt or **Download a sample game** to try uploading a folder. Set `?node=http://127.0.0.1:8798` to use a local hub. Build with your installation’s origin settings to publish through its API. See the [self-hosting example](../../deploy/self-host/README.md). A draft stays in the browser until its creator uploads a release or publishes a listing.

Sign in with a Bluesky or AT Protocol handle to publish under that account’s DID. The browser requests game record and upload permissions from the account’s provider. Browser code, builds and catalog records go to the selected repository. Images, models, audio and other data go into Livefire’s asset account. The build pins the exact asset record, and the editor can download the complete release as a ZIP. When email, GitHub or Google is enabled, the developer can also sign in that way and choose a hosted publisher handle. The account guide lives at [/developers/publisher-accounts/](https://livefire.pages.dev/developers/publisher-accounts/). Unpublished drafts stay on this device.

The page and CLI use the [shared Dart publisher](../../packages/livefire_publishing/lib/livefire_publishing.dart) for build validation, uploads, release approval, and listing changes. The build compiles the Dart account and editor UI to JavaScript. Node builds the browser OAuth adapter and runs the browser fixtures. The OAuth redirect and client metadata use the canonical HTTPS publisher URL. Run `dart ../game_gateway/tool/build.dart` before running either browser fixture. Run `node tool/check-atproto.cjs http://127.0.0.1:8899` for an isolated browser test that exercises OAuth, upload and publication. The [operator guide](../site/PUBLISHER_AUTH.md) covers Google, GitHub and email activation.

To stage the UI at the proposed public path, build with `python3 tool/build.py --output /path/to/site/dist/publish` after building the SDK site. Run `node tool/check-ui.cjs http://127.0.0.1:8899` against a served local build with Playwright and Chrome installed for the isolated UI checks.

See the [publishing design](../../docs/game_publishing.md) for the public entry point, ownership, planned third-party guest integration and rollout checks.

| Call | What it does |
| --- | --- |
| `window.hub.useRepository(did, origin, fetch)` | Bind publishing requests to the active account and its browser fetch adapter. |
| `window.hub.publish({name, tagline, playUrl, tags, icon: {base64, mimeType}, rkey?, expectedCid?})` | `HubPublisher.publish`: the icon uploaded as a blob to the developer's own repo, then the `sg.com.holotype.game.catalog` record written there — created, or swapped in place at `rkey` |
| `window.hub.unpublish({rkey})` | Deletes the record (the hub tombstones it) |
| `window.hub.publishActivity({gameUri, gameCid, kind, title, …})` | A `sg.com.holotype.game.activity` envelope for the feed |
| `window.hub.list({tag?, cursor?})` | Read games indexed by the node. |
| `window.hub.listPublished({cursor?})` | Read the signed-in publisher’s catalog records directly from their repository. |

The node indexes its firehose. For an external repository, the publisher submits the catalog address to the website. The directory verifies the record at the owning PDS.
