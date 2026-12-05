import 'dart:convert';

import 'asset_fixture.dart';
import 'browser.dart';
import 'harness.dart';

const _did = 'did:plc:abcdefghijklmnopqrstuvwx';
const _address = 'studio@example.com';
const _code = '62481357';
const _handle = 'pond-studio.pds.holotype.com.sg';

void publisherUi(String? url) {
  final base = localAddress(url);
  check(
    'browser publisher signs in, manages drafts and publishes across sessions',
    () async {
      final browser = await Browser.open();
      try {
        await _PublisherUi(base).run(browser);
      } finally {
        await browser.close();
      }
    },
  );
}

class _PublisherUi {
  _PublisherUi(this.base);
  final Uri base;
  final signedIn = <BrowserContext>{};
  var online = false;
  var indexed = false;
  var accounts = 0;
  var writes = 0;
  var blobWrites = 0;
  var buildWrites = 0;
  Map<String, dynamic>? record;
  String? deletion;
  final errors = <String>[];
  late final rules = node.load('apps/game_gateway/build/release_rules.mjs');

  Future<void> run(Browser browser) async {
    final first = await browser.context({
      'viewport': {'width': 1280, 'height': 980},
    });
    await _route(first);
    const saved = 'previously-saved';
    await _seedDraft(first, saved);
    var page = await first.page();
    page.errors(errors);
    final publisher =
        '${base.origin}/?node=${Uri.encodeComponent(base.origin)}';
    await page.go(publisher);
    await _gate(page);
    equal(accounts, 0);
    equal(writes, 0);
    same(await page.locator('#drafts option').allText(), []);
    await page.capture(node.env('GATE_CAPTURE'));
    await _login(page);
    await page.locator('#hostedSetup').wait();
    equal(accounts, 0);
    await page.fill('#hostedHandle', 'pond-studio');
    await page.role('button', name: 'Create my hosted publisher').click();
    await page.text('Publishing as @$_handle').wait();
    equal(writes, 0);

    await page.locator('#name').wait();
    equal(await page.locator('#previewName').text(), 'Your game');
    equal(await page.value('#name'), '');
    expect(
      !(await page.locator('#drafts option').allText()).contains(
        "Someone else's draft",
      ),
    );
    await page.locator('#drafts').select(saved);
    equal(await page.locator('#previewName').text(), 'Previously saved game');
    await page.reload();
    await _editor(page);
    await page.locator('#name').wait();
    equal(await page.value('#drafts'), saved);
    equal(await page.value('#name'), 'Previously saved game');
    await page.go(
      '${base.origin}/index.html?node=${Uri.encodeComponent(base.origin)}',
    );
    await _editor(page);
    await page.locator('#name').wait();
    for (final id in ['name', 'url', 'tagline', 'tags']) {
      equal(await page.value('#$id'), '');
    }
    expect(await page.locator('#image').hidden());
    equal(writes, 0);
    await page.capture(node.env('CAPTURE'), fullPage: true);

    const title = 'Lily Pad Rally';
    const playUrl = 'https://games.example/lily-pad/';
    await page.fill('#name', title);
    await page.fill('#tagline', 'Race to the far side of the pond.');
    await page.fill('#tags', 'Racing, Multiplayer');
    await page.text('Use an existing game link', exact: true).click();
    await page.fill('#url', playUrl);
    await page.locator('#art').files({
      'name': 'cover.png',
      'mimeType': 'image/png',
      'buffer': node.api.invoke('buffer', [
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jN1IAAAAASUVORK5CYII=',
        ),
      ]),
    });
    await page.locator('#image:not([hidden])').wait();
    await page.role('button', name: 'Review listing').click();
    await page.text('The public directory is unavailable.').wait();
    equal(accounts, 1);
    expect(await page.locator('#publish').disabled());
    online = true;
    await page.text('Retry connection').click();
    await _publish(page);
    await page.text('Written to repository', exact: true).wait();
    final original = record!['uri'] as String;
    equal(record!['value']['name'], title);
    equal(record!['value']['playUrl'], playUrl);
    equal(record!['value']['icon']['mimeType'], 'image/png');
    indexed = true;
    await page.text('Listed', exact: true).wait();
    await page.reload();
    await _editor(page);
    await page.text('Listed', exact: true).wait();
    await page.click('#accountOut');
    await _gate(page);

