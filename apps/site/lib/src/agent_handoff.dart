import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_publishing/livefire_publishing.dart' show hashSecret;
import 'package:web/web.dart' as web;

const _headers = {
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
  'X-Content-Type-Options': 'nosniff',
  'Content-Security-Policy':
      "default-src 'none'; frame-ancestors 'none'; base-uri 'none'",
};
final _state = RegExp(r'^[a-zA-Z0-9_-]{22,128}$');
final _token = RegExp(r'^Bearer ([0-9a-f]{64})$');

web.Response _reply(Object? value, int status) =>
    jsonResponse(value, status, _headers);
web.Response _page(String title, String text, int status) => web.Response(
  ('<!doctype html><html lang="en"><meta charset="utf-8">'
          '<meta name="viewport" content="width=device-width,initial-scale=1">'
          '<title>$title</title><main><h1>$title</h1><p>$text</p></main></html>')
      .toJS,
  responseOptions(status, {
    ..._headers,
    'Content-Type': 'text/html; charset=utf-8',
  }),
);

Future<web.Response> handleHandoff(
  web.Request request,
  String? action,
  HostDatabase db,
) async {
  final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  if (action == 'start' && request.method == 'POST') {
    final length = int.tryParse(request.headers.get('Content-Length') ?? '');
    if (length == null || length <= 0 || length > 2048) {
      return _reply({'error': 'Expected a small JSON request'}, 400);
    }
    final HostJson? input;
    try {
      input = await readObject(request.body, 2048);
    } on BodyTooLarge {
      return _reply({'error': 'Expected a small JSON request'}, 400);
    } on FormatException {
      return _reply({'error': 'Invalid request'}, 400);
    }
    final raw = input?['issuer'], state = input?['state'];
    final issuer = raw is String ? Uri.tryParse(raw) : null;
    if (state is! String ||
        !_state.hasMatch(state) ||
        issuer == null ||
        !issuer.isScheme('https') ||
        issuer.host.isEmpty ||
        issuer.userInfo.isNotEmpty ||
        issuer.hasQuery ||
        issuer.hasFragment) {
      return _reply({'error': 'Invalid request'}, 400);
    }
    final token = randomHex(32, Random.secure().nextInt);
    final [_, inserted] = await db.runBatch([
      db.prepare('DELETE FROM agent_handoffs WHERE expires <= ?').bind([now]),
      db
          .prepare(
            'INSERT OR IGNORE INTO agent_handoffs(state,issuer,poll_hash,expires) '
            'SELECT ?,?,?,? WHERE (SELECT count(*) FROM agent_handoffs) < 4096',
          )
          .bind([state, raw, hashSecret(token), now + 600]),
    ]);
    if (inserted.changes == 0) {
      return _reply({
        'error': 'Could not start handoff. Try again shortly.',
      }, 409);
    }
    return _reply({'pollToken': token}, 201);
  }

  if (action == 'callback' && request.method == 'GET') {
    final params = Uri.parse(request.url).queryParametersAll;
    String? parameter(String name) => params[name]?.first;
    final state = parameter('state'), code = parameter('code');
    final error = parameter('error'), iss = parameter('iss');
    web.Response invalid() => _page(
      'Approval link unavailable',
      'Return to your agent and request a fresh link.',
      400,
    );
    final hasCode = code?.isNotEmpty == true,
        hasError = error?.isNotEmpty == true;
    if (state == null ||
        !_state.hasMatch(state) ||
        hasCode == hasError ||
        (hasCode ? code! : error!).length > 2048 ||
        hasCode && iss?.isNotEmpty != true ||
        [
          'state',
          'code',
          'error',
          'iss',
        ].any((name) => (params[name]?.length ?? 0) > 1)) {
      return invalid();
    }
    final result = jsonEncode({
      'state': state,
      if (hasError) 'error': error else ...{'iss': iss, 'code': code},
    });
    final saved = await db
        .prepare(
          'UPDATE agent_handoffs SET result=? '
          'WHERE state=? AND expires>? AND (? IS NULL OR issuer=?) AND (result IS NULL OR result=?)',
        )
        .bind([result, state, now, iss, iss, result])
        .execute();
    if (saved.changes == 0) return invalid();
    return hasError
        ? _page('Approval declined', 'You can return to your agent.', 200)
        : _page(
            'Approval received',
            'Return to your agent. It will upload your creation and give you its record address.',
            200,
          );
  }

  if (action == 'poll' && request.method == 'POST') {
    final token = _token
        .firstMatch(request.headers.get('Authorization') ?? '')
        ?.group(1);
    if (token == null) return _reply({'error': 'Missing handoff token'}, 401);
    final key = hashSecret(token);
    // The poll secret can collect a completed response only once.
    final [completed, pending] = await db.runBatch([
      db
          .prepare(
            'DELETE FROM agent_handoffs WHERE poll_hash=? AND expires>? '
            'AND result IS NOT NULL RETURNING result',
          )
          .bind([key, now]),
      db
          .prepare(
            'SELECT 1 FROM agent_handoffs WHERE poll_hash=? AND expires>?',
          )
          .bind([key, now]),
    ]);
    final result = completed.rows.firstOrNull?['result'];
    if (result is String) return _reply(jsonDecode(result), 200);
    return pending.rows.isNotEmpty
        ? _reply({'pending': true}, 202)
        : _reply({'error': 'Handoff unavailable'}, 410);
  }
  return _reply({'error': 'Unknown handoff operation'}, 404);
}
