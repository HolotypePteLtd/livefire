import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:web/web.dart' as web;

import 'asset_fixture.dart';
import 'browser.dart';
import 'harness.dart';

const _handle = 'studio.example.com';
const _did = 'did:web:$_handle';
const _issuer = 'https://login.example.com';
const _repo = 'https://repo.example.com';

void publisherAtproto(String? url) {
  final local = localAddress(url);
  check(
    'browser publisher uses AT Protocol OAuth, DPoP and split builds',
    () async {
      final flow = _OAuthPublisher(local);
      await flow.run();
    },
  );
}

class _OAuthPublisher {
  _OAuthPublisher(this.local);
  final Uri local;
  late final bool operator = node.env('LIVEFIRE_TEST_OPERATOR') == '1';
  late final String app = operator
      ? 'https://publisher.operator.example'
      : 'https://publish.example.com';
  late final String scope =
      (jsonDecode(node.readRepo('apps/publisher/web/oauth-client.json'))
              as Map)['scope']
          as String;
  late final AssetFixture fixture;
  late final String gateway;
  late final String folder;
  LocalHost? host;
  LocalHost? siteHost;
  String? state;
  String? challenge;
  String? catalogKey;
  Json? listing;
  Json? manifest;
  var listed = false;
  var proofs = 0;
  final errors = <String>[];

  Future<void> run() async {
    fixture = await AssetFixture.open(
      _did,
      _repo,
      assetNode: operator
          ? 'https://node.operator.example'
          : 'https://node.example.com',
      assetPds: operator
          ? 'https://pds.operator.example'
          : 'https://pds.example.com',
    );
    gateway = operator
        ? 'https://games.operator.example'
        : fixture.rules.get('gatewayOrigin').text;
    final tmp = node.api.invoke('tmpdir').text;
    folder = node.api.invoke('mkdtempSync', ['$tmp/livefire-game-test-']).text;
    Browser? browser;
    try {
      await _startHosts();
      browser = await Browser.open();
      final context = await browser.context();
      final page = await context.page();
      page.errors(errors);
      page.raw.invoke('setDefaultTimeout', [45000]);
      await context.route('**/*', (route) => _route(context, route));
      final asset = _copyBuild();
      await _publish(page, asset);
      if (siteHost case final site?) {
        final directory = await (await site.fetch('/')).textBody();
        matches(directory, 'data-rendered="true"');
        matches(directory, 'Federated fixture');
      }
      same(errors, []);
    } finally {
      await browser?.close();
      await siteHost?.stop();
      await host?.stop();
      fixture.db.close();
      node.api.invoke('rmSync', [
        folder,
        {'recursive': true, 'force': true},
      ]);
    }
  }

  Future<void> _startHosts() async {
    if (operator) {
      final module = await node.load('apps/game_gateway/selfhost.mjs');
      host = LocalHost(module.get('createHost'), {
        ...fixture.env,
        'GAME_DATA': ':memory:',
        'GAME_ORIGIN': gateway,
        'PUBLISHER_ORIGIN': app,
      }, globalFetch());
      await host!.start();
    }
    if (node.env('LIVEFIRE_TEST_SITE_DIST') case final String siteDist) {
      final module = await node.load('apps/site/selfhost.mjs');
      final remote = globalFetch();
      node.mockFetch((url, init) async {
        if (url.origin == fixture.assetNode && url.pathname == '/v1/games') {
          return json({'items': []});
        }
        return (await remote.call([url, init]).settle) as web.Response;
      });
      siteHost = LocalHost(module.get('createSiteHost'), {
        ...fixture.env,
        'PUBLISHER_ORIGIN': app,
        'SITE_DATA': ':memory:',
        'SITE_DIST': siteDist,
      }, globalFetch());
      await siteHost!.start();
    }
  }

  String _copyBuild() {
    node.api.invoke('cpSync', [
      node.env('LIVEFIRE_TEST_BUILD') ??
          node.path('apps/publisher/tool/fixtures/folder'),
      folder,
      {'recursive': true},
    ]);
    if (node.env('LIVEFIRE_TEST_ASSET') case final String changed)
      return changed;
    node.api.invoke('mkdirSync', [
      '$folder/pieces',
      {'recursive': true},
    ]);
    node.api.invoke('writeFileSync', [
      '$folder/pieces/knight.svg',
      '<svg xmlns="http://www.w3.org/2000/svg"><rect width="8" height="8"/></svg>',
    ]);
    return 'pieces/knight.svg';
  }

