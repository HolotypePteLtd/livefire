export function gameShell({
  entry,
  assets,
  agent,
  worker,
  roomWorker,
  scope,
  allowGuest,
  identityOrigin,
  matchUrl,
  previewProduction,
  hasRules,
  collections = [],
  canRetain,
  requestMethod,
}) {
  // entry comes only from path-validated manifest data and URL encoding.
  const safe = entry
    .replaceAll("&", "&amp;")
    .replaceAll('"', "&quot;")
    .replaceAll("<", "&lt;");
  const actionName = agent?.label.replace(
    /[&<>"']/g,
    (c) =>
      ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" })[
        c
      ],
  );
  const body =
    '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Play · Livefire</title><style>body{margin:0;background:#141713;color:white}iframe{position:fixed;inset:0;width:100%;height:100%;border:0}output{position:relative}</style><script src="/player.js" defer></script></head><body><main data-entry="' +
    safe +
    '" data-assets="' +
    assets +
    '" data-agent="' +
    (agent?.url || "") +
    '" data-worker="' +
    (worker || "") +
    '" data-room-worker="' +
    (roomWorker ? "1" : "") +
    '" data-match-url="' +
    (matchUrl || "") +
    '" data-identity-origin="' +
    (allowGuest ? identityOrigin || "" : "") +
    '" data-scope="' +
    (scope || "") +
    '">' +
    (agent
      ? '<details style="position:fixed;z-index:1;right:0;bottom:0;background:#fff;color:#222;padding:.5rem"><summary>' +
        actionName +
        '</summary><label>Paste into your agent<textarea readonly></textarea></label><button type="button">Copy instructions</button><output role="status"></output></details>'
      : "") +
    (worker
      ? '<details id="worker-account" style="position:fixed;z-index:2;left:0;bottom:0;background:white;color:#222;padding:.5rem"><summary>Player account</summary><form><label>AT Protocol handle <input name="handle" required autocomplete="username"></label><button>Sign in</button></form>' +
        (allowGuest
          ? '<button type="button" data-guest>Play as guest</button>'
          : "") +
        '<button type="button" data-logout hidden>Sign out</button><output role="status"></output><details data-bindings hidden><summary>Worker credentials</summary>' +
        (previewProduction
          ? '<label>Environment <select data-environment><option value="preview">Preview</option><option value="production">Production</option></select></label>'
          : "") +
        (canRetain
          ? '<p>Keep a verified copy so active and paused matches can reopen after an update or unpublish. Closed matches share a 30-day replay window after the last match closes.</p><button type="button" data-retain>Retain production release</button>'
          : "") +
        (collections.length
          ? "<p>Public collections for this release: " +
            collections.join(", ") +
            '</p><button type="button" data-revoke-writes>Revoke collection grants</button>'
          : "") +
        (hasRules || collections.length
          ? '<button type="button" data-referee>Approve game repository access</button>'
          : "") +
        '<form><label>Binding name <input name="binding" list="worker-bindings" required><datalist id="worker-bindings"></datalist></label><label>Provider profile <input name="profile" list="worker-profiles" required><datalist id="worker-profiles"></datalist></label><label>API key <input name="secret" type="password" autocomplete="off"></label><label><input name="allApproved" type="checkbox"> Apply rotation or removal to previously approved releases in this environment</label><p>Provider charges go to the account that owns the API key.</p><button>Save binding</button></form></details></details>'
      : "") +
    '<iframe title="Game" allow="cross-origin-isolated; fullscreen; autoplay; gamepad" sandbox="allow-scripts allow-pointer-lock allow-downloads"></iframe><output></output></main></body></html>';
  return new Response(requestMethod === "HEAD" ? null : body, {
    headers: {
      "Content-Type": "text/html; charset=utf-8",
      "Cache-Control": "no-store",
      "Referrer-Policy": "no-referrer",
      "X-Content-Type-Options": "nosniff",
      "Cross-Origin-Opener-Policy": "same-origin",
      "Cross-Origin-Embedder-Policy": "require-corp",
      "Content-Security-Policy":
        "object-src 'none'; frame-ancestors 'none'; form-action 'none'",
      "Permissions-Policy": "cross-origin-isolated=*",
    },
  });
}
