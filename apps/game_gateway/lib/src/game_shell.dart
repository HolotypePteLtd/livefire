import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

const _escape = HtmlEscape(
  HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true),
);

String _html(Object? value) => _escape.convert(value?.toString() ?? '');

web.Response gameShell(HostJson settings) {
  final agent = hostObject(settings['agent']);
  final worker = settings['worker'], guest = settings['allowGuest'] == true;
  final collections = (settings['collections'] as List?) ?? const [];
  final attributes = {
    for (final name in ['entry', 'assets', 'worker', 'scope'])
      name: settings[name],
    'agent': agent?['url'],
    'room-worker': settings['roomWorker'] == true ? '1' : '',
    'match-url': settings['matchUrl'],
    'identity-origin': guest ? settings['identityOrigin'] : null,
  };
  final data = attributes.entries
      .map((entry) => ' data-${entry.key}="${_html(entry.value)}"')
      .join();
  const signIn =
      '<form><label>AT Protocol handle <input name="handle" required autocomplete="username"></label><button>Sign in</button></form>';
  const bindingForm =
      '<form><label>Binding name <input name="binding" list="worker-bindings" required><datalist id="worker-bindings"></datalist></label>'
      '<label>Provider profile <input name="profile" list="worker-profiles" required><datalist id="worker-profiles"></datalist></label>'
      '<label>API key <input name="secret" type="password" autocomplete="off"></label>'
      '<label><input name="allApproved" type="checkbox"> Apply rotation or removal to previously approved releases in this environment</label>'
      '<p>Provider charges go to the account that owns the API key.</p><button>Save binding</button></form>';
  final content = [
    '<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">'
        '<title>Play · Livefire</title><style>body{margin:0;background:#141713;color:white}iframe{position:fixed;inset:0;width:100%;height:100%;border:0}output{position:relative}</style>'
        '<script src="/player.js" defer></script></head><body><main$data>',
    if (agent != null)
      '<details style="position:fixed;z-index:1;right:0;bottom:0;background:#fff;color:#222;padding:.5rem"><summary>${_html(agent['label'])}</summary>'
          '<label>Paste into your agent<textarea readonly></textarea></label><button type="button">Copy instructions</button><output role="status"></output></details>',
    if (worker != null) ...[
      '<details id="worker-account" style="position:fixed;z-index:2;left:0;bottom:0;background:white;color:#222;padding:.5rem"><summary>Player account</summary>$signIn',
      if (guest) '<button type="button" data-guest>Play as guest</button>',
      '<button type="button" data-logout hidden>Sign out</button><output role="status"></output><details data-bindings hidden><summary>Worker credentials</summary>',
      if (settings['previewProduction'] == true)
        '<label>Environment <select data-environment><option value="preview">Preview</option><option value="production">Production</option></select></label>',
      if (settings['canRetain'] == true)
        '<p>Keep a verified copy so active and paused matches can reopen after an update or unpublish. Closed matches share a 30-day replay window after the last match closes.</p>'
            '<button type="button" data-retain>Retain production release</button>',
      if (collections.isNotEmpty)
        '<p>Public collections for this release: ${collections.map(_html).join(', ')}</p>'
            '<button type="button" data-revoke-writes>Revoke collection grants</button>',
      if (settings['hasRules'] == true || collections.isNotEmpty)
        '<button type="button" data-referee>Approve game repository access</button>',
      '$bindingForm</details></details>',
    ],
    '<iframe title="Game" allow="cross-origin-isolated; fullscreen; autoplay; gamepad" sandbox="allow-scripts allow-pointer-lock allow-downloads"></iframe>'
        '<output></output></main></body></html>',
  ];
  return web.Response(
    settings['requestMethod'] == 'HEAD' ? null : content.join().toJS,
    responseOptions(200, {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store',
      'Referrer-Policy': 'no-referrer',
      'X-Content-Type-Options': 'nosniff',
      'Cross-Origin-Opener-Policy': 'same-origin',
      'Cross-Origin-Embedder-Policy': 'require-corp',
      'Content-Security-Policy':
          "object-src 'none'; frame-ancestors 'none'; form-action 'none'",
      'Permissions-Policy': 'cross-origin-isolated=*',
    }),
  );
}