  Future<JSAny?> _route(BrowserContext context, BrowserRoute route) async {
    final url = route.url;
    final path = url.path;
    final requestedOrigin = url.origin;
    final cors = {
      'Access-Control-Allow-Origin': app,
      'Access-Control-Allow-Headers': '*',
      'Access-Control-Allow-Methods': 'GET,POST,OPTIONS',
      'Access-Control-Expose-Headers': 'DPoP-Nonce',
    };
    Future<JSAny?> send(Object? data, [int code = 200]) =>
        route.send(data, code: code, headers: cors);
    if (route.method == 'OPTIONS')
      return route.fulfill({'status': 204, 'headers': cors});
    final isRead = route.method == 'GET' || route.method == 'HEAD';
    final body = isRead ? null : route.postBytes;
    final forwarded = {
      'method': route.method,
      'headers': route.headers,
      if (body != null) 'body': body,
    };
    final target = url.hasQuery ? '$path?${url.query}' : path;
    if (requestedOrigin == gateway ||
        requestedOrigin == app && path.startsWith('/api/asset-uploads')) {
      final req = request(
        url.toString(),
        method: route.method,
        headers: route.headers,
        body: body,
      );
      final response = host != null
          ? await host!.fetch(target, forwarded)
          : requestedOrigin == gateway
          ? await fixture.play(req)
          : await fixture.upload(req);
      return route.relay(response);
    }
    if (operator &&
        requestedOrigin == fixture.assetNode &&
        path.startsWith('/v1/games')) {
      if (path == '/v1/games') return send({'items': []});
      listed = true;
      return send({'game': listing});
    }
    if (requestedOrigin == app) {
      if (siteHost case final site?) {
        final response = await site.fetch(target, forwarded);
        if (path.startsWith('/api/games/') && response.ok) listed = true;
        return route.relay(response);
      }
      if (path.startsWith('/publish/')) {
        final relative = path.substring('/publish/'.length);
        return route.fulfill({
          'response': await context.get(
            local
                .resolve(relative.isEmpty ? 'index.html' : relative)
                .toString(),
          ),
        });
      }
      if (path == '/api/publisher/session')
        return send({'signedIn': false, 'providers': []});
      if (path == '/api/games') return send({'items': []});
      if (path.startsWith('/api/games/')) {
        listed = true;
        return send({'game': listing});
      }
    }
    if (path.endsWith('resolveHandle')) return send({'did': _did});
    if (url.host == _handle && path == '/.well-known/did.json') {
      return send({
        ...didDocument(_did, _repo),
        'alsoKnownAs': ['at://$_handle'],
      });
    }
    if (requestedOrigin == _repo &&
        path == '/.well-known/oauth-protected-resource') {
      return send({
        'resource': _repo,
        'authorization_servers': [_issuer],
      });
    }
    if (requestedOrigin == _issuer) {
      switch (path) {
        case '/.well-known/oauth-authorization-server':
          return send({
            'issuer': _issuer,
            'client_id_metadata_document_supported': true,
            'authorization_endpoint': '$_issuer/authorize',
            'pushed_authorization_request_endpoint': '$_issuer/par',
            'require_pushed_authorization_requests': true,
            'token_endpoint': '$_issuer/token',
            'revocation_endpoint': '$_issuer/revoke',
            'scopes_supported': scope.split(' '),
            'response_types_supported': ['code'],
            'response_modes_supported': ['query'],
            'grant_types_supported': ['authorization_code', 'refresh_token'],
            'token_endpoint_auth_methods_supported': ['none'],
            'code_challenge_methods_supported': ['S256'],
            'dpop_signing_alg_values_supported': ['ES256'],
          });
        case '/par':
          final form = Uri.splitQueryString(route.postData!);
          state = form['state'];
          challenge = form['code_challenge'];
          expect(state != null && challenge != null);
          equal(form['scope'], scope);
          return send({
            'request_uri': 'urn:ietf:params:oauth:request_uri:fixture',
            'expires_in': 90,
          }, 201);
        case '/authorize':
          final redirect = Uri.parse('$app/publish/').replace(
            queryParameters: {
              'iss': _issuer,
              'state': state!,
              'code': 'fixture-code',
            },
          );
          return route.fulfill({
            'contentType': 'text/html',
            'body':
                '<script>location.replace(${jsonEncode(redirect.toString())})</script>',
          });
        case '/token':
          final verifier = Uri.splitQueryString(
            route.postData!,
          )['code_verifier']!;
          final hash = base64UrlEncode(
            sha256.convert(utf8.encode(verifier)).bytes,
          ).replaceAll('=', '');
          equal(hash, challenge);
          return send({
            'token_type': 'DPoP',
            'access_token': 'fixture-write',
            'refresh_token': 'fixture-refresh',
            'scope': scope,
            'sub': _did,
            'expires_in': 3600,
          });
        case '/revoke':
          return send({});
      }
    }
    if (requestedOrigin == _repo && path.startsWith('/xrpc/')) {
      equal(route.headers['authorization'], 'DPoP fixture-write');
      final proof = route.headers['dpop']!;
      final parts = proof.split('.');
      final signingKey = await importSigningKey(
        decodedJwtPart(parts[0])['jwk'] as Map,
      );
      expect(await verifySignature(signingKey, proof));
      final claims = decodedJwtPart(parts[1]);
      equal(claims['htm'], route.method);
      equal(claims['htu'], '$_repo$path');
      proofs++;
      final method = path.split('.').last;
      if (method == 'uploadBlob') {
        return send({'blob': await fixture.blob(_did, route.postBytes!)});
      }
      if (method == 'getRecord') {
        final existing = fixture.loadRecord(web.URL(url.toString()));
        return existing != null
            ? send(existing)
            : send({'error': 'RecordNotFound'}, 400);
      }
      final input = route.postJson;
      equal(input['repo'], _did);
      final collection = input['collection'] as String;
      final key = input['rkey'] as String;
      if (method == 'deleteRecord') {
        fixture.records.remove(fixture.uri(_did, collection, key));
        if (collection != grantCollection) listing = null;
        return send({});
      }
      final row = await fixture.row(
        _did,
        collection,
        key,
        input['record'] as Json,
      );
      if (collection == buildCollection) {
        manifest = row;
      } else if (collection == catalogCollection) {
        listing = row;
        catalogKey = key;
      }
      return send(row);
    }
    throw StateError('Unexpected fixture request: $requestedOrigin$path');
  }

