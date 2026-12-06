import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:livefire_cli/src/agent_publish.dart';
import 'package:livefire_cli/src/agent_record.dart';
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:multiformats/multiformats.dart';
import 'package:test/test.dart';

const _did = 'did:web:studio.example.com';
const _issuer = 'https://issuer.example.com';
const _repo = 'https://pds.example.com';

class _Identity implements IdentityResolver {
  @override
  Future<ResolvedIdentity> resolve(String identity) async =>
      const ResolvedIdentity(
        did: _did,
        pds: _repo,
        handle: 'studio.example.com',
      );
}

void main() {
  for (final choose in [false, true]) {
    test(
      'agent ${choose ? "selects" : "specifies"} a DID and retries the same edition',
      () async {
        final folder = await Directory.systemTemp.createTemp(
          'livefire-publish-test-',
        );
        addTearDown(() => folder.delete(recursive: true));
        final bytes = utf8.encode('texture');
        await File('${folder.path}/texture.bin').writeAsBytes(bytes);
        final file = await File('${folder.path}/record.json').writeAsString(
          r'{"$type":"org.fixture.creation","assets":[{"$file":"texture.bin","mimeType":"application/octet-stream"}]}',
        );
        final gateway = Uri.parse('https://games.example.com');
        final publisher = Uri.parse('https://publish.example.com');
        final metadata = gateway.resolve(
          '/b/$_did/${'0' * 32}/agent/oauth-client.json',
        );
        final redirect = gateway.resolve('/api/agent-auth/callback').toString();
        const scopes =
            'atproto repo:org.fixture.creation?action=create blob:application/octet-stream';
        String? state, challenge;
        Json? receipt;
        var commits = 0, uploads = 0, revoked = 0;
        final token = 'a' * 64;
        http.Response send(Json value, [int status = 200]) => http.Response(
          jsonEncode(value),
          status,
          headers: {'content-type': 'application/json'},
        );
        final transport = MockClient((req) async {
          if (req.url == metadata) {
            return send({
              'client_id': metadata.toString(),
              'client_name': 'Fixture',
              'application_type': 'web',
              'client_uri': gateway.toString(),
              'redirect_uris': [redirect],
              'scope': '$scopes blob:image/png',
              'token_endpoint_auth_method': 'none',
              'dpop_bound_access_tokens': true,
              'grant_types': ['authorization_code', 'refresh_token'],
              'response_types': ['code'],
            });
          }
          String? header(String name) => req.headers.entries
              .where((e) => e.key.toLowerCase() == name)
              .firstOrNull
              ?.value;
          switch (req.url.path) {
            case '/.well-known/oauth-protected-resource':
              return send({
                'authorization_servers': [_issuer],
              });
            case '/.well-known/oauth-authorization-server':
              return send({
                'issuer': _issuer,
                'authorization_endpoint': '$_issuer/authorize',
                'pushed_authorization_request_endpoint': '$_issuer/par',
                'token_endpoint': '$_issuer/token',
                'revocation_endpoint': '$_issuer/revoke',
              });
            case '/par':
              expect(header('dpop')?.split('.'), hasLength(3));
              expect(req.bodyFields['scope'], scopes);
              expect(
                req.bodyFields['login_hint'],
                choose ? null : 'studio.example.com',
              );
              expect(req.bodyFields['redirect_uri'], redirect);
              state = req.bodyFields['state'];
              challenge = req.bodyFields['code_challenge'];
              expect(req.bodyFields['code_challenge_method'], 'S256');
              return send({'request_uri': 'urn:fixture:authorize'}, 201);
            case '/api/agent-auth/start':
              expect(jsonDecode(req.body), {'state': state, 'issuer': _issuer});
              return send({'pollToken': token}, 201);
            case '/api/agent-auth/poll':
              expect(header('authorization'), 'Bearer $token');
              return send({'state': state, 'iss': _issuer, 'code': 'approved'});
            case '/token':
              expect(header('dpop')?.split('.'), hasLength(3));
              expect(req.bodyFields['code'], 'approved');
              expect(
                sha256
                    .convert(utf8.encode(req.bodyFields['code_verifier']!))
                    .bytes,
                base64Url.decode(base64Url.normalize(challenge!)),
              );
              final normalized = utf8.decode(req.bodyBytes);
              expect(normalized, contains('grant_type=authorization_code'));
              return send({
                'sub': _did,
                'access_token': 'fixture',
                'scope': scopes,
                'token_type': 'DPoP',
              });
            case '/revoke':
              revoked++;
              expect(req.bodyFields['token'], 'fixture');
              return send({});
            case '/xrpc/com.atproto.repo.getRecord':
            case '/xrpc/com.atproto.repo.uploadBlob':
            case '/xrpc/com.atproto.repo.createRecord':
              expect(req.url.origin, _repo);
              expect(header('authorization'), 'DPoP fixture');
              expect(header('dpop')?.split('.'), hasLength(3));
          }
          if (req.url.path.endsWith('getRecord')) {
            return receipt == null
                ? send({'error': 'RecordNotFound'}, 400)
                : send(receipt!);
          }
          final blob = {
            r'$type': 'blob',
            'ref': {r'$link': fileCid(bytes)},
            'mimeType': 'application/octet-stream',
            'size': bytes.length,
          };
          if (req.url.path.endsWith('uploadBlob')) {
            uploads++;
            expect(req.bodyBytes, bytes);
            expect(header('content-type'), 'application/octet-stream');
            return send({'blob': blob});
          }
          if (!req.url.path.endsWith('createRecord'))
            fail('Unexpected route ${req.url}');
          commits++;
          final values = object(jsonDecode(req.body));
          expect(values['repo'], _did);
          expect(values['collection'], 'org.fixture.creation');
          expect(values['record']['assets'], [blob]);
          receipt = {
            'uri': 'at://$_did/org.fixture.creation/${values['rkey']}',
            'cid': CID
                .createFromBytes(
                  dagCborEncode(values['record']),
                  Multicodec.dagCbor,
                )
                .toString(),
          };
          return send({
            'error': 'Fixture lost the response after storing the record',
          }, 503);
        });
        addTearDown(transport.close);
        for (var i = 0; i < 2; i++) {
          final result = await publishAgentRecord(
            file.path,
            client: transport,
            gateway: gateway,
            publisher: publisher,
            check: false,
            clientUrl: metadata,
            handle: choose ? null : _did,
            resolver: _Identity(),
            pollInterval: Duration.zero,
            show: (url) => expect(url.origin, _issuer),
          );
          expect(result, receipt);
        }
        expect((uploads, commits, revoked), (1, 1, 2));
      },
    );
  }

  test('agent attachments stay within the record directory', () async {
    final folder = await Directory.systemTemp.createTemp(
      'livefire-publish-test-',
    );
    addTearDown(() => folder.delete(recursive: true));
    final file = await File('${folder.path}/record.json').writeAsString(
      r'{"$type":"org.fixture.creation","assets":[{"$file":"../texture.bin","mimeType":"application/octet-stream"}]}',
    );
    await expectLater(
      AgentRecord.read(file.path),
      throwsA(isA<PublishingException>()),
    );
  });
}
