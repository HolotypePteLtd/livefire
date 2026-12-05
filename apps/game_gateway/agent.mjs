// These URLs describe the platform transport. The build supplies the creative contract.

export function agentResources(
  base,
  action,
  route,
  publisher,
  method,
  platform = "https://publish.example.com",
) {
  const client = base + "agent/oauth-client.json";
  const guide =
    base +
    "files/" +
    action.instructions.split("/").map(encodeURIComponent).join("/");
  const metadata = route.endsWith(".json");
  const body = metadata
    ? JSON.stringify({
        client_id: client,
        client_name: action.label + " · " + publisher,
        client_uri: base,
        application_type: "web",
        redirect_uris: [new URL("/api/agent-auth/callback", base).href],
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: "none",
        dpop_bound_access_tokens: true,
        scope: [
          "atproto",
          "repo:" + action.collection + "?action=create",
          ...action.blobTypes.map((t) => "blob:" + t),
        ].join(" "),
      })
    : [
        action.label,
        "Published by " + publisher,
        "",
        "Read the game developer’s design instructions at " + guide,
        "Prepare the record and files in your workspace, then follow the Livefire publishing instructions at " +
          platform +
          "/agents/publish/instructions.txt",
        "Use this release’s OAuth client URL: " + client,
        "The record collection is " +
          action.collection +
          ". Return the published URI and CID to the player.",
      ].join("\n");
  return new Response(method === "HEAD" ? null : body, {
    headers: {
      "Content-Type": metadata
        ? "application/json"
        : "text/plain; charset=utf-8",
      "Access-Control-Allow-Origin": "*",
      "Cache-Control": "no-store",
      "X-Content-Type-Options": "nosniff",
    },
  });
}
