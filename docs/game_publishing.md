# Publishing a game on Livefire

A developer can start with a game idea or list a game they already host. Developers sign in with a Bluesky or other AT Protocol handle. If email, Google or GitHub is enabled, developers can also use that login and choose a publisher on Livefire’s personal data server (PDS) or connect an existing handle. The publisher writes the listing under their own DID, and Livefire indexes it for players. A developer can do this without operating a server or asking for admin access.

The public publisher accepts a compiled browser game folder. The publisher’s repository holds the browser code and release manifest. Livefire’s asset account holds the other files. The shared gateway serves both at one play link. It also provides durable shared rooms.

## Publish from a local project

1. The creator builds a game with their coding agent and plays it locally. The agent uses the Livefire SDK to prepare the web build and declare any services the game needs.
2. In the Livefire publisher the creator chooses **Upload game**, selects the prepared game folder, and connects their publisher identity. The UI summarizes what will be published and which services Livefire will run. If the folder contains only source, it gives the creator a build instruction they can copy to their coding agent.
3. **Preview** stores the web release in the creator’s selected PDS account. Livefire serves the browser build in an isolated frame and checks its requested services. An incomplete release stays in draft, with a specific error the creator can act on. During an update, the existing public release keeps serving players.
4. The creator plays the preview and chooses **Publish**. Livefire returns a stable play link and indexes the listing. Subsequent releases use the same link and retain the game’s saved state, including saved room data.

The publisher checks the services in the build against the shared gateway before uploading. The gateway provides shared room state. Additional native services require platform support.

## Developer experience

The public entry point is `https://livefire.pages.dev/publish/`. The SDK landing page and games hub link to the publisher. Unpublished drafts stay in the browser. The working UI is in [the publisher example](../apps/publisher/README.md).

| Screen | What the developer does | What Livefire does |
| --- | --- | --- |
| Sign in | Choose **Publish a game**. Sign in and authorize the publishing account. | Open the requested editor after verifying the publisher’s DID. |
| Start with an idea | Describe a game and choose whether the first prototype needs multiplayer. Copy the build prompt into a coding agent. | Save the private idea and generate a brief for a locally playable round. |
| Game listing | Enter a name and upload a build or supply an existing play URL. Optionally add a tagline, tags and cover. | Preview the card as they type. Save local drafts for this publisher. |
| Upload a build | Select the finished web folder and its entry page. Review files and total size, then choose **Upload build**. | Store code in the publisher’s repository and static assets in Livefire’s repository. Create a build record and offer a playable preview. Populate the game link when the developer releases that build. |
| Runtime requirements | Select a folder with a service declaration. | Show missing services before writing any files. |
| Review | Open the play link, try the game, then confirm **Publish game**. | Check the public directory, show the signed-in publisher’s handle and DID before writing. |
| Written to repository | Keep editing other drafts or check the directory again. | Remember the AT URI and revision returned by the PDS. Poll the public detail endpoint for that exact revision. |
| Listed | Open the games hub, or return later to edit the listing. | Show **Listed** only after the directory confirms the matching URI and CID. Update the original record in place. |
| Remove | Expand **Remove listing** and confirm. | Delete the reviewed revision with a compare-and-swap, keep the local draft and allow the index to catch up. |

## Upload and play