  Future<void> _publish(Page page, String changed) async {
    await page.go('$app/publish/?start=idea');
    await page.fill('#atHandle', _handle);
    await page.click('#atLogin button');
    try {
      await page.locator('#pitch').wait();
    } catch (error) {
      throw StateError(
        'Callback did not open the editor at ${page.url}. '
        '${await page.locator('body').text()} ${errors.join(', ')}',
      );
    }
    equal(await page.locator('#accountSummary').text(), _did);
    await page.click('#toListing');
    await page.fill('#name', 'Federated fixture');
    await _uploadBuild(page);
    expect((manifest!['uri'] as String).startsWith('at://$_did/'));
    await _publishListing(page);
    expect(listed && proofs >= 5);
    final stable = (listing!['value'] as Json)['playUrl'] as String;
    matches(stable, '/g/$_did/$catalogKey/');
    final manifestValue = manifest!['value'] as Json;
    expect(
      ((manifestValue['assets'] as Json)['uri'] as String).startsWith(
        'at://${fixture.assetServiceDid}/',
      ),
    );
    final firstBuild = manifest!['uri'];
    final codeWrites = fixture.codeWrites;
    final assetWrites = fixture.assetWrites;
    final firstAsset = node.api.invoke('readBytes', ['$folder/$changed']).bytes;
    final replacement = switch (node.env('LIVEFIRE_TEST_REPLACEMENT')) {
      final String file => node.api.invoke('readBytes', [
        '$folder/$file',
      ]).bytes,
      null => Uint8List.fromList(
        utf8.encode(
          '<svg xmlns="http://www.w3.org/2000/svg"><circle r="4"/></svg>',
        ),
      ),
    };
    expect(base64Encode(firstAsset) != base64Encode(replacement));
    node.api.invoke('writeFileSync', ['$folder/$changed', replacement]);
    await page.click('#edit');
    await _uploadBuild(page);
    await _publishListing(page);
    equal((listing!['value'] as Json)['playUrl'], stable);
    different(manifest!['uri'], firstBuild);
    equal(fixture.codeWrites, codeWrites);
    expect(fixture.assetWrites <= assetWrites + 1);
    final served = await fixture.play(request('${stable}files/$changed'));
    equal(served.status, 200);
    same(await served.readBytes(), replacement);
    await page.click('#edit');
    if (node.env('LIVEFIRE_ASSET_CAPTURE') case final String path) {
      await page
          .locator('#downloadRelease')
          .raw
          .invoke('scrollIntoViewIfNeeded')
          .settle;
      await page.capture(path);
    }
    final pending = page.raw.invoke('waitForEvent', ['download']).settle;
    await page.click('#downloadRelease');
    final zipPath = (await (await pending).object.invoke('path').settle).text;
    final zip = ZipDecoder().decodeBytes(
      node.api.invoke('readBytes', [zipPath]).bytes,
    );
    final inventory = await (await fixture.play(
      request('${stable}release.json'),
    )).fields();
    for (final file in (inventory['files'] as List).cast<Map>()) {
      final path = file['path'] as String;
      same(
        zip.findFile(path)!.content,
        node.api.invoke('readBytes', ['$folder/$path']).bytes,
      );
    }
    final metadata =
        jsonDecode(utf8.decode(zip.findFile('livefire.json')!.content)) as Map;
    equal(metadata['entry'], inventory['entry']);
    await page.reload();
    await page.locator('#publisherView').wait();
    equal(await page.locator('#accountSummary').text(), _did);
    await page.click('#accountOut');
    await page.locator('#atHandle').wait();
  }

  Future<void> _uploadBuild(Page page) async {
    await page.locator('#buildFolder').files(folder);
    await page.click('#uploadBuild');
    await page.text('Build uploaded.').wait();
  }

  Future<void> _publishListing(Page page) async {
    await page.role('button', name: 'Review listing').click();
    await page.check('#played');
    await page.click('#publish');
    await page.text('Listed', exact: true).wait();
  }
}
