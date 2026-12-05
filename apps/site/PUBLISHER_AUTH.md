# Publisher sign-in

AT Protocol publishing uses the public browser client metadata served at
`https://publish.example.com/publish/oauth-client.json`. External DIDs and game
record keys are indexed in the Pages project's D1 binding
`PUBLISHERS`. The public website reads hosted games from the node and checks
external listings against their authoritative repository when it displays them.
The combined website API is `/api/games`.

## Activate an additional sign-in method

Apply the publisher database migrations to the deployment’s database. The self-hosted site applies them on startup. Configure the provider secrets in the site’s deployment environment.
Keep the encryption key and database backups together in the operator's
recovery plan. Changing the key requires re-encrypting the hosted publisher
credentials first.

| Method | Configuration |
| --- | --- |
| All hosted logins | `PUBLISHER_KEY`, 32 random bytes encoded as base64 or base64url. Used to encrypt publisher keys at rest. |
| GitHub | Register a Livefire OAuth app with callback `https://publish.example.com/api/publisher/callback`. Set `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET`. |
| Google | Register a Web OAuth client with the same exact callback. Set `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET`. The consent screen needs the OpenID identity scope. |
| Email | Verify a sending domain with Resend. Set `RESEND_API_KEY` and `PUBLISHER_EMAIL_FROM` to a sender on that domain. The app emails an eight-digit, single-use code valid for ten minutes. |

Sign in on a fresh browser, choose a hosted handle or authorize an external
publisher, then verify that a second browser opens the same games. Add another
method from the signed-in account to link it. Provider identities use Google's
subject or GitHub's numeric ID. Matching email addresses do not merge accounts.

## Livefire asset account

The publisher’s PDS holds the build and code. Livefire keeps media blobs in
the installation’s configured asset account and writes a content-addressed assetSet
that names the publisher DID. The gateway verifies the set CID, publisher,
relative paths and blob digests. External clients can use the same upload API.

1. Compute a raw SHA-256 CID for each asset. Sort the file plan with the publisher's `assetPlan` helper. Its `assetPlanKey` hashes the UTF-8 JSON array containing the owner DID and sorted path, CID and size entries.
2. Generate a private random 32-byte token encoded as lowercase hex. Write an `sg.com.holotype.game.assetGrant` record with a fresh TID, `tokenHash` (hex SHA-256 of the token string), `planKey` and an ISO `expiresAt` one hour in the future.
3. Send `POST /api/asset-uploads` with `Authorization: Bearer <token>` and JSON `{did,rkey,files}`. Livefire verifies the public grant at the DID’s PDS and returns `{missing:[cid,...]}`. Delete the proof record with its previous CID. Use the same bearer token for the remaining calls.
4. Send each missing file as bytes to `PUT /api/asset-uploads/{cid}`, then `POST /api/asset-uploads/complete` to receive `{uri,cid}`. Both calls can be retried. Store this strong reference in the publisher's build record, preview and publish the catalog record normally. The repository OAuth session is used only with the publisher's own PDS.
5. The gateway serves a verified file inventory at `/b/{publisher}/{buildKey}/release.json` beside the preview. The ZIP export downloads through the same integrity checks as the player.

Each unique asset is anchored by a service-owned assetBlob record until the
operator retires it. Unpublishing a game withdraws its player link. The
account-wide quota is 256 MiB per publisher with a 4 GiB service ceiling,
including a minimum 16 KiB reservation per immutable record. Reusing bytes in
a later release reuses the reservation. A failed PDS write keeps the reservation for a retry of the same content. Upload sessions expire after an hour.

Set `ASSET_DID` to the pinned asset account and install its dedicated JWK as
the deployment secret `ASSET_SIGNING_KEY`. The service recovers short-lived
PDS credentials from the Livefire node. The operator provisioner
`node apps/site/scripts/provision-asset-account.mjs /private/path/recovery.jwk`
reuses that key on retries and prints the public DID. Back up the key securely
alongside the PDS and publisher database. Keep the service account reserved
for assets and the private key outside the checkout.
