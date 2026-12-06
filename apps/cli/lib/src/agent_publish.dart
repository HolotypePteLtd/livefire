import 'dart:async';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart';

import 'agent_record.dart';
import 'repository.dart';

const agentPublisherOrigin = String.fromEnvironment(
  'LIVEFIRE_AGENT_PUBLISHER',
  defaultValue: 'https://publish.example.com',
);
const agentGatewayOrigin = String.fromEnvironment(
  'LIVEFIRE_AGENT_GATEWAY',
  defaultValue: 'https://games.example.com',
);

final _clientPath = RegExp(
  r'^/b/(?:[a-z2-7]{24}|did:web:[a-z0-9.-]{1,253})/[a-f0-9]{32}/agent/oauth-client\.json$',
);
const _defaultProvider = 'https://bsky.social';

class _HandoffState implements OAuthStateStore {
  _HandoffState(this.chooseAccount);
  final bool chooseAccount;
  OAuthContext? current;

  @override
  Future<void> set(String key, OAuthContext context) async {
    current = chooseAccount ? context.copyWith(expectedSub: null) : context;
  }

  @override
  Future<OAuthContext?> find(String key) async =>
      current?.state == key ? current : null;

  @override
  Future<void> delete(String key) async {
    if (current?.state == key) current = null;
  }
}

class _AccountChooser implements IdentityResolver {
  @override
  Future<ResolvedIdentity> resolve(String identity) async {
    // The provider will select the account. Resolve the returned DID before
    // sending any repository request, and verify its authorization server.
    if (identity != _defaultProvider) throw StateError('Unexpected provider.');
    return const ResolvedIdentity(did: '', handle: '', pds: _defaultProvider);
  }
}

bool _sameIssuer(String? left, String right) =>
    left?.replaceFirst(RegExp(r'/$'), '') ==
    right.replaceFirst(RegExp(r'/$'), '');

bool _covers(String allowed, List<String> required) =>
    required.every(allowed.split(RegExp(r'\s+')).contains);

Future<OAuthClientMetadata> _metadata(
  http.Client client,
  Uri gateway,
  Uri url,
  List<String> scopes,
) async {
  if (!url.isScheme('https') ||
      url.origin != gateway.origin ||
      url.userInfo.isNotEmpty ||
      url.hasQuery ||
      url.hasFragment ||
      !_clientPath.hasMatch(url.path)) {
    throw const PublishingException(
      'Use the release-specific client URL from Livefire.',
    );
  }
  final reply = await response(client, request('GET', url), max: 8192);
  if (reply.statusCode != 200) {
    throw PublishingException(
      'Release metadata returned HTTP ${reply.statusCode}.',
    );
  }
  final value = OAuthClientMetadata.fromJson(object(decode(reply)));
  final callback = gateway.resolve('/api/agent-auth/callback').toString();
  if (value.clientId != url.toString() ||
      value.redirectUris.length != 1 ||
      value.redirectUris.single != callback ||
      value.tokenEndpointAuthMethod != 'none' ||
      !value.dpopBoundAccessTokens ||
      !value.grantTypes.contains('authorization_code') ||
      !_covers(value.scope, scopes)) {
    throw const PublishingException(
      'The release client does not declare the required publisher permissions.',
    );
  }
  return value.copyWith(scope: scopes.join(' '));
}

