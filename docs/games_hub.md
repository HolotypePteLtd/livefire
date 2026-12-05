# The games hub

A universal, permissionless catalog of games on Livefire — and the feed of
what happens in them. The model in one line: **a published game is a record
in the developer's own atproto repository; Livefire indexes it, never owns
it.** The network is the catalog.

```
  Developer (no account needed)                     Player            Anyone
  ──────────────────────────────                    ──────            ──────
  LivefireIdentity ─► device identity on the PDS
  HubPublisher.publish() ─► blobs + record ──► at://<did>/sg.com.holotype.game.catalog/<tid>
                                                   │ firehose
                                                   ▼
                                       Livefire node ─► directory index (its own store)
                                                   │            │
                                        GET /v1/games      GET /v1/activity
                                        GET /hub/          "N playing now" ◄─ rooms tagged `game`
```

Decisions taken up front: v1 has **no moderation** (chronological listing,
rate-limited ingest at the PDS; the hub lists what the network holds),
**hosting stays external** (`playUrl` points anywhere — Livefire serves the
room, never the build), and the records are **plain atproto records**: any
client that speaks XRPC can publish or read one.

For the browser publishing flow and hosted services, see the [game publishing design](game_publishing.md).

## Records

Two Lexicons under the `sg.com.holotype` namespace used by the SDK
(`packages/livefire_publishing/lexicons/`).

### `sg.com.holotype.game.catalog` — a game

One record per game, key a TID, in the **developer's** repository.

| Field | Type | Notes |
| --- | --- | --- |
| `name` | string, 1–64 | Required. |
| `tagline` | string, ≤160 | One line, on the card. |
| `description` | string, ≤4000 | Optional. |
| `playUrl` | uri (http/s) | Required. The Livefire play link or the existing game URL. |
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

### `sg.com.holotype.game.activity` — what happened

