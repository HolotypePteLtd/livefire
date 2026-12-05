---
title: Detailed guide
description: Publishing formats and limits, hosted features, AT Protocol records, APIs, and self-hosting guides.
---

For the upload-and-publish steps, see [Publish a game](/docs/games-hub/).

## Choose a guide

| What you’re working on | Guide |
| --- | --- |
| Uploading a build or adding a hosted feature | [Publishing requirements](#publishing-requirements) |
| Adding physics, chat, or multiplayer with the SDK | [Multiplayer quickstart](/docs/multiplayer-server/) |
| Creating SDK rooms from your game’s backend | [Room API](/docs/api/) |
| Running your own Livefire services | [Self-host Livefire](/docs/self-hosting/) · [Sample installation](/docs/sample-installation/) |
| Understanding a Livefire or AT Protocol term | [Glossary](/docs/glossary/) |

## How the services fit together

The **Game Gateway** is the web service that serves uploaded games. The **Worker Runtime** runs game workers. The **Livefire Node** provides player sign-in and multiplayer rooms for games that integrate with the SDK. A Livefire Server Admin runs these services for an installation. In a self-hosted deployment, the admin sets the gateway’s worker address and internal credentials. [Sample installation](/docs/sample-installation/#publish-a-game-that-has-a-room-worker)

## Publishing requirements

### Build files, ownership, and limits

Your account’s personal data server (PDS) stores the release record and the HTML, scripts, styles, and WebAssembly. Livefire’s asset account stores other files such as images, models, sounds, and fonts. The release pins the exact asset set by AT URI and CID.

| Limit | Value |
| --- | --- |
| Files per build | 256 |
| Size per file | 16 MiB |
| Total size per build | 64 MiB |
| Hosted asset storage per publisher | 256 MiB, with a minimum charge of 16 KiB per distinct stored file |

Unpublished drafts stay in the browser where you created them. Uploaded previews can be opened through their preview links before the game is listed. Choose **Download release (.zip)** to export both sets of files and the game configuration. After you remove a listing, the uploaded records and independently addressable previews can still exist. [Publisher accounts and game ownership](/developers/publisher-accounts/)

### Declare hosted services

A browser game can be uploaded with just its entry page and assets. If it uses a hosted service, include a `livefire.json` file at the root of the build folder. For a game that uses shared rooms, the file can contain:

```json
{"format": 1, "entry": "index.html", "services": ["room-state"]}
```

For a realtime simulation, declare both `worker` and `room-worker` and add a `room` policy to the worker descriptor. The policy sets who can join, the tick rate, and room capacity. Livefire starts the worker when an authorized player joins and streams snapshots to the game. See the [worker authoring guide](https://github.com/HolotypePteLtd/livefire/blob/master/docs/worker-abi.md#realtime-room-workers) for the manifest and browser API. The publishing page checks whether Livefire can run that worker before upload.

Enter your game's listing details and try the preview. Players get a stable link when you publish. Updating that listing keeps its link and published game state.

### Save a round in a hosted game


```js
const id = localStorage.getItem("round") || livefire.newRoom();
localStorage.setItem("round", id);
const { version, state } = await livefire.readRoom(id);
await livefire.writeRoom(id, version, { score: (state?.score ?? 0) + 1 });
```

Share the room ID with someone you want to play with. Anyone who has the ID can read or change the round. A stale version produces a conflict, so a multiplayer client should reread the state before retrying. Preview rooms and published rooms have separate saves.


## Give players an agent action

Add an `agent` object to the `livefire.json` in your browser build. Include a UTF-8 text or Markdown file with your game’s instructions for creating the record and its assets.

```json
{
  "format": 1,
  "entry": "index.html",
  "services": [],
  "agent": {
    "label": "Design a track",
    "instructions": "authoring/track.md",
    "collection": "org.example.track",
    "blobTypes": ["image/png"]
  }
}
```

Upload and preview the folder. The hosted player offers a copyable instruction for that release and exposes its URL to your UI as `window.livefire.agentInstructions`. The guide and OAuth metadata are pinned to the build. The publisher’s DID appears in the consent flow. The reusable Livefire tool asks to create records in the declared collection and upload the blob types used in the player's design. The agent writes directly to the consenting player's PDS.


## Records

A hosted build uses `sg.com.holotype.game.build` to associate code paths with blobs. Its optional `assets` strong reference pins a `sg.com.holotype.game.assetSet` record in the Livefire asset account. That record maps the other relative paths to blobs there. The catalog record points to the published revision. Updating the listing keeps the same play link. Developers using the SDK can also publish a URL for a game hosted elsewhere.

### Upload assets through the publishing API

A command-line publisher can use the same API as the browser. Send requests to the publisher origin, such as `https://livefire.pages.dev` for the official hosted service. Keep the developer’s repository credentials on their PDS connection. The asset API uses a separate one-hour token.

1. List each static file as an object with the keys `path`, `cid` and `size`, in that order. Use a relative path, a lowercase base32 CIDv1 for the raw bytes (SHA-256), and the byte length. Sort the array by path in ascending ASCII order. Compute `planKey` as the lowercase hex SHA-256 of the UTF-8 bytes of `JSON.stringify([publisherDid, files])`.
2. Generate 32 random bytes and encode them as a lowercase hex token. In the developer’s repository, create an `sg.com.holotype.game.assetGrant` record at a fresh TID. Include `$type`, `planKey`, `tokenHash` (lowercase hex SHA-256 of the UTF-8 token string) and `expiresAt` (an ISO timestamp one hour ahead). Keep the original token private.
3. Send `POST /api/asset-uploads` with JSON `{did, rkey, files}`. Use `Authorization: Bearer <token>` for this and both subsequent calls. The response lists the missing CIDs in `missing`. Once the session opens, delete the grant from the developer’s repository using its returned CID as `swapRecord`.
4. Send the raw bytes for each missing CID to `PUT /api/asset-uploads/{cid}`. Then send `POST /api/asset-uploads/complete` with an empty body. The response contains the asset set’s `{uri, cid}`. Both operations can be retried.
5. Upload the browser code to the developer’s PDS. Put the asset set reference in the build record’s `assets` field. Use the publisher’s `manifestKey` helper to compute the build record key. Preview the build, then create or update the catalog record with a strong reference to that build. A code-only game can skip the asset API.

The Livefire CLI and browser publisher use the same Dart publishing SDK to prepare a release. [Publishing SDK](https://github.com/HolotypePteLtd/livefire/tree/master/packages/livefire_publishing)

### `sg.com.holotype.game.catalog` — a game

One record per game, key a TID, in the **developer's** repository.

| Field | Type | Notes |
| --- | --- | --- |
| `name` | string, 1–64 | Required. |
| `tagline` | string, ≤160 | One line, on the card. |
| `description` | string, ≤4000 | Optional. |
| `playUrl` | uri (http/s) | Required. Livefire play link or an existing game address. |
| `spectateUrl` | uri | Optional read-only page for a live or finished game — the hub links **Watch** when present. |
| `icon` | blob (png/webp/jpeg, ≤256 KiB) | Cover art, on the card. |
| `screenshots` | array of blob (≤8, ≤1 MiB each) | Optional. |
| `tags` | array of string (≤8, 1–24 chars) | The listing's filter. |
| `players` | `{min, max}` | How many one room holds. |
| `version` | string, ≤32 | Optional. |
| `updatedAt` | datetime | Required. |

Updating the record **re-publishes in place** (same key, `putRecord` against
the previous CID); deleting it **unpublishes** the game (the index keeps a
tombstone). A record that does not fit the lexicon is never indexed.

### What happened — the activity envelope

`sg.com.holotype.game.activity` is one cross-game envelope, published by the
game's **service account** (its referee) in that account's repository: `game`
(a strong ref to the catalog record), `kind` (the game's own verb: `result`,
`achievement`, `season`…), `title`, optional `detail`, `players` (DIDs),
`spectateUrl`, `at`.

## The website directory

The publisher’s `/api/games` endpoint combines the node’s index with games published through Livefire from other PDS hosts. When a developer publishes from an external account, the website verifies the catalog address at the owning PDS. The directory reads the public record again when displaying it.

## The node

- **The firehose.** The node consumes `com.atproto.sync.subscribeRepos` over a
  WebSocket (a PDS's own feed, or a relay's), keeping the cursor so a restart
  resumes where it stopped. Commits carry their records in a CAR v1 block
  array, decoded by a small DAG-CBOR decoder in the node. Reconnects back off;
  a frame the decoder trips over is logged, never fatal.
- **The directory** is the index, in the node's SQLite. A catalog create/update
  mirrors the record (so the page lists without resolving every DID); a delete
  sets `gone=1` and keeps the row — the **tombstone** (a re-publish at the
  same key revives it). Catalog changes, activity envelopes and known result
  records become one chronological feed.
- **The page and the API** serve it.

### Endpoints

| Route | What |
| --- | --- |
| `GET /v1/games?tag=&limit=&cursor=` | `{items: [...], cursor?}` — listed games, newest publication first; `tag` filters; `limit` ≤50. Each item: `did, rkey, uri, cid, record, name, iconUrl, screenshots[], playingNow, indexedAt`; image URLs are `com.atproto.sync.getBlob` on the PDS the record was seen on. |
| `GET /v1/games/{did}/{rkey}` | `{game}`, or 404 `This game was unpublished.` for a tombstone. |
| `GET /v1/activity?limit=&cursor=` | `{items: [...], cursor?}` — `at, kind, title, detail, players[], uri, gameUri?, gameName?, spectateUrl?`; `kind` is `publish`, `update`, `unpublish`, `activity`, or the result record's collection. |
| `GET /hub/` | On Livefire this opens the [player directory](/). Self-hosted nodes serve their own hub. Read publishing history through `/v1/activity`. |

The reads are public and CORS-open, dispatched before the API-key gate — the
directory is public, like the catalog it mirrors. **Writes never come here.**

### "N playing now"

Games tag rooms with their catalog record at creation:
`POST /v1/rooms {template, config, game: "at://<did>/sg.com.holotype.game.catalog/<tid>"}`
(anything but a catalog AT URI is a 422 `invalid_game`). The directory sums
connected sessions over the live rooms carrying each `game` — no extra
bookkeeping, honest by construction.

### Configuration (`node.json`)

```json
"hub": {
  "firehoseUrl": "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos",
  "docsUrl": "https://rooms.example.com/docs/games-hub/"
}
```

Present turns the hub on. `firehoseUrl` defaults to the `ident` block's PDS
(the origin rewritten to its `subscribeRepos` route) — the records it sees
live on that PDS, which is also where their cover art is fetched from; set it
explicitly to consume a relay's feed instead. Without `hub`, the routes 404.

## The SDK

`package:livefire_publishing/livefire_publishing.dart` (Dart, web and VM): **`GameListing`** (the record,
`toRecord()` / `fromRecord()` with the lexicon's limits enforced),
**`HubPublisher`** — `publish(who, listing, {rkey, expectedCid})` is the one
call: every image uploaded as a blob to the developer's repository, then the
record written (`createRecord` the first time; `putRecord` with the previous
CID when re-publishing at the same key; `HubConflict` on a stale expectation,
`HubAuthRequired` on a refused token); `unpublish()`; `publishActivity()`;
and **`HubDirectory`** for reads. Create `HubCredentials` using the authorized publisher’s DID, PDS URL, and access token. Catalog writes use that publisher’s repository.

```dart
import 'package:livefire_publishing/livefire_publishing.dart';

final published = await HubPublisher().publish(
  publisherCredentials,
  GameListing(
    name: 'My browser game',
    tagline: 'Two-minute matches.',
    playUrl: Uri.parse('https://play.example.com/my-game'),
    icon: HubImage(iconPng),
    players: (min: 2, max: 4),
    updatedAt: DateTime.now(),
  ),
);
// The listing is stored in the publisher’s repository.
```

The CLI uses the same publishing SDK to check a build, create a preview, and manage listings. [CLI usage](https://github.com/HolotypePteLtd/livefire/tree/master/apps/cli) · [Catalog and directory implementation notes](https://github.com/HolotypePteLtd/livefire/blob/master/docs/games_hub.md)