Future<Json> _approval(
  http.Client client,
  Uri publisher,
  OAuthContext state,
  Uri authorize,
  FutureOr<void> Function(Uri) show,
  Duration pollInterval,
) async {
  final start = publisher.resolve('/api/agent-auth/start');
  final chosen = await readJson(
    client,
    start,
    method: 'POST',
    body: {'state': state.state, 'issuer': state.issuer},
  );
  final token = chosen?['pollToken'];
  if (token is! String || !RegExp(r'^[0-9a-f]{64}$').hasMatch(token)) {
    throw const PublishingException('Invalid browser handoff.');
  }
  await show(authorize);
  final poll = publisher.resolve('/api/agent-auth/poll');
  final until = DateTime.now().add(const Duration(minutes: 10));
  while (DateTime.now().isBefore(until)) {
    await Future<void>.delayed(pollInterval);
    final http.Response reply;
    try {
      reply = await response(
        client,
        request('POST', poll, headers: {'authorization': 'Bearer $token'}),
        max: 8192,
      );
    } on TimeoutException {
      continue;
    } on http.ClientException {
      continue;
    }
    if (reply.statusCode == 202 ||
        reply.statusCode == 429 ||
        reply.statusCode >= 500) {
      continue;
    }
    if (reply.statusCode != 200) break;
    final result = decode(reply);
    if (result?['state'] != state.state) {
      throw const PublishingException(
        'Browser approval did not match the request.',
      );
    }
    if (result?['error'] != null) {
      throw const PublishingException('Browser approval was declined.');
    }
    if (result?['code'] is! String ||
        result?['iss'] is! String ||
        !_sameIssuer(result?['iss'] as String?, state.issuer!)) {
      throw const PublishingException('Invalid browser approval.');
    }
    return result!;
  }
  throw const PublishingException(
    'Browser approval expired. Run the command again.',
  );
}

Future<Json> publishAgentRecord(
  String file, {
  required http.Client client,
  required Uri gateway,
  required Uri publisher,
  required bool check,
  required Uri? clientUrl,
  required String? handle,
  required FutureOr<void> Function(Uri) show,
  IdentityResolver? resolver,
  Duration pollInterval = const Duration(seconds: 2),
}) async {
  final record = await AgentRecord.read(file);
  final scopes = record.scopes;
  if (check && clientUrl == null) return {'checked': true, 'scopes': scopes};
  if (clientUrl == null)
    throw const PublishingException(
      'Supply --client from the game instructions.',
    );
  final metadata = await _metadata(client, gateway, clientUrl, scopes);
  if (check) return {'checked': true, 'scopes': scopes};

  final address = handle?.trim().replaceFirst(RegExp(r'^@'), '') ?? '';
  final chooseAccount = address.isEmpty;
  final identities = resolver ?? HttpIdentityResolver(httpClient: client);
  final state = _HandoffState(chooseAccount);
  final sessions = InMemoryOAuthSessionStore();
  final oauth = OAuthClient(
    metadata,
    httpClient: client,
    stateStore: state,
    sessionStore: sessions,
    identityResolver: chooseAccount ? _AccountChooser() : identities,
  );
  final link = await oauth
      .authorize(chooseAccount ? _defaultProvider : address)
      .timeout(const Duration(seconds: 45));
  final context = state.current!;
  final result = await _approval(
    client,
    publisher,
    context,
    link,
    show,
    pollInterval,
  );
  final callback = Uri.parse(metadata.redirectUris.single).replace(
    queryParameters: {
      for (final key in ['state', 'iss', 'code']) key: result[key] as String,
    },
  );
  var session = await oauth
      .callback(callback.toString())
      .timeout(const Duration(seconds: 45));
  final owner = session.sub;
  try {
    if (!validDid(owner) ||
        session.tokenType.toLowerCase() != 'dpop' ||
        !_covers(session.scope, scopes)) {
      throw const PublishingException(
        'The account did not grant the required repository permissions.',
      );
    }
    if (chooseAccount) {
      final identity = await identities.resolve(owner);
      final resource = Uri.parse(
        identity.pds,
      ).resolve('/.well-known/oauth-protected-resource');
      final servers = (await readJson(
        client,
        resource,
      ))?['authorization_servers'];
      if (identity.did != owner ||
          servers is! List ||
          !servers.whereType<String>().any(
            (issuer) => _sameIssuer(issuer, session.issuer),
          )) {
        throw const PublishingException(
          'The selected account did not verify with its provider.',
        );
      }
      session = OAuthSession.fromJson({
        ...session.toJson(),
        'pds': identity.pds,
      });
      await sessions.set(owner, session);
    }
    final manager = OAuthSessionManager(oauth, sub: owner);
    final authorized = PublisherTransport(
      client,
      manager,
      owner,
      authorizeReads: true,
      requiredScopes: scopes,
    );
    return await record.publish(authorized, Uri.parse(session.pds), owner);
  } finally {
    await oauth
        .revoke(await sessions.find(owner) ?? session)
        .timeout(
          const Duration(seconds: 8),
          onTimeout: () => sessions.delete(owner),
        );
  }
}
