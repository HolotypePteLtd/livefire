# Shareable, hostable rooms — design doc

**Status: design only.** Nothing in this document is built **in this
repository** — beyond what every node already ships. A hosted node is
live in preview at `https://play.holotype.com.sg` (the self-hosted
server from this repo, run by us; API keys on request). Checkpoints,
room links beyond today's join URLs, the
room directory and the `transport_webrtc` package are all proposed
here, not shipped here. The player-hosted tier has proven prior art in
the original game's packages (§0) — that code is cited, not copied, and
still needs the §8 work to land here. Sizes are honest estimates,
re-read against the real prior art: small / medium / large, each with a
reason.

The product name is Livefire (renamed from Openfire); the Dart packages are
`livefire`, `livefire_server` and `livefire_node` (see the README note).

## 0. What this doc stands on

The prior art for player-hosted rooms is the `atmosphere_client` /
`atmosphere_flutter` pair from the original game repo. Both packages were
read for this pass; the design below cites them file by file. Four
subsystems, all real and all carrying the same engine this repo ships:

- **Transports.** `atmosphere_flutter/lib/src/rtc_peer.dart` builds
  `RtcRoomPeer` on `flutter_webrtc` with two data channels — a reliable
  ordered control channel and an unordered, zero-retransmit state lane
  (`atmosphere_flutter/lib/src/state_channel_init.dart`,
  `maxRetransmits: 0`). Media is rejected structurally, not just unused:
  `_validateSdp` throws if the session description contains an
  `m=audio` or `m=video` line or lacks `m=application`, and offers are
  created with `offerToReceiveAudio/Video: false`. Large messages are
  reassembled from 16 KiB frames with an explicit id/length/offset
  header (`atmosphere_client/lib/src/rooms/peer_messages.dart`,
  `PeerMessageCodec`).
- **Discovery and signaling.** Rooms are AT Protocol records; invites
  are `at://` URIs (`atmosphere_client/lib/src/rooms/room_models.dart`,
  `RoomRef`). The host's room record carries name, capacity, a 32-byte
  room key and a short expiry; guests signal by writing sealed
  offer/answer records and watching the open Jetstream firehose
  (`room_repository.dart`, `watchSignals`). The full host/guest
  orchestration — three hosting shapes, capacity checks, cleanup — is
  `atmosphere_client/lib/src/rooms/atmosphere_rooms.dart`.
- **Crypto.** Offers and answers are sealed with X25519 + HKDF-SHA256 +
  AES-GCM, context-bound to application, protocol version, room, offer
  record, sender, recipient and kind, with ephemeral per-join keys
  (`atmosphere_client/lib/src/rooms/room_crypto.dart`). This is
  required, not decorative: signaling rides a public firehose.
- **TURN credentials.** A client contract for a small HTTPS credential
  broker — Bearer access code, short-TTL ICE credentials, cache until
  expiry, honest error strings for rejected/rate-limited/unconfigured
  relays (`atmosphere_client/lib/src/rooms/ice_credentials.dart`).
  The broker itself (a Cloudflare-worker-shaped service) is not in
  these packages and is still to be written.

One fact dominates the build plan: **both atmosphere packages already
depend on this repository** — `atmosphere_flutter/pubspec.yaml` and
`atmosphere_client/pubspec.yaml` both declare `protocol` and `client`
as path dependencies into `rooms_sdk/packages/`, and
`_RtcGameConnection` in `rtc_peer.dart` implements all four transport
interfaces this repo defines (`GameConnection`, `BinaryGameConnection`,
`StateGameConnection`, `BinaryStateGameConnection` —
`packages/livefire/lib/src/connection.dart`). The WebRTC tier is not a
port to an alien API; it is proven code built against these exact
interfaces.

