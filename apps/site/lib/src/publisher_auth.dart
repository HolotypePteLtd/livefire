import 'dart:convert';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:livefire/livefire.dart' show Es256KeyPair;
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:livefire_hosting/public_repository.dart';
import 'package:livefire_publishing/livefire_publishing.dart'
    show PublishingException, validDid;
import 'package:web/web.dart' as web;

const _flowCookie = '__Host-lf-flow', _sessionCookie = '__Host-lf-publisher';
const _headers = {
  'Cache-Control': 'no-store',
  'Referrer-Policy': 'no-referrer',
};
final _alias = RegExp(r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$');
final _email = RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$');
final _hostedDid = RegExp(r'^did:plc:[a-z2-7]{24}$');
final _rng = Random.secure();

String _base64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
Uint8List _unbase64(String text) => base64Url.decode(base64Url.normalize(text));
String _hash(String text) => _base64(sha256.convert(utf8.encode(text)).bytes);
String _random() => _base64(List.generate(32, (_) => _rng.nextInt(256)));
int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

Never _fail(String message, [int status = 400]) =>
    throw PublishingException(message, status: status);
web.Response _reply(HostJson value, [int status = 200]) =>
    jsonResponse(value, status, _headers);
web.Response _redirect(String target) =>
    web.Response(null, responseOptions(303, {..._headers, 'Location': target}));
web.Response _cookie(
  web.Response response,
  String name,
  String value,
  int age,
) {
  response.headers.append(
    'Set-Cookie',
    '$name=$value; Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=$age',
  );
  return response;
}

Map<String, String> _cookies(web.Request request) => {
  for (final entry in (request.headers.get('Cookie') ?? '').split(
    RegExp(r';\s*'),
  ))
    if (entry.contains('='))
      entry.substring(0, entry.indexOf('=')): entry.substring(
        entry.indexOf('=') + 1,
      ),
};

const _providers = {
  'google': (
    authorize: 'https://accounts.google.com/o/oauth2/v2/auth',
    token: 'https://oauth2.googleapis.com/token',
    user: 'https://openidconnect.googleapis.com/v1/userinfo',
    scope: 'openid',
  ),
  'github': (
    authorize: 'https://github.com/login/oauth/authorize',
    token: 'https://github.com/login/oauth/access_token',
    user: 'https://api.github.com/user',
    scope: '',
  ),
};

@JS('crypto.subtle')
external _Subtle get _crypto;

extension type _Subtle(JSObject _) implements JSObject {
  external JSPromise<JSObject> importKey(
    String format,
    JSUint8Array key,
    String algorithm,
    bool extractable,
    JSArray<JSString> uses,
  );
  external JSPromise<JSArrayBuffer> encrypt(
    JSObject algorithm,
    JSObject key,
    JSUint8Array content,
  );
  external JSPromise<JSArrayBuffer> decrypt(
    JSObject algorithm,
    JSObject key,
    JSUint8Array content,
  );
}

Future<({bool ok, HostJson value})> _upstream(
  Uri url, {
  Map<String, String> headers = const {},
  JSAny? form,
  HostJson? data,
}) async {
  final config = web.RequestInit(
    signal: web.AbortSignal.timeout(10000),
    method: form != null || data != null ? 'POST' : 'GET',
    headers:
        {
              ...headers,
              if (data != null) 'Content-Type': 'application/json',
            }.jsify()
            as web.HeadersInit,
    body: data == null ? form : jsonEncode(data).toJS,
  );
  final response = await fetchWithoutRedirects(url, config);
  final stream = response.body;
  final bytes = await publicBytes(stream, response.headers, 65536);
  return (ok: response.ok, value: hostObject(jsonDecode(utf8.decode(bytes)))!);
}

class PublisherAuth {
  PublisherAuth(this._env);
  final HostEnv _env;

  String? _text(String key) => _env.text(key);
  bool _configured(String key) => _text(key)?.isNotEmpty == true;

  List<String> get _enabled => !_configured('PUBLISHER_KEY')
      ? []
      : [
          for (final name in _providers.keys)
            if (_configured('${name.toUpperCase()}_CLIENT_ID') &&
                _configured('${name.toUpperCase()}_CLIENT_SECRET'))
              name,
          if (_configured('RESEND_API_KEY') &&
              _configured('PUBLISHER_EMAIL_FROM'))
            'email',
        ];

  Future<web.Response> handle(web.Request request, String? action) async {
    try {
      return await _route(request, action);
    } catch (error) {
      if (action == 'callback') return _redirect('/publish/?login_error=1');
      if (error is PublishingException)
        return _reply({'error': error.message}, error.status ?? 503);
      return _reply({
        'error': 'Publisher service temporarily unavailable.',
      }, 503);
    }
  }

  Future<web.Response> _route(web.Request request, String? action) async {
    final url = Uri.parse(request.url),
        jar = _cookies(request),
        enabled = _enabled;
    final db = _env.binding<HostDatabase>('PUBLISHERS');
    if (db == null) _fail('Publisher service is unavailable.', 503);
    final token = jar[_sessionCookie];
    final tokenHash = token == null || token.isEmpty ? null : _hash(token);
    final session = tokenHash == null
        ? null
        : await db
              .prepare(
                'SELECT s.account,a.did,a.handle,a.preferred_did FROM publisher_sessions s '
                'JOIN publisher_accounts a ON a.id=s.account WHERE s.token=? AND expires>?',
              )
              .bind([tokenHash, _now])
              .firstRow();
    if (action == 'session' && request.method == 'GET') {
      return _reply({
        'providers': enabled,
        'signedIn': session != null,
        if (session != null) ...{
          'hostedDid': session['did'],
          'handle': session['handle'],
          'preferredDid': session['preferred_did'],
        },
      });
    }
    final callback = action == 'callback' && request.method == 'GET';
    if (!callback &&
        (request.method != 'POST' ||
            request.headers.get('Origin') != url.origin ||
            request.headers
                    .get('Content-Type')
                    ?.startsWith('application/json') !=
                true)) {
      _fail('Invalid publisher request.', 403);
    }
    final body = callback
        ? <String, Object?>{}
        : (await readObject(request.body, 2048))!;
    switch (action) {
      case 'logout':
        if (tokenHash != null) {
          await db.prepare('DELETE FROM publisher_sessions WHERE token=?').bind(
            [tokenHash],
          ).execute();
        }
        return _cookie(_reply({'ok': true}), _sessionCookie, '', 0);
      case 'preference':
        if (session == null) _fail('Sign in again.', 401);
        if (!body.containsKey('did') ||
            body['did'] != null && !validDid(body['did'])) {
          _fail('Invalid publisher.');
        }
        // A preference cannot authorize access to its repository.
        await db
            .prepare('UPDATE publisher_accounts SET preferred_did=? WHERE id=?')
            .bind([body['did'], session['account']])
            .execute();
        return _reply({'ok': true});
      case 'repository':
        if (session == null) _fail('Sign in again.', 401);
        return _reply(
          await _managedRepo(
            db,
            session['account'] as String,
            body['handle'] as String?,
          ),
        );
    }
    final callbackUrl = url.resolve('/api/publisher/callback').toString();
    if (action == 'start' || action == 'email') {
      final provider = action == 'email' ? 'email' : body['provider'];
      if (provider is! String ||
          !enabled.contains(provider) ||
          action == 'start' && !_providers.containsKey(provider)) {
        _fail('This sign-in method is unavailable.', 404);
      }
      final linking = body['link'] == true;
      if (linking && session == null)
        _fail('Sign in before linking another login.', 401);
      return _start(
        db,
        request,
        provider,
        body,
        linking ? session!['account'] as String : null,
        callbackUrl,
      );
    }
    if (!callback && action != 'verify') _fail('Unknown sign-in method.', 404);
    return _complete(
      db,
      url,
      jar[_flowCookie],
      tokenHash,
      callback,
      callbackUrl,
      body,
      enabled,
      session,
    );
  }

  Future<web.Response> _start(
    HostDatabase db,
    web.Request request,
    String provider,
    HostJson body,
    String? account,
    String callbackUrl,
  ) async {
    final id = _random(), verifier = _random(), expires = _now + 600;
    await db.runBatch([
      db.prepare('DELETE FROM publisher_challenges WHERE expires<?').bind([
        _now,
      ]),
      db.prepare('DELETE FROM publisher_sessions WHERE expires<?').bind([_now]),
    ]);
    final web.Response response;
    if (provider == 'email') {
      final subject = (body['email'] as String? ?? '').trim().toLowerCase();
      if (subject.length > 254 || !_email.hasMatch(subject))
        _fail('Enter a valid email address.');
      final code = _rng.nextInt(100000000).toString().padLeft(8, '0');
      final source = _hash(request.headers.get('CF-Connecting-IP') ?? 'local');
      // The INSERT serializes the address and source checks across requests.
      final inserted = await db
          .prepare(
            'INSERT INTO publisher_challenges(id,provider,subject,verifier,expires,account,source) '
            "SELECT ?,?,?,?,?,?,? WHERE NOT EXISTS(SELECT 1 FROM publisher_challenges WHERE provider='email' "
            'AND subject=? AND expires>?) AND (SELECT count(*) FROM publisher_challenges WHERE source=? AND expires>?)<8',
          )
          .bind([
            _hash(id),
            provider,
            subject,
            _hash('$id:$code'),
            expires,
            account,
            source,
            subject,
            expires - 60,
            source,
            _now,
          ])
          .execute();
      if (inserted.changes == 0)
        _fail('Wait a minute before requesting another code.', 429);
      final sent = await _upstream(
        Uri.parse('https://api.resend.com/emails'),
        headers: {'Authorization': "Bearer ${_text('RESEND_API_KEY')}"},
        data: {
          'from': _text('PUBLISHER_EMAIL_FROM'),
          'to': subject,
          'subject': 'Your Livefire sign-in code',
          'text': 'Your Livefire code is $code. It expires in ten minutes.',
        },
      );
      if (!sent.ok) _fail('The email could not be sent.', 502);
      response = _reply({'ok': true});
    } else {
      await db
          .prepare(
            'INSERT INTO publisher_challenges(id,provider,verifier,expires,account,idea) VALUES(?,?,?,?,?,?)',
          )
          .bind([
            _hash(id),
            provider,
            verifier,
            expires,
            account,
            body['idea'] == true ? 1 : 0,
          ])
          .execute();
      final metadata = _providers[provider]!;
      final url = Uri.parse(metadata.authorize).replace(
        queryParameters: {
          'client_id': _text('${provider.toUpperCase()}_CLIENT_ID'),
          'redirect_uri': callbackUrl,
          'response_type': 'code',
          'scope': metadata.scope,
          'state': id,
          'code_challenge_method': 'S256',
          'code_challenge': _hash(verifier),
        },
      );
      response = _reply({'url': url.toString()});
    }
    return _cookie(response, _flowCookie, id, 600);
  }

  Future<web.Response> _complete(
    HostDatabase db,
    Uri url,
    String? id,
    String? tokenHash,
    bool callback,
    String callbackUrl,
    HostJson body,
    List<String> enabled,
    HostJson? session,
  ) async {
    if (id == null ||
        id.isEmpty ||
        callback && id != url.queryParameters['state']) {
      _fail('This sign-in request expired.');
    }
    final key = _hash(id);
    final HostJson? flow;
    if (callback) {
      flow = await db
          .prepare(
            "DELETE FROM publisher_challenges WHERE id=? AND provider!='email' AND expires>? RETURNING *",
          )
          .bind([key, _now])
          .firstRow();
    } else {
      final proof = _hash('$id:${body['code']}'),
          email = (body['email'] as String? ?? '').trim().toLowerCase();
      flow = await db
          .prepare(
            "DELETE FROM publisher_challenges WHERE id=? AND provider='email' "
            'AND verifier=? AND subject=? AND attempts<5 AND expires>? RETURNING *',
          )
          .bind([key, proof, email, _now])
          .firstRow();
      if (flow == null) {
        await db
            .prepare(
              'UPDATE publisher_challenges SET attempts=attempts+1 WHERE id=? AND attempts<5',
            )
            .bind([key])
            .execute();
      }
    }
    if (flow == null ||
        !enabled.contains(flow['provider']) ||
        flow['account'] != null && session?['account'] != flow['account']) {
      _fail('The sign-in request or code is invalid or expired.', 401);
    }
    final provider = flow['provider'] as String;
    final subject = callback
        ? await _providerSubject(provider, url, callbackUrl, flow)
        : flow['subject'] as String;
    final link = flow['account'] as String?, account = link ?? hostUuid();
    await db.runBatch([
      db.prepare('INSERT OR IGNORE INTO publisher_accounts(id) VALUES(?)').bind(
        [account],
      ),
      db
          .prepare(
            'INSERT OR IGNORE INTO publisher_logins(provider,subject,account) VALUES(?,?,?)',
          )
          .bind([provider, subject, account]),
    ]);
    final login =
        (await db
                .prepare(
                  'SELECT account FROM publisher_logins WHERE provider=? AND subject=?',
                )
                .bind([provider, subject])
                .firstRow())!['account']
            as String;
    if (login != account && link == null) {
      await db
          .prepare(
            'DELETE FROM publisher_accounts WHERE id=? '
            'AND NOT EXISTS(SELECT 1 FROM publisher_logins WHERE account=?)',
          )
          .bind([account, account])
          .execute();
    }
    if (link != null && login != link)
      _fail('That sign-in already belongs to another publisher.', 409);
    final fresh = _random();
    const age = 30 * 86400;
    await db
        .prepare(
          'INSERT INTO publisher_sessions(token,account,expires) VALUES(?,?,?)',
        )
        .bind([_hash(fresh), login, _now + age])
        .execute();
    if (tokenHash != null) {
      await db.prepare('DELETE FROM publisher_sessions WHERE token=?').bind([
        tokenHash,
      ]).execute();
    }
    final reply = callback
        ? _redirect('/publish/${flow['idea'] == 1 ? '?start=idea' : ''}')
        : _reply({'ok': true});
    return _cookie(
      _cookie(reply, _sessionCookie, fresh, age),
      _flowCookie,
      '',
      0,
    );
  }

  Future<String> _providerSubject(
    String provider,
    Uri url,
    String callback,
    HostJson flow,
  ) async {
    final metadata = _providers[provider]!, prefix = provider.toUpperCase();
    final code = url.queryParameters['code'];
    if (code == null || code.isEmpty) _fail('Sign-in was canceled.');
    final form = web.URLSearchParams();
    for (final MapEntry(:key, :value) in {
      'grant_type': 'authorization_code',
      'client_id': _text('${prefix}_CLIENT_ID')!,
      'client_secret': _text('${prefix}_CLIENT_SECRET')!,
      'code': code,
      'redirect_uri': callback,
      'code_verifier': flow['verifier'] as String,
    }.entries) {
      form.set(key, value);
    }
    final token = await _upstream(
      Uri.parse(metadata.token),
      headers: {'Accept': 'application/json'},
      form: form,
    );
    final access = token.value['access_token'];
    if (!token.ok || access is! String || access.isEmpty)
      _fail('The sign-in provider refused this request.', 401);
    final profile = await _upstream(
      Uri.parse(metadata.user),
      headers: {
        'Authorization': 'Bearer $access',
        'User-Agent': 'Livefire Publisher',
        'Accept': 'application/json',
      },
    );
    final subject = profile.value[provider == 'google' ? 'sub' : 'id'];
    if (!profile.ok || subject == null || subject == '' || subject == 0) {
      _fail('The sign-in provider could not verify this account.', 401);
    }
    return subject.toString();
  }

  Future<HostJson> _managedRepo(
    HostDatabase db,
    String account,
    String? requested,
  ) async {
    final node = _text('ASSET_NODE_ORIGIN'), pds = _text('ASSET_PDS_ORIGIN');
    if (node == null || pds == null)
      _fail('Publisher account hosting is unavailable.', 503);
    Future<HostJson> read() async => (await db
        .prepare(
          'SELECT did,handle,encrypted_key FROM publisher_accounts WHERE id=?',
        )
        .bind([account])
        .firstRow())!;
    var row = await read();
    if (row['did'] == null &&
        requested != null &&
        requested.isNotEmpty &&
        !_alias.hasMatch(requested)) {
      _fail('Choose a lowercase handle with letters, numbers or hyphens.');
    }
    final key = await _crypto
        .importKey(
          'raw',
          _unbase64(_text('PUBLISHER_KEY')!).toJS,
          'AES-GCM',
          false,
          ['encrypt'.toJS, 'decrypt'.toJS].toJS,
        )
        .toDart;
    JSObject algorithm(Uint8List iv) =>
        {
              'name': 'AES-GCM',
              'iv': iv.toJS,
              'additionalData': utf8.encode(account).toJS,
            }.jsify()
            as JSObject;
    final domain = Uri.parse(pds).host;
    if (row['encrypted_key'] == null) {
      if (requested == null || requested.isEmpty)
        _fail('Choose a publisher handle.');
      final pair = Es256KeyPair.generate();
      final iv = Uint8List.fromList(
        List.generate(12, (_) => _rng.nextInt(256)),
      );
      final sealed = await _crypto
          .encrypt(
            algorithm(iv),
            key,
            utf8.encode(jsonEncode(pair.privateJwk)).toJS,
          )
          .toDart;
      await db
          .prepare(
            'UPDATE publisher_accounts SET encrypted_key=?,handle=? WHERE id=? AND encrypted_key IS NULL',
          )
          .bind([
            '${_base64(iv)}.${_base64(sealed.toDart.asUint8List())}',
            '$requested.$domain',
            account,
          ])
          .execute();
      row = await read();
    }
    final [iv, sealed] = (row['encrypted_key'] as String)
        .split('.')
        .map(_unbase64)
        .toList();
    final clear = await _crypto.decrypt(algorithm(iv), key, sealed.toJS).toDart;
    final pair = Es256KeyPair.fromPrivateJwk(
      hostObject(jsonDecode(utf8.decode(clear.toDart.asUint8List())))!,
    );
    final identity = Uri.parse(node);
    String proof(String did, String nonce) =>
        pair.signAssertion(did: did, nonce: nonce, now: DateTime.now());
    final ({bool ok, HostJson value}) result;
    final did = row['did'] as String?;
    if (did != null) {
      final nonce = (await _upstream(
        identity.resolve('/ident/nonce').replace(queryParameters: {'did': did}),
      )).value['nonce'];
      if (nonce is! String || nonce.isEmpty)
        _fail('The hosted publisher could not be unlocked.', 503);
      result = await _upstream(
        identity.resolve('/ident/recover'),
        data: {'did': did, 'nonce': nonce, 'assertion': proof(did, nonce)},
      );
    } else {
      final data = {
        'handle': requested != null && requested.isNotEmpty
            ? '$requested.$domain'
            : row['handle'],
        'rotationPubJwk': pair.publicJwk,
      };
      final reply = await _upstream(
        identity.resolve('/ident/device-account'),
        data: data,
      );
      if (hostObject(reply.value['error'])?['code'] == 'recovery_required') {
        final nonce = reply.value['nonce'] as String,
            owner = reply.value['did'] as String;
        result = await _upstream(
          identity.resolve('/ident/device-account'),
          data: {...data, 'nonce': nonce, 'assertion': proof(owner, nonce)},
        );
      } else {
        result = reply;
      }
    }
    final owner = result.value['did'], access = result.value['accessJwt'];
    if (!result.ok ||
        access is! String ||
        access.isEmpty ||
        owner is! String ||
        !_hostedDid.hasMatch(owner) ||
        (result.value['pdsUrl'] as String?)?.replaceFirst(RegExp(r'/$'), '') !=
            pds ||
        did != null && did != owner) {
      _fail(
        'The PDS could not open this publisher. Check the handle or retry.',
        502,
      );
    }
    await db
        .prepare(
          'UPDATE publisher_accounts SET did=?,handle=? WHERE id=? AND (did IS NULL OR did=?)',
        )
        .bind([owner, result.value['handle'], account, owner])
        .execute();
    return {
      'did': owner,
      'handle': result.value['handle'],
      'pdsUrl': pds,
      'accessJwt': access,
    };
  }
}
