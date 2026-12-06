---
title: Glossary
description: The terms Livefire uses for people, publishing, game hosting, and AT Protocol.
---

## People and permissions

| Term | Meaning |
| --- | --- |
| **Player** | Someone playing a game. A game can accept a signed-in player or offer guest access. |
| **Game developer** | Someone who makes a game or integrates Livefire features. |
| **Game publisher** | The person or team that controls the AT Protocol account that owns a game's listing. The listing lives under that account's DID. |
| **Livefire Server Admin** | The person who runs a Livefire installation. They configure services, manage infrastructure credentials and backups, and deploy updates. |
| **Panel Admin** | An account authorized to use a Livefire Node's Developer Panel at `/panel` to manage API keys and other settings exposed there. |

## Publishing and playing

| Term | Meaning |
| --- | --- |
| **Build** | The files that make up a version of a browser game, including its HTML entry page, code, and assets. |
| **Publishing page** | The Livefire page at [`/publish/`](/publish/) where a game publisher signs in, uploads a build or enters an existing game link, and manages game listings. The Livefire CLI also supports publishing. |
| **Game listing** | The public entry with the game's name, description, and play destination. The AT Protocol record for it is called a catalog record. |
| **Game release** | A specific uploaded build. The release record pins the browser code, asset references, and any worker module and policy. |
| **Game directory** | The [browse page](/) where players find published listings. |
| **Play link** | The stable URL players share for a hosted game. It opens the release currently selected in the listing. A listing for a game hosted elsewhere uses its existing link. |
| **Preview link** | A URL that opens a specific uploaded release so the publisher can try it before updating the public listing. |

## Hosting and multiplayer

| Term | Meaning |
| --- | --- |
| **Livefire installation** | A deployment of Livefire services. Livefire runs the hosted installation. A Livefire Server Admin can also run a self-hosted installation. |
| **Livefire Node** | The server that provides SDK rooms over WebSockets and exposes room management and player identity APIs. |
| **Game Gateway** | The web service that serves uploaded games, verifies release files against their content IDs, and connects browser games to hosted services. |
| **Worker Runtime** | The Livefire service that executes published WebAssembly (Wasm) modules. It has a separate endpoint for realtime rooms, called the **realtime executor** in deployment settings. |
| **Worker** | A Wasm module included in a game release. A game can ask Livefire to run one of the module's declared operations. |
| **Room worker** | A worker that Livefire runs as an authoritative simulation for a multiplayer room. It receives player inputs and emits snapshots while the room is active. |
| **Livefire SDK** | Libraries and a protocol for adding multiplayer, chat, and player accounts to a game. |
| **Game API key** | A secret a game backend uses to create and manage SDK rooms on a Livefire Node. |
| **Join token** | A short-lived, single-use credential that allows one player to enter a specific SDK room. |
| **Room** | A multiplayer session. Livefire supports SDK rooms on the Livefire Node, shared-state rooms through the Game Gateway, and realtime rooms backed by room workers. |

See how the services connect in the [detailed guide](/docs/detailed-guide/#how-the-services-fit-together).

## AT Protocol

| Term | Meaning |
| --- | --- |
| **DID** | A stable account identifier such as `did:plc:…`. The account's human-readable handle can change. |
| **PDS** | A Personal Data Server. It hosts an account's AT Protocol repository and the binary files associated with it. |
| **Record** | A structured item in an account's repository, such as a game listing or release. |
| **Lexicon** | A schema that describes the allowed fields in a record or the interface of an AT Protocol API. |
| **Blob** | A binary file on a PDS, such as an image, audio file, or Wasm module. |
| **AT URI** | The address of a record in an AT Protocol repository. |
| **CID** | A content identifier that verifies the exact contents of a record or blob. A record reference can pair its AT URI with a CID to pin a specific version. |