The identity stack's origin is recorded in this repo:
`packages/livefire/README.md` ("extracted from the original
consumer's `atmosphere_client` accounts stack") and
`packages/livefire/README.md` ("extracted from zombie golf's
`realtime_network` and `room_social` packages"). Note the deliberate
scope cut when identity was extracted: `atproto_identity` kept pure
identity and dropped **repository writes** — which the AT-record
signaling above needs, so §8 counts that cost honestly.

Not present in these packages (and not claimed below): the game-side
wiring, the browser-worker host adapter behind `acceptTransport`, and
the TURN broker server itself.

## 1. The promise

A room is a link: anyone who has it can join, from anywhere, in one tap.
Anyone can host that room — our server image, a community member's own
machine, or the player's own device for a casual match — and the room
speaks the same open wire protocol on all of them (`docs/protocol.md`,
`packages/livefire`). Because the room's settings, roster and
history can move between hosts as a checkpoint, no host is a trap: if a
server disappears, the room moves. Anti-lock-in, stated plainly: there is
no part of a room that only works on our servers.

## 2. Hosting tiers

| Tier | Where the room runs | Status |
| --- | --- | --- |
| **Hosted node** | Our server image, run by us | Live in preview (`play.holotype.com.sg`, API key on request); not yet self-serve or billed |
| **Player-hosted** | One player's device, over WebRTC data channels | Proven in the original game's packages; needs the §8 port |
| **Community-hosted** | Anyone's machine running the same image | Works today; needs directory + shared moderation to be useful |

### a. Hosted node (live in preview)

- **The developer** writes an authority (or configures a room template)
  and runs the image from this repo: `docker compose up -d` starts the
  rooms node, HTTPS and the docs site (`docker-compose.yml`,
  `deploy/Caddyfile`). Room creation, join tokens and sign-in are the
  HTTP API in `docs/control_plane_api.md`. Or skips all of that and
  uses the preview node we run.
- **The player** gets the fastest path: one domain, rooms always on,
  sign-in with Bluesky works out of the box
  (`packages/livefire_server/lib/src/atproto/`).
- **What it costs us** if we run it for people: bandwidth and a SQLite
  database per node (`packages/livefire_server/lib/src/node_store.dart`) —
  real but small per room; the honest unknown is abuse policing at
  scale. This is the "Hosted Starter / Hosted Pro" pair on the
  marketing site — Starter is live in preview (manual API keys); Pro
  and paid tiers are not sold yet.

### b. Player-hosted (one player's device is the server)

The engine already runs anywhere Dart runs: transports are interfaces
(`packages/livefire/lib/src/connection.dart`), an in-process transport
exists (`packages/livefire/lib/src/memory_transport.dart`), and the web
build is smoke-tested (`packages/*/tool/web_compile_smoke.dart`). The
missing piece is a WebRTC binding — and the prior art already built it
against these exact interfaces (§0): `AtmosphereRoomHost` in
`atmosphere_client/lib/src/rooms/atmosphere_rooms.dart` supports three
hosting shapes in one class, chosen at creation:

1. **`hub`** — the hub and authority run in-process in the hosting
   player's client; each remote peer attaches through
   `hub.runTransport(transport, identity: <DID>)`, so the peer's
   AT Protocol DID is its room identity (no server socket at all);
2. **`connectGame`** — each remote is bridged over loopback to a
   dedicated game process, with the bridge preserving lane semantics
   (`_PeerBridge` routes `{"type":"state",…}` to the disposable lane
   and binary frames to `sendBytes`);
3. **`acceptTransport`** — a browser-worker authority accepts verified
   transports (the worker adapter itself lives in the game repo).

- **The developer** opts a room type into player hosting; the client
  library embeds the hub, and the game ships a "host a match" button
  that publishes a room record and gets back an `at://` invite (§3).
- **The player** hosting needs no server and no port forward in the
  common case (WebRTC handles NAT; TURN is the fallback, §8e). The
  host's client refreshes the listing on a 2-minute heartbeat; if the
  refresh fails, "Existing players can keep playing" while the invite
  stops resolving (`atmosphere_rooms.dart`, `_refresh`).
- **Honest limit, stated in UI:** the hosting player's device runs the
  authority, so *the hosting player can cheat* — they hold the state.
  Position this tier for casual and co-op play; competitive play belongs
  on a hosted or community node. We label player-hosted rooms as such in
  the client and never rank them.

### c. Community-hosted (anyone runs the image)

- **The developer** does nothing new: the community host runs the same
  image, gets their own domain and their own API keys
  (`docs/control_plane_api.md`, `api_keys` in `node_store.dart`).
- **The player** experiences the same protocol on a different domain;
  identity is portable because bans and resume bind to the DID, not the
  host (`docs/identity.md`).
- **What it costs us**: nothing per host — that is the point. Our costs
  are the shared pieces communities opt into: the directory (§5), shared
  ban lists (§6), and possibly TURN (§8e).

## 3. Room links

Today a join URL is `https://host/play/<roomKey>?token=…`: the listener
verifies the HMAC token at the edge — signature, expiry, room binding —
and consumes it one-time after the socket upgrade
(`packages/livefire_server/lib/src/rooms_listener.dart`; token claims in
`packages/livefire_server/lib/src/join_tokens.dart`: `roomKey`, `expiresAt`,
`creator`, `nonce`, `did`, `handle`). TTL is already configurable
(`joinTokenTtlSeconds`, 60–86400 s).

**Design: the shareable room link** stays that URL for node-hosted
rooms, plus two optional parts, so existing flows do not change:

```
https://<host>/play/<roomKey>?token=<one-time join token>#<room id>@<directory hint>
```

- `host` + `roomKey` + `token` — the direct path, unchanged semantics.
- `room id` — a stable id for the room across host moves (checkpoint
  address, §4).
- `directory hint` — where to look if the direct path is dead (§5).

**Player-hosted rooms use the atmosphere invite instead — an `at://`
URI, no host address at all:**

```
at://did:plc:…/<namespace>.room/<key>
```

The prior art's shape (`room_models.dart`, `RoomRef.parse`, and
`AtmosphereRoomGuest.connect` in `atmosphere_rooms.dart`) is the
reference:

- The URI names the **host's DID and record**; everything else is
  fetched from the room record (name, capacity, 32-byte room key,
  `transport: 'webrtc'`, `state: 'open'`) via the host's resolved PDS.
- **Listings are deliberately short-lived:** hosts write a ≤10-minute
  `expiresAt` and refresh on a 2-minute heartbeat; guests refuse a
  listing that is already past *or* claims an expiry more than 15
  minutes out — "This room has expired. Ask the host for a new invite."
  (`AtmosphereRoomListing`). A stale invite is a dead link by design,
  not an error.
- **The room record's key pins the host:** the guest seals its offer to
  the listing's `publicKey` and rejects an answer under a different key
  — "The host changed. Use a fresh invite." (`AtmosphereRoomGuest`).
  Host identity is cryptographic, not reputational.
- **Join has a deadline:** the guest polls for the host's answer for at
  most 45 s, then reports "The host did not answer." Reconnects mint a
  fresh ephemeral key and signal record each attempt, while the resume
  token rides inside the data channel — signaling records are
  single-use, never replayed.

**The lesson carried in from the prior plan: the join token has no
validation seam into the game.** Today the token is verified at the
listener edge only; the authority's `validateJoin(joinFrame)` sees the
join frame, not the verified claims — the one exception is creator
tokens, which the client echoes into the join payload where the
authority's seam consumes them (`join_tokens.dart` class docs). For
shareable links that carry capabilities (observer, co-host, spectator
cap), self-echoed claims are not good enough: **the listener must hand
the verified token claims to `validateJoin` as server-asserted
context.** The seam exists; widening it is the small piece of work in
§8b. (The atmosphere tier already solved the same problem differently:
there the DID is verified at signaling time and handed to the hub as
the peer identity — `runTransport(…, identity: <DID>)` — so the game
sees a server-asserted identity with no self-echo at all.)

**Expiry.** Node links die with their token (default TTL above). A link
whose token is spent/expired degrades to a "knock" — the client may ask
the host API to re-issue, subject to the room's rules (public rooms:
yes; private: the room leader decides).