One cross-game envelope, published by the game's **service account** (its
referee) in that account's repository: `game` (a strong ref to the catalog
record), `kind` (the game's own verb: `result`, `achievement`, `season`…),
`title`, optional `detail`, `players` (DIDs), `spectateUrl`, `at`. Games that
already publish a richer result record are indexed from that record instead —
The hub indexes the shared activity envelope.

## The node

`livefire_server/lib/src/hub/`:

- **`firehose.dart`** consumes `com.atproto.sync.subscribeRepos` over a
  WebSocket (a PDS's own feed, or a relay's), with the cursor kept in the
  node's store so a restart resumes where it stopped. Frames are a header
  map plus the message; commits carry their records in a CAR v1 block array,
  decoded by **`dag_cbor.dart`** (the DAG-CBOR subset the feed uses — the
  SDK's encoder had no decoder). Reconnects back off from 1 s to 30 s; a
  frame the decoder trips over is logged, never fatal.
- **`directory.dart`** is the index, in the node's SQLite (`hub_games`,
  `hub_game_tags`, `hub_activity`, `hub_firehose`). A catalog create/update
  mirrors the record (so the page lists without resolving every DID), a
  delete sets `gone=1` and keeps the row — the **tombstone** (a re-publish at
  the same key revives it). Catalog changes, activity envelopes and known
  result records become one chronological `hub_activity` list.
- **`hub_api.dart`** serves the reads and the page; **`GamesHub`** wires the
  three.

### Endpoints

| Route | What |
| --- | --- |
| `GET /v1/games?tag=&limit=&cursor=` | `{items: [...], cursor?}` — listed games, newest publication first; `tag` filters; `limit` ≤50; cursor pages. Each item: `did, rkey, uri, cid, record, name, iconUrl, screenshots[], playingNow, indexedAt`. `iconUrl`/`screenshots` are `com.atproto.sync.getBlob` URLs on the PDS the record was seen on. |
| `GET /v1/games/{did}/{rkey}` | `{game}` or 404 `{"error":{"code":"not_found","message":"This game was unpublished."}}` for a tombstone, `Unknown game.` otherwise. |
| `GET /v1/activity?limit=&cursor=` | `{items: [...], cursor?}` — `at, kind, title, detail, players[], uri, gameUri?, gameName?, spectateUrl?`; `kind` is `publish`, `update`, `unpublish`, `activity`, or the result record's collection. |
| `GET /hub/` | The hub page: cards (cover art, name, tagline, tags, players, **N playing now**, Play and Watch), a tag filter, the recent-activity column, and the "list your game" box. Embedded HTML/CSS/JS like the panel; CSP `script-src 'self'`; every record field is set through `textContent`. |

The reads are public and CORS-open (`Access-Control-Allow-Origin: *`),
dispatched before the API-key gate — the directory is public, like the
catalog it mirrors. Writes never come here.

### "N playing now"

Games tag rooms with their catalog record at creation:
`POST /v1/rooms {template, config, game: "at://<did>/sg.com.holotype.game.catalog/<tid>"}`
(anything but a catalog AT URI is a 422 `invalid_game`). The directory sums
connected sessions over the live rooms carrying each `game` — no extra
bookkeeping, honest by construction (a room with nobody connected counts 0).

### Configuration (`node.json`)

```json
"hub": {
  "firehoseUrl": "wss://pds.example.com/xrpc/com.atproto.sync.subscribeRepos",
  "docsUrl": "https://rooms.example.com/docs/games-hub/"
}
```

Present turns the hub on. `firehoseUrl` defaults to the `ident` block's PDS
(the origin rewritten to its `subscribeRepos` route) — the records it sees
then live on that PDS, which is also where their cover art is fetched from;
set it explicitly to consume a relay's feed instead. `docsUrl` is where the
page's publishing box links. Without `hub`, `/v1/games*`, `/v1/activity` and
`/hub/` 404.

## The SDK

`package:livefire_publishing/livefire_publishing.dart` (Dart, web and VM):

- **`GameListing` / `GameRecord`** — the catalog record, `toRecord()` and
  `fromRecord()` with the lexicon's limits enforced.
- **`HubPublisher`** — `publish(who, listing, {rkey, expectedCid})` is the one
  call: every image uploaded as a blob to the developer's repository
  (`uploadBlob`), then the record written (`createRecord` the first time;
  `putRecord` with the previous CID when re-publishing at the same key;
  `HubConflict` on a stale expectation, `HubAuthRequired` on a refused token).
  `unpublish(who, rkey)` deletes the record; `publishActivity(who, event)`
  writes the envelope. `HubCredentials` is the shape a guest session already
  has — `did`, `pdsUrl`, `accessToken` — so a developer needs no account: the
  device identity the identity ladder mints (`/ident/device-account`, recovery
  before mint, a PDS token with every session) publishes to its own repository.
- **`HubDirectory`** — `games({tag, cursor, limit})`, `game(did, rkey)`,
  `activity({cursor, limit})` against a node.

```dart
final me = await LivefireIdentity(nodeUrl: node).ensureGuest();
final published = await HubPublisher().publish(
  HubCredentials(did: me.did, pdsUrl: me.pdsUrl!, accessToken: me.pdsAccessJwt!),
  GameListing(
    name: 'Rocket League of Zombies',
    tagline: 'Two-minute matches.',
    playUrl: Uri.parse('https://play.example/rocket'),
    icon: HubImage(iconPng),
    players: (min: 2, max: 4),
    updatedAt: DateTime.now(),
  ),
);
// at://<me.did>/sg.com.holotype.game.catalog/<tid> — in the developer's repo
```

`apps/publisher` is this as a static page (`window.hub` behind
`publisher.dart.js`).

## Local verification

The site and gateway tests exercise catalog publication, updates, removal,
and release hosting with fixture repositories. The browser publishing check
also exercises AT Protocol sign-in, uploading, and directory discovery.
See the [publisher README](../apps/publisher/README.md) for how to run it.

## Not in v1

Moderation and reporting; ranked or edited listings; multi-source ingest
beyond one firehose endpoint; search; an OAuth (Bluesky) developer identity
in the SDK publisher (the credential shape fits one; the SDK has no XRPC
session for an OAuth account yet).
