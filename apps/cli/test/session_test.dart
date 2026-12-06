import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../../../packages/livefire/test/fake_atproto.dart';
import 'package:livefire_cli/src/auth.dart' as cli;

void main() {
  test(
    'native browser consent stores a narrow DPoP publishing session',
    () async {
      final fixture = FakeAtprotoServer();
      const did = 'did:web:studio.example.com';
      const handle = 'studio.example.com';
      fixture.addIdentity(handle, did);
      addTearDown(fixture.stop);
      await fixture.start();
      final directory = await Directory.systemTemp.createTemp(
        'livefire-cli-oauth-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/session.json');
      final store = cli.SessionFile(file);
      var grant = false;
      final transport = MockClient((req) async {
        final original = await http.Response.fromStream(
          await fixture.httpClient.send(
            http.Request(req.method, req.url)
              ..headers.addAll(req.headers)
              ..bodyBytes = req.bodyBytes,
          ),
        );
        if (req.url.path == '/oauth/token' &&
            original.statusCode == 200 &&
            grant) {
          final data = jsonDecode(original.body) as Map;
          return http.Response(
            jsonEncode({...data, 'scope': cli.scope}),
            200,
            headers: original.headers,
          );
        }
        return original;
      });
      addTearDown(transport.close);
      OAuthClient factory(Uri redirect, OAuthStateStore states) => cli.oauth(
        store,
        redirect,
        states: states,
        transport: transport,
        resolver: fixture.resolver(),
        allowPrivateNetwork: true,
      );
      Future<void> open(Uri url) async =>
          expect(await browserVisit(fixture, url), isTrue);
      await expectLater(
        cli.login(
          store,
          handle,
          clientFactory: factory,
          open: open,
          transport: transport,
        ),
        throwsStateError,
      );
      expect(await file.exists(), isFalse);
      grant = true;
      final signed = await cli.login(
        store,
        handle,
        clientFactory: factory,
        open: open,
        transport: transport,
      );
      expect(signed.sub, did);
      expect(fixture.parCalls.last['scope'], cli.scope);
      expect(fixture.parCalls.last['code_challenge_method'], 'S256');
      final stored = await store.find(did);
      expect(stored?.tokenType.toLowerCase(), 'dpop');
      final manager = OAuthSessionManager(
        factory(
          Uri.parse('http://127.0.0.1/callback'),
          InMemoryOAuthStateStore(),
        ),
        sub: did,
      );
      final headers = await manager.buildAuthHeaders(
        Uri.parse('${fixture.origin}/xrpc/com.atproto.repo.createRecord'),
        'POST',
      );
      expect(
        headers.entries.any((entry) => entry.key.toLowerCase() == 'dpop'),
        isTrue,
      );
      await store.delete(did);
      expect(await file.exists(), isFalse);
    },
  );
}