Open the publisher and choose the built web folder. The folder picker lists HTML entry pages and the upload size. Limits are 256 public files, 16 MiB per file and 64 MiB total. Choose **Upload and preview**, open the preview, then **Review listing** and **Publish game**. The result includes the stable play link. A preview is public as soon as its build record is written. [Livefire publisher](https://livefire.pages.dev/publish/)

The build record in `sg.com.holotype.game.build` pins the entry page, code blobs and optional asset-set record. The asset set records each static file’s path and blob in Livefire’s repository. The gateway verifies the manifest and each served blob. Publishing atomically changes the catalog’s build reference. An interrupted upload leaves the published revision active. Edit the listing to upload a replacement or choose **Review previous build** to restore the prior published build. Removing the listing withdraws its stable link. The independently addressable preview still uses the files in both repositories.

The shared gateway opens the game in a sandboxed iframe. Use relative paths for scripts and assets and `document.baseURI` to resolve asset URLs. The frame has a synchronous, game-scoped subset of localStorage and sessionStorage (getItem, setItem, removeItem, clear, key and length). Each area can store 128 keys and 64 Ki UTF-16 code units. Use `window.livefire.url` for the shareable play address. The publisher’s identity stays on the publisher origin.

### Shared room state

The browser API is available before the entry page runs. A room invitation is a random secret. Anyone given that invitation can read the room and submit a replacement state. A room accepts 16 KiB of JSON per update. Participants can share an invitation through a URL fragment. The game decides which links to display.

```js
const id = livefire.newRoom();
const {version} = await livefire.readRoom(id);
await livefire.writeRoom(id, version, {turn: 1, score: 10});
```

Persist the invitation in game storage to reopen it later. A conflicting write throws an error with status 409 and the latest document in `error.current`. Preview rooms are independent from published rooms. A published game keeps its room namespace across updates.

A prepared game may include `livefire.json` with `{"format":1,"entry":"index.html","services":["room-state"]}`. Browser-only games can omit it. The publisher stops before upload if a game declares a service the shared gateway cannot provide. A published Wasm worker can also run realtime physics in a room and stream authoritative snapshots to players. [Realtime room worker guide](worker-abi.md#realtime-room-workers)

## Ownership and failure handling

- **Publisher.** The developer controls `at://<developer-did>/sg.com.holotype.game.catalog/<key>`. Developers sign in before the editor opens. To edit from another browser, they sign in as the same owner and choose **Find my published games**.
- **Directory unavailable.** Keep the draft editable and give the developer a retry. A directory outage after a successful write leaves the record in the repository.
- **Write interrupted.** Save the owner and record key before writing. Use the same key on retry. Edits and removals carry the last observed CID so an intervening edit can be reported as a conflict.
- **Identity changed.** Stop the write and identify the original publisher. Never silently publish an existing listing under a replacement identity.
- **Directory lag.** A missing or stale directory entry after a successful write is a pending index update. Rechecking the directory performs a read.
- **Game referee.** A game may operate a second identity to sign or publish results. That identity has no role in creating the developer’s listing.

## Run a Wasm worker when a player takes an action

Include a compiled Wasm module in the same folder as the browser client. In `livefire.json`, declare the operations the game may invoke and the callers and host capabilities each operation accepts.

```json
{
  "format": 1,
  "entry": "index.html",
  "services": ["worker"],
  "worker": {
    "module": "backend.wasm",
    "abi": 1,
    "operations": {
      "generate": {"callers": ["player"], "capabilities": ["provider:generator"]}
    }
  }
}
```

In the game, call `await livefire.invoke("generate", input, {requestId})`. Use a fresh UUID for each deliberate action and reuse it when retrying that action. In the trusted player shell, **Player account** signs in with an AT Protocol handle. A release allowing guests also offers **Play as guest**. The authenticated DID identifies the caller. Livefire checks the release policy before loading Wasm. The uploaded frame receives only the result or a status-bearing error.

Caller lists accept `public` for anonymous use, `player` for a signed-in AT Protocol user, `guest` for a hosted guest, `publisher` for the release owner, an explicit DID, or `participant`. The last policy uses `input.match` as the record key of a `sg.com.holotype.game.participants` record in the publisher's repository. Its `members` array contains the caller's DID, its `release` field is the build record CID, and `scope` is `g/<publisher DID>/<catalog key>` for a listed game, `b/<publisher DID>/<build key>` for a direct preview, or `b/<publisher DID>/<catalog key>/<build key>` for a draft preview. The publisher can change membership independently of the build.

The worker exports `memory`, `alloc(length: i32) -> i32`, and `invoke(ptr: i32, length: i32) -> i64`. Input is UTF-8 JSON with `operation`, `actor` (verified DID or null), and `input`. Pack the output JSON's pointer into the high 32 bits and its byte length into the low 32 bits of the returned integer. The host creates fresh guest memory for each request. The maximum module size is 512 KiB. The guest memory limit is 8 MiB. The HTTP invocation envelope is limited to 24 KiB and encoded results to 64 KiB.

For credentials, import `livefire.call(namePtr, nameLen, inputPtr, inputLen, outPtr, outCapacity) -> i32` with six i32 arguments. Pass the UTF-8 binding name and a JSON argument. The result is JSON written into the supplied buffer. The return value is the byte count. Declare `provider:<name>` on the operation and configure that binding from the trusted player shell while signed in as the publisher. The runtime sends the credential to the approved provider. The public game bundle receives the selected result field. [Runtime setup and limits](../apps/worker_runtime/README.md)

The [worker authoring guide](worker-abi.md) includes the ABI, local validator, durable jobs, public actions, referee receipts and versioned replay URLs.