    final second = await browser.context({
      'viewport': {'width': 390, 'height': 844},
    });
    await _route(second);
    page = await second.page();
    page.errors(errors);
    await page.go(publisher);
    await _login(page);
    await _editor(page);
    equal(await page.locator('#accountSummary').text(), _did);
    record!['value']['description'] = 'Other catalog fields survive an edit.';
    await page.click('#publishedLoad');
    await page.role('button', name: title, exact: true).click();
    await page.fill('#tagline', 'A new season.');
    await page.role('button', name: 'Review listing').click();
    await _publish(page);
    await page.text('Listed', exact: true).wait();
    equal(writes, 2);
    equal(record!['uri'], original);
    equal(record!['value']['tagline'], 'A new season.');
    equal(
      record!['value']['description'],
      'Other catalog fields survive an edit.',
    );
    equal(record!['value']['icon']['mimeType'], 'image/png');
    equal(accounts, 1);
    await page.text('Remove listing', exact: true).click();
    await page.click('#remove');
    await page.text('Listing removed from your repository.').wait();
    equal(record, null);
    equal(deletion, original.split('/').last);
    await page.viewport(390, 844);
    await _mobile(page);
    await page.capture(node.env('MOBILE_CAPTURE'), fullPage: true);
    await page.click('#accountOut');
    await _login(page);
    await _editor(page);
    equal(blobWrites, 1);
    equal(buildWrites, 0);
    await page
        .locator('#buildFolder')
        .files(node.path('apps/publisher/tool/fixtures/folder'));
    await page.click('#uploadBuild');
    await page.text('Build uploaded. Open the preview').wait();
    equal(blobWrites, 3);
    equal(buildWrites, 1);
    equal(writes, 2);
    final priorAccounts = accounts;
    await second.clipboardFor(base.origin);
    await page.go('$publisher&start=idea');
    await _editor(page);
    await page.locator('#pitch').wait();
    expect(await page.locator('#url').hidden());
    expect(await page.locator('#copyBrief').disabled());
    const idea = 'Race tiny frogs to a lily pad';
    await page.fill('#pitch', idea);
    await page.check('#multiplayer');
    await page.click('#copyBrief');
    await page.text('Prompt copied.').wait();
    final brief = (await page.evaluate(
      '() => navigator.clipboard.readText()',
    )).text;
    matches(brief, idea);
    matches(brief, 'two local browser tabs');
    await page.reload();
    await _editor(page);
    equal(await page.value('#pitch'), idea);
    expect(await page.locator('#multiplayer').checked());
    await _mobile(page);
    if (node.env('IDEA_CAPTURE') case final String capture) {
      await page.viewport(1280, 980);
      await page.reload();
      await _editor(page);
      await page.locator('#pitch').wait();
      await page.capture(capture, fullPage: true);
    }
    await page.click('#toListing');
    await page.locator('#buildFolder').wait();
    equal(await page.value('#url'), '');
    await page.click('#toIdea');
    equal(await page.value('#pitch'), idea);
    equal(accounts, priorAccounts);
    equal(writes, 2);
    same(errors, []);
  }

  Future<void> _route(BrowserContext context) => context.route('**/*', (
    route,
  ) async {
    final url = route.url;
    final path = url.path;
    if (path == '/.well-known/livefire-hosting') {
      return route.send(
        {'service': 'livefire-game-gateway', 'services': []},
        headers: {'access-control-allow-origin': base.origin},
      );
    }
    if (url.origin != base.origin) return route.abort();
    if (path == '/v1/games')
      return route.send(
        online ? {'items': []} : {'error': 'unavailable'},
        code: online ? 200 : 401,
      );
    if (path.startsWith('/v1/games/'))
      return indexed && record != null
          ? route.send({'game': record})
          : route.send({'error': 'not_found'}, code: 404);
    if (path.startsWith('/api/publisher/')) {
      final authenticated = signedIn.contains(context);
      switch (url.pathSegments.last) {
        case 'session':
          return route.send({
            'providers': ['email'],
            'signedIn': authenticated,
            if (authenticated && accounts > 0) 'hostedDid': _did,
          });
        case 'email':
          equal(route.postJson['email'], _address);
          return route.send({'ok': true});
        case 'verify':
          final input = route.postJson;
          if (input['email'] != _address || input['code'] != _code) {
            return route.send({'error': 'Invalid code.'}, code: 401);
          }
          signedIn.add(context);
          return route.send({'ok': true});
        case 'logout':
          signedIn.remove(context);
          return route.send({'ok': true});
        case 'preference':
          return route.send({}, code: authenticated ? 200 : 401);
        case 'repository':
          if (!authenticated) return route.send({}, code: 401);
          if (accounts == 0) {
            equal(route.postJson['handle'], 'pond-studio');
            accounts++;
          }
          return route.send({
            'did': _did,
            'handle': _handle,
            'pdsUrl': base.origin,
            'accessJwt': 'pds_test',
          });
        default:
          throw StateError('Unexpected publisher API: $url');
      }
    }
    if (path.endsWith('.listRecords')) {
      equal(url.queryParameters['repo'], _did);
      return route.send({
        'records': [if (record != null) record],
      });
    }
    if (path.endsWith('.getBlob')) return route.fulfill({'status': 204});
    if (path.endsWith('.getRecord'))
      return record == null
          ? route.send({'error': 'RecordNotFound'}, code: 400)
          : route.send(record);
    if (!path.startsWith('/xrpc/')) return route.proceed();
    equal(route.headers['authorization'], 'Bearer pds_test');
    if (path.endsWith('.uploadBlob')) {
      blobWrites++;
      final bytes = route.postBytes!;
      final cid = (await (await rules).invoke('fileCid', [bytes]).settle).text;
      return route.send({
        'blob': {
          r'$type': 'blob',
          'ref': {r'$link': cid},
          'mimeType': 'image/png',
          'size': bytes.length,
        },
      });
    }
    final body = route.postJson;
    equal(body['repo'], _did);
    final key = body['rkey'];
    if (body['collection'] == buildCollection) {
      buildWrites++;
      return route.send({
        'uri': 'at://$_did/$buildCollection/$key',
        'cid': 'bafyreia${'a' * 51}',
      });
    }
    equal(body['collection'], catalogCollection);
    if (path.endsWith('.deleteRecord')) {
      equal(body['swapRecord'], record!['cid']);
      deletion = key as String;
      record = null;
      return route.send({});
    }
    expect(path.endsWith('.createRecord') || path.endsWith('.putRecord'), path);
    if (record != null) {
      if (body['swapRecord'] != record!['cid'])
        return route.send({'error': 'InvalidSwap'}, code: 400);
      equal(key, (record!['uri'] as String).split('/').last);
    }
    writes++;
    record = {
      'uri': 'at://$_did/$catalogCollection/$key',
      'cid': 'bafyrei' + 'a' * 50 + 'abcdefghijklmnopqrstuvwxyz'[writes] + 'a',
      'value': body['record'],
    };
    return route.send({'uri': record!['uri'], 'cid': record!['cid']});
  });

  Future<void> _seedDraft(BrowserContext context, String id) {
    final key = 'livefire.listing.${base.origin}|$id';
    final draft = jsonEncode({
      'id': id,
      'step': 'listing',
      'pitch': '',
      'multiplayer': false,
      'name': 'Previously saved game',
      'tagline': 'A saved tagline',
      'tags': 'Strategy',
      'url': '',
      'art': null,
      'owner': null,
      'key': null,
      'cid': null,
    });
    final other = jsonEncode({
      'id': '$id-other',
      'owner': 'did:plc:anotherpublisher',
      'name': "Someone else's draft",
    });
    return context.initScript('''
if (location.origin === ${jsonEncode(base.origin)} && !localStorage.getItem(${jsonEncode(key)})) {
  localStorage.setItem(${jsonEncode(key)}, ${jsonEncode(draft)});
  localStorage.setItem(${jsonEncode('$key-other')}, ${jsonEncode(other)});
  sessionStorage.setItem(${jsonEncode('livefire.activeListing.${base.origin}')}, ${jsonEncode(id)});
}
''');
  }
}

