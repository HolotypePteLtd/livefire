import { BrowserOAuthClient } from "@atproto/oauth-client-browser";
let configuration;
function oauth() {
  return (configuration ??= (async () => {
    const response = await fetch(new URL("./oauth-client.json", import.meta.url), {
      redirect: "error",
    });
    if (!response.ok) throw Error("Publisher OAuth metadata is unavailable.");
    const metadata = await response.json();
    const scope = window.hub.publisherScope;
    if (metadata.scope !== scope)
      throw Error("The publisher OAuth permissions need to match the Livefire SDK.");
    return {
      scope,
      client: new BrowserOAuthClient({
        clientMetadata: metadata,
        handleResolver: LIVEFIRE_HANDLE_RESOLVER,
        responseMode: "query",
      }),
    };
  })());
}
export async function connect(handle, idea) {
  const { client, scope } = await oauth();
  return client.signInRedirect(handle.trim().replace(/^@/, ""), {
    scope,
    state: idea ? "idea" : "listing",
  });
}
export async function resume() {
  const { client, scope } = await oauth();
  const result = await client.init();
  if (!result) return null;
  const { session, state } = result;
  const info = await session.getTokenInfo();
  const permissions = new Set(info.scope.split(" "));
  if (!scope.split(" ").every((scope) => permissions.has(scope))) {
    await session.signOut();
    throw Error(
      "Livefire needs permission to write game listings, builds, uploads and asset permissions. Connect again to approve.",
    );
  }
  const identity = await client.identityResolver.resolve(session.did);
  const who = {
    did: session.did,
    handle: identity.handle === "handle.invalid" ? "" : identity.handle,
    pdsUrl: info.aud,
    canWritePds: true,
    external: true,
  };
  return {
    who,
    idea: state === "idea",
    signOut: () => session.signOut(),
    fetch: (path, options) => session.fetchHandler(path, options),
  };
}

globalThis.livefirePublisherOAuth = { connect, resume };
