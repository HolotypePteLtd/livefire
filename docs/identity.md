# Identity: Guests, Device Accounts & AT Protocol

Livefire supports three composable identity tiers. Start with zero-friction guests, add recoverable device accounts, or turn on Bluesky / AT Protocol sign-in — all using the same room protocol.

---

## Identity tiers at a glance

| Tier | How a player joins | Verified DID? | What it unlocks |
| :--- | :--- | :--- | :--- |
| **1. Guest token** (`guest`) | One-time `jt_` token from `POST /v1/rooms` or `…/tokens` | No | Instant play; no account required |
| **2. Device account** (`/ident/*`) | Client-generated ES256 keypair + PDS guest account | Yes (`did:…`) | Zero-signup persistent DID, session recovery, DID-bound bans |
| **3. AT Protocol OAuth** (`atproto`) | Bluesky / PDS sign-in via `/auth/start` | Yes (`did:…`) | Portable identity, prefetched avatar/displayName, cross-device resume, `/panel` admin access |

---

## AT Protocol sign-in (`/auth/*`)

The Livefire node acts as a confidential OAuth client (`private_key_jwt` with ES256 + PKCE + DPoP). Completion uses **polling** (`/auth/result?flow=…`) so the exact same flow works on web popups and desktop browsers.

```text
  Client / Game                     Livefire Node                         AT Protocol (PDS / AS)
  ─────────────                     ─────────────                         ──────────────────────
        │ 1. GET /auth/start              │                                          │
        │    ?handle&room[&creator=true   │── resolveHandle → DID doc → PDS ────────►│
        │     &creatorToken=ct_…]         │── AS metadata + PAR (PKCE/DPoP/JWT) ────►│
        │◄── {authorizationUrl, flow} ────┤                                          │
        │                                 │                                          │
        │ 2. Open authorizationUrl in browser → user approves ──────────────────────►│
        │                                 │                                          │
        │                                 │◄── GET /auth/callback?code&state&iss ────┤
        │                                 │── token exchange → verified sub (DID) ──►│
        │                                 │── mint DID-bound jt_ join token          │
        │ 3. Poll GET /auth/result?flow=… │                                          │
        │◄── {joinToken, did, url, …} ────┤                                          │
        │                                 │                                          │
        │ 4. WebSocket /play/<roomKey>?token=<joinToken> ───────────────────────────►│
```

### What a verified DID unlocks in rooms
- **DID-bound bans:** Bans apply to the player's account ID for the room's lifetime, across handle changes and reconnects.
- **Identity-bound resume:** A resume token bound to a DID cannot be used by a guest or another DID (`Session identity changed`).
- **Creator leadership:** Claiming `creator=true` on `/auth/start` requires presenting the room's `creatorToken` (`&creatorToken=ct_…`), preventing unauthorized players from hijacking leadership.
- **Portable profiles:** On first join, the node fetches `app.bsky.actor.getProfile` in the background (never blocking join), caches `displayName`, `avatar`, and `handle` in SQLite (`did_profiles`, 24 h TTL), and broadcasts updates via `members[].profile`.

### Node configuration

Generate the node's private ES256 key once:

```sh
cd apps/livefire_node
dart run tool/gen_client_jwks.dart /etc/rooms/oauth-client-jwks.json
```

Enable the provider in `node.json`:

```json
{
  "publicBaseUrl": "https://rooms.example.com",
  "auth": {
    "providers": ["guest", "atproto"],
    "atproto": {
      "clientName": "My Game Rooms",
      "entrywayUrl": "https://bsky.social",
      "plcDirectoryUrl": "https://plc.directory",
      "jwksPath": "/etc/rooms/oauth-client-jwks.json"
    }
  }
}
```

- `/oauth/client.json` serves the OAuth client metadata document (its URL is the `client_id`).
- `/oauth/jwks.json` serves only the public half of `jwksPath`.
- Production authorization servers require `https://` for `publicBaseUrl`.

---

## Guest identity ladder (`/ident/*`)