**Safe degradation, in order:**

1. Host answers, token valid → join (today's path). For `at://` links:
   listing fresh, host answers within 45 s → join.
2. Token spent/expired (or listing older than 15 minutes) → "ask for a
   fresh invite" screen; never a silent re-issue.
3. Host dead → try the directory hint: is there a checkpoint of this
   room id elsewhere (§4/§5)? If yes, offer *one explicit choice*:
   "This room moved — continue on <host>?" Moving a player between
   hosts must always be a visible decision, never automatic, because it
   changes who runs the authority.
4. No hint, no checkpoint → "room not found". Dead links are honest
   dead ends.

## 4. Portability — checkpoints

**Known engine constraint, documented before:** snapshots are quantized
views, not state. `SnapshotEncoder.quantize()` rounds floats to wire
precision (`packages/livefire/lib/src/snapshot_codec.dart`; "quantizes
floats to 4 decimal places like every other authority" —
`docs/room_templates.md`), and baselines exist so *clients* can catch up.
A snapshot cannot be fed back into an authority; there is no `restore()`
(`packages/livefire/lib/src/room_authority.dart`). Checkpoints must
capture **unquantized** authority state and must add a restore path.

**Checkpoint format sketch** (JSON, versioned, opaque authority blob per
template):

```json
{
  "format": "livefire.checkpoint/1",
  "roomId": "…stable id…",
  "roomKey": "summer-league-4",
  "createdAt": "2026-02-03T14:12:00Z",
  "host": "rooms.example.org",
  "config": { "template": "relay", "…": "the pinned room config" },
  "tick": 210, "elapsed": 3.5,
  "authorityState": { "…": "per-template unquantized state" },
  "roster": [
    { "id": "p1", "name": "Ray", "did": "did:plc:…", "role": "leader" }
  ],
  "chatTail": [ "…last N chat frames…" ]
}
```

- `config` is exactly what the node already persists per room (`rooms`
  table, `node_store.dart`) — a restarted node already rebuilds rooms
  from it, so a checkpoint starts from that and adds live state.
- `authorityState` needs per-template serialization: relay rows are
  JSON already; physics rooms need positions/velocities/colliders before
  quantization. This is the real work.
- On restore, the hub must **bump the epoch** so clients get a fresh
  baseline instead of mismatched deltas (epoch-change baselining
  already exists — `docs/protocol.md`, `room_hub.dart`).
- Resume across the move: players reconnect within the existing 15 s
  grace only if the same host is back; a checkpoint move is a fresh
  join with a new token, roster preserved.

**Estimate: medium.** New `restore()` capability on the authority
interface, per-template (de)serialization, one node endpoint
(`POST /v1/rooms/:id/checkpoint` fits the existing API shape), tests
that round-trip real matches. Not research — just careful interface
work that touches every template.

## 5. Open room directory

The Jetstream angle: discovery is a protocol, not our website. Opt-in on
both sides — a room that never lists stays private, and a directory
nobody trusts gets ignored.

**Corrected by the prior art, which is more open than my first sketch:**
for player-hosted rooms, the directory already exists as a design and
needs no bespoke service at all. Room listings are **AT Protocol
records** in a per-application collection, and the firehose is
**Jetstream** — the same open event stream Bluesky publishes
(`room_models.dart`: `RoomConfig.jetstream` defaults to the public
Jetstream endpoint; `room_repository.dart`: `watchSignals` subscribes
with collection filters and a resume cursor). Anyone can run a
directory by subscribing; anyone can browse a host's open rooms with
plain PDS reads (`roomsFor(handleOrDid)` → `com.atproto.repo.listRecords`,
skipping expired or malformed listings). The listing schema is already
validated end-to-end (`AtmosphereRoomListing`): application, protocol
version, `transport: 'webrtc'`, `state: 'open'`, host DID, name ≤ 100
chars, capacity, 32-byte key, short expiry.

What the prior art's trust rules add — keep all three:

1. **Stream events are hints, never truth.** "Watch events are hints;
   callers must retrieve records from their resolved PDS before
   trusting keys or offers" (`room_models.dart`, `RoomRepository`);
   the Jetstream loop is labeled "Cheap filtering only. Never trust
   the stream's keys/ciphertext" (`room_repository.dart`). Records are
   fetched from the DID's resolved PDS over HTTPS, never from a URL
   carried in an event.
2. **Listings expire fast** (§3) — a directory that serves a stale
   listing is serving a dead link; the 10/15-minute expiry bounds how
   wrong it can be.
3. **Listings carry no path in.** An `at://` listing names the host and
   room key; joining still requires the host to answer a sealed
   signal, so a listing can never admit anyone by itself.

**What remains to build for the node tiers** — community-hosted and
hosted nodes are not AT accounts, so they publish listings through a
small endpoint set instead, mirroring the same schema:

- Node side (opt-in flag in `node.json`): publish/refresh listings to
  chosen directories; `DELETE` unpublishes (unlist). A listing derives
  from data the node already has (`StoredRoom`, `node_store.dart`) +
  the same display fields (game, name, player count, join policy, host
  tier label, §2). A node with its own DID may also publish straight
  to the AT-record feed, unifying both halves.
- Directory side: a tiny service speaking the rooms-API conventions —
  cursor pagination, the shared error table shape
  (`docs/control_plane_api.md`) — with two reads: `GET /listings`
  (filtered, paginated) and `GET /listings/:roomId` (checkpoint hint +
  current host, §3). For AT-record rooms this service is optional: the
  firehose already is one.
- The spec is a short Markdown document like this one, shared by both
  feed shapes.

**Abuse, addressed up front:**

- **Rate limits** — the node already throttles per IP
  (`packages/livefire_server/lib/src/listener_gates.dart`); the host side of
  the AT feed already caps signaling work in software: at most
  `capacity × 2` concurrent handshakes and `capacity × 4` attempts per
  minute, with a 256-entry seen-set to drop replays
  (`atmosphere_rooms.dart`, `_onSignal`). Directories need the same on
  publish and read.
- **Signed listings** — AT-record listings are signed repo writes by
  construction (DID-keyed, CID-verified on read); node listings are
  signed by the host's API key. Directories drop listings whose
  signature, host or freshness check fails.
- **Unlist** — first-class: host unpublish (the atmosphere host deletes
  its room record on close, and expiry bounds the residue even when
  the delete fails — `_delete`: "Bounded expiry remains authoritative
  offline"), directory delist, and rooms that go private vanish from
  feeds. Listings never contain join tokens; a listing only ever
  carries the *knock* path (§3).

**Estimate: small-medium.** For player-hosted rooms the feed is free
(Jetstream + PDS reads, both existing). The build is the node-side
publish endpoints, the directory reference service, and one boring
spec; the unglamorous part is agreeing on the shared listing schema.

## 6. Moderation across hosts

The hard problem, honestly: with no central server there is no central
ban hammer. What the platform already gives us is a **portable account
ID** — sign-in binds bans, moderation eligibility and resume to the DID
(`docs/identity.md`), so a banned account is refused at the join
handshake on every future DID token, and that DID means the same person
on any host. The prior art carried the same identity into the WebRTC
tier: peers attach with `runTransport(…, identity: <DID>)` and guests
may not join their own host's room with the hosting account
(`atmosphere_rooms.dart`) — so a ban list keyed on DIDs works uniformly
across node-hosted and player-hosted rooms, with no new identity
machinery.

**Portable (per game, opt-in):** a **signed ban list** — the game
maintainer (or a tournament organizer) publishes `{did, reason,
expiresAt, signedBy}` entries; community hosts opt in to a list per
game; enforcement stays at each host's join handshake, where DID checks
already happen (`rooms_listener.dart`). Sharing is pull-based like the
directory — no host is forced to honor a list; sovereignty is explicit.

**Host-local (stays put):** guest kicks and mutes, room locks, per-IP
throttling, and anything about a specific room's vibe. These are the
room leader's tools today — bans and locks are enforced by the hub
(`packages/livefire/lib/src/room_hub.dart`, ban check on the peer's
verified identity at join) and the mute list is the client's
(`packages/livefire/lib/src/social_client.dart`) — and they do not
travel: a guest has no portable identity to ban.

**If hosts want a thin shared service:** a ban-list mirror — subscribe
to lists per game, serve them signed, cache hard. It needs no player
data, no chat, no telemetry: just DIDs and reasons. **If we build it, an
appeal path must exist or we should not build it** — a shared ban list
without appeals is a false-positive machine. Cost: a small service plus
the key ceremony for list signers.

## 7. Match events as public records

The mechanism, plainly: any record written to an atproto account flows
to the public feed automatically, and subscribers filter by record type.
A game controls exactly which record types it publishes by using its own
namespace (e.g. `com.yourgame.achievement`); nothing else it does is
public. This is the same plumbing the directory (§5) and the room
listings ride on — records in, feed out — which is why match events are
cheap once the write side exists.

**Two publishing models:**

- **Player-repo records.** Achievements and milestones attributed to the
  player, written to the player's own account. The record lives on the
  player's storage quota, travels with their account, and is deletable
  by them. Requires write permission at sign-in (below).
- **Server-repo records.** Match-level events published from the node's
  own service account — no player permission needed, because nothing is
  written anywhere near the player. Fits match results and tournament
  outcomes; the node's account carries them.

**Granularity rule: publish milestones, not telemetry.** Achievements
yes; per-kill no — per-event records would burn rate limits, spam
storage and drown the feed. Match summaries batch the stats into one
record instead. Exceptional single events (the match-winning kill) may
be individual, sparingly.

**Guardrails:**

- **Opt-in per player per game**, default off. For ranked and kids'
  games, keep it off entirely: public records are a harassment and
  integrity surface in competitive settings (see limits below).
- **Rate limiting even on milestones** — a cap on events per match, so
  a buggy or malicious client cannot flood a player's repo.
- **Deletion is first-class.** The player deletes the record; the delete
  is itself an event on the feed; and the game must respect removal —
  a leaderboard built on public records has to drop deleted entries,
  not cache them forever.

**Jetstream filtering:** subscribers pass the record collections they
want and get exactly those (`wantedCollections`, the same parameter the
prior art's signaling subscription uses — `room_repository.dart`). A
third party can build a leaderboard or highlight feed for any game
without the developer's involvement, because the records are public and
the feed is open.

**Honest limits, stated now:**

- Write access to the player's repo is **not** part of sign-in today;
  the first slice (§8) adds it behind node config, off by default, and
  only a node that enables it even asks.
- Public records are a harassment/integrity surface for competitive
  modes — that is why ranked games default off.
- The player's PDS storage quota and the network's rate limits cap
  volume; milestones fit, bulk telemetry does not.
- Large replays do **not** fit. The record pattern is a pointer: the
  event carries ids and small stats; big artifacts live elsewhere and
  are referenced.

## 8. What we build, in order

| # | Piece | Size | Why |
| --- | --- | --- | --- |
| a | `transport_webrtc` package + signaling | **medium-large** | Adapters exist and fit (see below); the open question is signaling, not WebRTC |
| b | Room links + token-claim seam | **small** | The seam exists (`validateJoin`, creator-token precedent); it is widening, not new plumbing |
| c | Checkpoints | **medium** | New `restore()` interface + per-template serialization (§4) |
| d | Directory protocol | **small-medium** | Player-hosted rooms get the feed free (Jetstream + PDS reads, §5); the build is node-side publish + a reference directory |
| e | TURN broker | **small code, real cost** | The client contract exists (`ice_credentials.dart`); the broker service itself is unwritten, and hosting it is a bandwidth bill (§9) |
| f | Match events write path | **started** | First slice shipped behind config (off by default): repo-write scope at sign-in + `publishMatchEvent` (§7); the service-account path is stubbed, the feed side is future |

**The WebRTC tier, re-estimated after reading the adapters.** The
original estimate was "large" on the assumption of a port to an alien
API. The code says otherwise: the adapters were built against this
repository's own `protocol`/`client` interfaces (§0), which shrinks the
work to three real items:

1. **Adapters — small, mostly copy.** `rtc_peer.dart` (332 lines,
   peer + connection), `peer_messages.dart` (69 lines, framing) and
   `state_channel_init.dart` (18 lines) move into a rooms_sdk package
   nearly as-is, with tests already existing in the atmosphere packages
   (`peer_messages_test.dart`, `state_channel_init_test.dart`,
   `reuse_test.dart`). One real decision: they sit on
   `flutter_webrtc`, a Flutter plugin — so the WebRTC tier is
   client-side (Flutter apps), which is exactly where player hosting
   needs it; the node keeps WebSockets.
2. **Signaling — the actual fork in the road.** Two options, both
   proven by the same code:
   - *AT-record signaling* (the open, vendorless one): offers/answers
     are sealed records, the firehose carries hints
     (`atmosphere_rooms.dart`, `room_repository.dart`, `room_crypto.dart`
     — ports as-is). The cost is a `RoomRepository` for this stack:
     `packages/livefire` (atproto entry) deliberately dropped repository writes
     when it was extracted (§0), so repo-write scope must be re-added
     and re-audited. Call this half of the fork **medium**.
   - *Node-API signaling*: offers/answers ride the rooms HTTP API of
     any node (community or hosted), no AT records needed. Smaller
     (**small**), but it ties player-hosted rooms to someone running a
     node — the vendorless story weakens.

   Recommendation: ship node-API signaling first (it unblocks the tier),
   keep the AT-record path as the open upgrade; the `RoomPeer` seam
   (`room_peer.dart`: `offer`/`answer`/`acceptAnswer`) keeps both
   behind one interface.
3. **Host orchestration — medium, and it's a diet, not a rewrite.**
   `AtmosphereRoomHost`/`AtmosphereRoomGuest` (603 lines) already
   handle three hosting shapes, capacity replies ("This room is
   full."), bounded cleanup and reconnect-with-fresh-keys. A rooms_sdk
   version keeps the state machine and swaps the record plumbing for
   whichever signaling lands.

Still genuinely new, unchanged from the first estimate: reconnect and
**resume across a transport swap** (the hub's 15 s grace must survive
the old channel dying while the new one opens — the prior art reconnects
with fresh signals but never had to move a live peer between transports
on a node), hub + authority running inside a client (browser worker and
desktop), and a conformance suite running the same room tests over
WebSocket, memory and WebRTC transports. **Medium-large overall**:
weeks, not months — the unknowns are gone; the seam count is not.

## 9. Risks and costs

- **TURN bandwidth is our bill at scale.** When NAT traversal fails,
  WebRTC falls back to relaying through TURN — the community's matches
  ride our bandwidth. Cloudflare's free tier covers small scale; a
  popular game does not. This is the one shared-infrastructure cost we
  cannot design away, only label (§8e). The prior art's honest client
  strings are the model: a 35 s connect timeout that ends with "This
  network may need a TURN relay" (`rtc_peer.dart`), and an access-code
  broker that separates playtest codes from the relay's real API secret
  (`ice_credentials.dart`).
- **Cheating in player-hosted rooms.** The host runs the authority; a
  modified client can lie with authority. Mitigation is honesty, not
  prevention: tier labels in the UI (§2b), no ranked play on
  player-hosted rooms. Do not oversell this tier.
- **Moderation without central control.** Portable DID bans (§6) work
  only where hosts opt in; a host that ignores lists is sovereign. Say
  so plainly in the docs rather than implying safety.
- **Signaling writes land on players' PDSs.** The AT-record path writes
  an offer and an answer record per join attempt to the participants'
  own repositories and polls for replies (1 s interval, 45 s deadline —
  `atmosphere_rooms.dart`). That is polite by design (records are
  deleted on completion; expiry bounds the residue), but PDS rate
  limits and firehose latency become join latency. The node-API
  signaling fork (§8a) exists partly to sidestep this.
- **One public firehose, one region.** The Jetstream default in the
  prior art is a single `us-east` endpoint (`room_models.dart`); a
  directory built on it inherits that dependency. Jetstream is
  replayable and cursor-resumable (`room_repository.dart`), which
  bounds the damage, but "open" must not quietly mean "one host we do
  not run".
- **WebRTC complexity — reduced, not gone.** The transport tier is now
  proven code against our own interfaces (§0), but browser
  differences, mobile background limits and NAT corner cases remain,
  and the `flutter_webrtc` dependency keeps this tier client-side;
  the node stays WebSocket-only by design. The conformance suite in
  §8a is the ongoing mitigation.
- **Marketing risk.** Players will see "share a link, play" — three
  hosting tiers, checkpoints and directories must stay invisible until
  they save the day. The docs keep promising only what §1 promises: a
  link that opens a room; moving a room is always an explicit choice
  (§3).

---

*Everything above is design for this repository. The shipped truth
today: one node image, join-token links, DID sign-in, chat and
moderation per room — plus, in the original game's packages, the
proven WebRTC transports, discovery and crypto this design cites. When
a section here becomes real here, it moves to the user-facing docs and
this document links to it.*
