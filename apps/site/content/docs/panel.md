---
title: Developer panel
description: The node's built-in dashboard at /panel — sign in with Bluesky, manage API keys, and watch rooms.
---

The Developer Panel at **`/panel`** is for Panel Admins managing a Livefire Node. Use it to issue game API keys and inspect SDK rooms. To upload a browser game to Livefire, use the [publishing page](/publish/).

On the hosted node it is
[play.holotype.com.sg/panel](https://play.holotype.com.sg/panel); on
your own node it is `https://<your-domain>/panel`.

## Sign in with Bluesky

The panel uses the same "sign in with Bluesky" the rooms use. You sign
in with your own account; the node verifies it over AT Protocol OAuth
and gives the panel a 12-hour session. Nothing to install, no
passwords.

An account authorized to use the panel is a **Panel Admin**. The
[Livefire Server Admin](/docs/glossary/#people-and-permissions)
sets the list of Panel Admin DIDs in `node.json` (`adminDids`).

- Not an admin? You can sign in, but the panel says *not authorized* —
  ask the Livefire Server Admin to add your DID to `adminDids`.
- No admins at all? The panel shows *disabled*.
- Guests never see the panel, and API keys are never panel
  credentials: it is a human surface only.

## API keys: created, shown once, hashed

[Try a game API key locally](/docs/sample-installation/#make-a-room-api-request-with-a-game-api-key) to see the request a game backend sends and the join token a player receives.

The keys page lists every key — its prefix, label, creation
date, and how much work it has done — and creates new ones:

- **Create**: give it a label, get a full key (`sk_…`). It is shown
  **exactly once**; only a SHA-256 hash is stored, so nobody — not
  even a Livefire Server Admin — can show it again. Copy it straight into your
  game backend's environment.
- **Revoke**: dead immediately. Rooms stay up; new API calls get
  `401`.
- **Counters**: rooms created and join tokens minted per key, so you
  can see which game did what.

Keys that live in `node.json` (`apiKeys`) are **bootstrap** keys. They
show with a badge and cannot be revoked from the panel — removing one
is a config edit and a restart, on purpose: the panel can never lock
the Livefire Server Admin out of their own node.

## Rooms at a glance

The rooms page is read-only: every room on the node with its template,
status, peer count and age. For anything else — creating rooms,
minting join tokens — use the API; that part is two lines with the
[TypeScript SDK](/docs/multiplayer-server/#the-hosted-node-preview-rooms-without-a-server):

```ts
const lf = Livefire.admin(API_KEY);
const room = await lf.createRoom({ template: 'relay', capacity: 16 });
```

## Running it on your own node

Nothing to deploy — the panel is part of the node binary. Two config
lines in `node.json`:

```json
{
  "adminDids": ["did:plc:your-did-here"],
  "auth": {
    "providers": ["guest", "atproto"],
    "atproto": {
      "clientName": "your game name",
      "entrywayUrl": "https://bsky.social",
      "plcDirectoryUrl": "https://plc.directory",
      "jwksPath": "/etc/rooms/oauth-client-jwks.json"
    }
  }
}
```

Your DID is on your Bluesky profile page (`did:plc:…`). If sign-in was
already working for players, the panel works too — the JWKS file is
the same one. See [Player accounts](/docs/accounts/) for the auth
block and [Self-hosting](/docs/self-hosting/) for the full config
reference.

---
*The panel's own surface: `GET /panel` (page), `/panel/api/session`,
`/panel/api/auth/start` + `/panel/api/auth/result` (sign-in),
`/panel/api/keys` (list/create/revoke), `/panel/api/admins`
(list), `/panel/api/rooms`. Panel sessions are `ps_` HMAC tokens under
the node secret, 12 h, Bearer — never API keys.*