For games that want persistent player IDs with **zero signup screen**:
- `node.json` `ident` block (all of `/ident/*` 404s without it):
  `{pdsUrl, serviceKey?, handleDomain?, nonceTtlSeconds?,
  sessionTtlSeconds?}`. `pdsUrl` points at the PDS configured for the node;
  `serviceKey` is the **PDS admin password** (`PDS_ADMIN_PASSWORD`).
  Guest creation is the admin path a stock reference PDS supports
  (live-confirmed: `{handle}`-only createAccount is refused with
  `InvalidInviteCode`, and no service-level creation mode exists):
  1. `POST /xrpc/com.atproto.server.createInviteCode` — basic auth
     `admin:<serviceKey>`, body `{"useCount": 1}`;
  2. `POST /xrpc/com.atproto.server.createAccount` with
     `{handle, password, email, inviteCode}` — the node generates the
     password (24+ unguessable chars, never shown to the player) and a
     deterministic never-deliverable e-mail
     (`<handle-local-part>@guest.openfire.invalid`, required by the
     reference PDS; `.invalid` can never resolve, so it can never
     reach a real mailbox).
- Guest credentials persist per DID — `{did, handle, password,
  refresh_token}` in `guest_credentials` (SQLite) / Postgres RPC
  `panel_upsert_guest_credential` (`supabase/migrations/0003`, the
  refresh token added in `0010`) — so the node can re-issue the guest
  its own PDS token (`GuestTokenIssuer`, below) and, for the shared
  world, write records into the guest's repo (`createSession` as the
  guest). Both columns hold **AES-256-GCM ciphertext** under the
  credential encryption key (see
  [Credential custody](#credential-custody-guest-pds-passwords-at-rest)
  below); a database dump alone yields nothing usable.
- `POST /ident/device-account` `{rotationPubJwk, handle?, room?,
  nonce?, assertion?}` — **recovery before mint**.
  The key is looked up by hash
  (`panel_did_for_recovery_key` / `recovery_keys.pubkey_hash`); a known
  key is answered `409 recovery_required` with `did` + `nonce`, and the
  client that signs the nonce (the `/ident/recover` assertion for that
  DID) and retries with `nonce` + `assertion` gets the SAME DID back —
  never a second account. A new key: validates the ES256 public JWK
  (incl. on-curve), creates the account (auto-handle
  `anon-<6>.<handleDomain>`, conflict retries), stores `{did,
  pubkeyHash, pubkeyJwk, guest, createdAt}` in the platform store —
  **both persistence modes** (`recovery_keys` in SQLite / Postgres RPC
  `panel_register_recovery_key`) — and mints a `gs_` guest session;
  with `room`, a DID-bearing join token + play URL too (and a `ps_`
  panel session when the DID is an admin).
- `GET /ident/nonce?did=…` — single-use challenge nonce (per-DID, TTL
  default 5 min, process memory).
- `POST /ident/recover` `{did, nonce, assertion, room?}` — verifies a
  compact ES256 JWS over `{iss, sub, nonce, iat}` against the stored
  JWK; the nonce is consumed by the attempt (pass or fail), so replays
  are refused; re-mints the session surface on success.
- **The guest's own PDS token.** Every success of the three routes
  carries `pdsUrl` + `accessJwt`: the PDS-issued access token for the
  guest's OWN repo, with which the browser writes its records itself
  (the node never signs as the player). `GuestTokenIssuer` re-issues it
  through the following sequence: `refreshSession` with
  the stored refresh JWT (rotated and re-stored) → `createSession` with
  the stored password → admin `updateAccountPassword` (basic
  `admin:<serviceKey>`) with a fresh password, then `createSession`.
  A refusal of the last available tier is logged and the response still
  carries the `gs_` session — the client keeps its records locally until
  the next successful re-issue.
- Client surface: `sdk/typescript/src/identity.ts` —
  `Livefire.deviceAccount.create/recover` (deprecated `Openfire`
  alias), the encrypted keystore (IndexedDB, passphrase-optional), and
  challenge signing. In Dart, `package:livefire/livefire.dart` ships
  the same flow as `Livefire.identity.ensureGuest()` /
  `recover()` / `playUrl(roomKey)` / `proof()` with pluggable keystore
  adapters — the canonical implementation that games
  depend on rather than forking. `GuestPlayerSession` carries
  `pdsUrl`/`pdsAccessJwt` (`canWritePds`); `ensureGuest` answers a
  `recovery_required` challenge on create by itself (a store that lost
  the DID but kept the key gets its account back); and
  `GuestPlayerSession.fromLinkedGuest` reads the OAuth-resumed linked
  guest, PDS token included.

```text
  Day 0 (first launch)
    Client generates ES256 keypair locally (private key never leaves device)
      ──► POST /ident/device-account { rotationPubJwk, room? }
      ◄── { did, handle: "anon-xxxxxx.<domain>", session: "gs_…", joinToken?,
             pdsUrl, accessJwt }        ← the guest's OWN repo token

  Recovery (new device or cleared storage)
    Client ──► GET  /ident/nonce?did=…            ──► { nonce }
    Client ──► POST /ident/recover { did, nonce, assertion (ES256 JWS), room? }
           ◄── fresh gs_ session (and ps_ session if DID is a panel admin),
               pdsUrl, accessJwt (refreshSession → password → admin reset)

  A key the node knows, posted to /ident/device-account without its DID
    Client ──► POST /ident/device-account { rotationPubJwk }
           ◄── 409 { error: recovery_required, did, nonce }
    Client ──► POST /ident/device-account { rotationPubJwk, nonce, assertion }
           ◄── 200 { the SAME did, session, pdsUrl, accessJwt }   (no mint)
```

**The same ladder gives a developer a publishing identity.** A guest device
account is a real AT Protocol account on the PDS configured for the node, and every `gs_`
session comes with the account's own PDS access token — so a game developer
with no account publishes their game's catalog record to their own repository
with the SDK's `HubPublisher` (`docs/games_hub.md`): the device key is the
identity, recovery before mint keeps one DID per browser, and the hub indexes
what the repositories hold. Nothing new in the ladder; one more rung reached
from it.

### Configuration (`node.json`)

```json
{
  "ident": {
    "pdsUrl": "https://pds.example.com",
    "serviceKey": "your-pds-admin-password",
    "handleDomain": "play.example.com",
    "nonceTtlSeconds": 300,
    "sessionTtlSeconds": 2592000,
    "linkBlueskyGuests": false
  }
}
```

- The node creates accounts on your stock AT Protocol PDS via `com.atproto.server.createInviteCode` (Basic auth `admin:<serviceKey>`) + `com.atproto.server.createAccount`.
- Recovery public keys (`recovery_keys`) and generated guest credentials (`guest_credentials`) persist in both SQLite and Supabase Postgres modes (`supabase/migrations/0002` & `0003`).
- In TypeScript, use `Livefire.deviceAccount.create()` / `Livefire.deviceAccount.recover()` from `sdk/typescript/src/identity.ts` (includes encrypted IndexedDB keystore).

> **Trust note:** Recovery keys are **app-level**. The Livefire Server Admin holds the PDS-level rotation key and generated guest app password, so v1 guarantees recovery from client session loss — not protection against a malicious Livefire Server Admin.

---

## Credential custody (guest PDS passwords at rest)

The node keeps each guest's generated PDS app password so it can write
records into the guest's repo. The custody model, as of the phase-2
hardening:

- **Encryption at rest.** Every stored password is AES-256-GCM
  ciphertext (`v1.<nonce>.<ciphertext+tag>`), with the guest DID as the
  AEAD additional data — a row swapped between accounts fails to
  decrypt. The database (SQLite or Supabase Postgres) never holds a
  usable password.
- **The credential encryption key lives outside the database.**
  `LIVEFIRE_CREDENTIALS_KEY` in the node's environment must be exactly
  32 bytes of base64 (`openssl rand -base64 32`; base64url accepted).
  **Fail closed:** with the `ident` block enabled and the key missing
  or invalid, the node refuses to start — it will not persist
  plaintext. Store the key in the deployment's secret manager, not in
  the database, the config file, or the repo.
- **Rotation** (`GuestCredentialRotator`, exposed as the internal admin
  operation `POST /panel/api/ident/rotate-credential` with a panel
  admin session, audit-logged, and as an SDK method): reads + decrypts
  the stored credential, sessions as the guest, calls the PDS's
  `updatePassword` with a fresh generated password, and re-stores it
  encrypted. The player's DID, records and recovery key are untouched;
  the old password dies at the PDS the moment the update lands.
  Rotations of the same DID serialize in-process. Use it after a
  suspected leak, or to recover rows from before encryption existed
  (a plaintext row reads back as `credential_locked`).
- **Trust model (unchanged from v1, now explicit).** The Livefire Server Admin holds the PDS-level key, which outranks the
  client-held recovery key at the PDS layer. The admin can sign in as any
  guest on their own node. What the
  encryption buys is blast-radius control over *stolen database
  artifacts*, not protection from the keyholder.
- **Still open** (explicitly deferred): credential encryption key rotation with bulk
  re-encryption, per-app keystore scoping for client keys, and
  retry-safe provisioning for the create-account partial-failure
  window.

## Signing in with Bluesky (identity linking, option 1 — the auth shortcut)

Livefire Server Admins can let players turn their Bluesky account into a shortcut
back into their guest identity: a mapping between a **verified
bluesky DID** (the node's own OAuth flow verified it) and a **guest
DID**. With `ident.linkBlueskyGuests: true`:

- **Linking, in-session with the device key** — `POST /ident/link`
  `{guestDid, nonce, assertion}` with the `ps_` session of a completed
  OAuth **panel** sign-in. The nonce + ES256 assertion is exactly the
  `/ident/recover` proof, so BOTH sides consented: the bluesky identity
  (OAuth session) and the guest (recovery key in this browser).
- **Linking, new-browser relink** — `POST /ident/link` `{guestDid}`
  with only the `ps_` session. Allowed only when that bluesky DID is
  *already linked* (the OAuth identity owns its link row and may
  re-point it at the guest created in the new browser), and never onto
  a guest actively linked elsewhere (`409 guest_linked_elsewhere`).
  **Trust trade-off the Livefire Server Admin accepts by enabling this:** the holder
  of the Bluesky account outranks the device key for the link row.
  First-time links always require the device-key proof.
- **Resume.** After a successful OAuth panel sign-in, a linked bluesky
  DID also receives a freshly minted `gs_` session for the linked guest
  DID (merged into the sign-in result). Walls, world plots and records
  are unchanged — the guest DID *is* the account. `GET /ident/link`
  shows the signed-in bluesky DID its current link.
- **Records are never migrated or deleted.** Re-pointing retires the
  old row (`retired_at`) and inserts a new one; the `identity_links`
  history is permanent, leaving the door open for a later
  record-migration phase.

Storage: `identity_links` in SQLite and Postgres
(`supabase/migrations/0008`, service-role-only RPCs); active-row
uniqueness (one active link per bluesky DID, one per guest DID) is
enforced by partial unique indexes in both stores.

---

## Package boundaries

| Package | Responsibility |
| :--- | :--- |
| `packages/livefire` (atproto entry) | Client-side desktop loopback OAuth (`AtprotoAccountManager`) and `NodeAuthClient` (no `dart:io` in `NodeAuthClient`); the player barrel adds the guest identity facade (`LivefireIdentity`). |
| `packages/livefire_server` | Server-side `AtprotoAuthProvider`, `NodeAtprotoResolver`, `ConfidentialClient`, `ProfileService`, `GuestIdentityApi` with credential custody, identity links, and `MatchEventPublisher` (behind `package:livefire_server/match_events.dart`). |
| `packages/livefire` (engine + player barrels) | Zero AT Protocol dependencies — identity flows purely as an opaque adapter-verified string and optional roster profile map. |

The old names (`atproto_identity`/`rooms_atproto`, `server_sdk`, `protocol`, `client`) are deprecated re-export shims for these.