Future<void> _gate(Page page) async {
  await page.locator('#accountGate').wait();
  await page.role('button', name: 'Continue with email').wait();
  equal(
    await page
        .locator('#accountFile, #accountPassword, #accountDownload')
        .count(),
    0,
  );
  excludes(
    await page.locator('#accountGate').text(),
    RegExp('device account|recovery file', caseSensitive: false),
  );
  equal(await page.title(), 'Sign in to publish · Livefire');
  for (final id in ['publisherView', 'name', 'listingPreview', 'buildFolder']) {
    expect(await page.locator('#$id').hidden());
  }
}

Future<void> _login(Page page) async {
  await _gate(page);
  await page.role('button', name: 'Continue with email').click();
  await page.fill('#loginEmail', _address);
  await page.role('button', name: 'Send sign-in code').click();
  await page.fill('#loginCode', _code);
  await page.role('button', name: 'Verify code').click();
}

Future<void> _editor(Page page) async {
  await page.locator('#publisherView').wait();
  expect(await page.locator('#accountGate').hidden());
}

Future<void> _publish(Page page) async {
  await page.check('#played');
  await page.click('#publish');
}

Future<void> _mobile(Page page) async => expect(
  (await page.evaluate(
    '() => document.documentElement.scrollWidth <= innerWidth',
  )).boolean,
);
