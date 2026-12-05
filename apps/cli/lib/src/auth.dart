import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:atproto_oauth/atproto_oauth.dart';
import 'package:http/http.dart' as http;
import 'package:livefire/atproto.dart'
    show AtprotoAccountManager, OAuthLoopback;

import 'package:livefire_publishing/livefire_publishing.dart'
    show publisherOAuthScope;

const scope = publisherOAuthScope;
final clientId = AtprotoAccountManager.clientIdForScope(scope);

class SessionFile implements OAuthSessionStore {
  SessionFile(this.file);
  final File file;

  Future<OAuthSession?> read() async {
    if (!await file.exists()) return null;
    final session = OAuthSession.fromJson(
      jsonDecode(await file.readAsString()) as Map<String, dynamic>,
    );
    if (session.clientId != clientId ||
        session.tokenType.toLowerCase() != 'dpop' ||
        !scope.split(' ').every(session.scope.split(' ').contains)) {
      throw StateError(
        'Run livefire login again to approve publishing access.',
      );
    }
    return session;
  }

  @override
  Future<OAuthSession?> find(String sub) async {
    final session = await read();
    return session?.sub == sub ? session : null;
  }

  @override
  Future<void> set(String sub, OAuthSession session) async {
    if (sub != session.sub ||
        !scope.split(' ').every(session.scope.split(' ').contains)) {
      throw StateError(
        'Approve the game publishing permissions in your browser.',
      );
    }
    final staging = await file.parent.createTemp('.oauth-');
    try {
      final candidate = File('${staging.path}/session.json');
      await candidate.writeAsString(jsonEncode(session.toJson()), flush: true);
      await candidate.rename(file.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  @override
  Future<void> delete(String sub) async {
    if (await find(sub) != null) await file.delete();
  }
}

OAuthClient oauth(
  SessionFile store,
  Uri redirect, {
  OAuthStateStore? states,
  required http.Client transport,
  IdentityResolver? resolver,
  bool allowPrivateNetwork = false,
}) => OAuthClient(
  OAuthClientMetadata(
    clientId: clientId,
    clientName: 'Livefire CLI',
    clientUri: 'http://localhost',
    applicationType: 'native',
    redirectUris: [redirect.toString()],
    scope: scope,
    responseTypes: ['code'],
    grantTypes: ['authorization_code', 'refresh_token'],
    tokenEndpointAuthMethod: 'none',
  ),
  httpClient: transport,
  identityResolver: resolver,
  allowPrivateNetwork: allowPrivateNetwork,
  stateStore: states,
  sessionStore: store,
);

Future<OAuthSession> login(
  SessionFile store,
  String handle, {
  OAuthClient Function(Uri, OAuthStateStore)? clientFactory,
  required FutureOr<void> Function(Uri) open,
  required http.Client transport,
}) async {
  final states = InMemoryOAuthStateStore();
  final callback = await OAuthLoopback.open(
    applicationName: 'Livefire CLI',
    accept: (uri) async {
      final state = await states.find(uri.queryParameters['state']!);
      final issuer = uri.queryParameters['iss']!;
      return state?.issuer?.replaceFirst(RegExp(r'/$'), '') ==
          issuer.replaceFirst(RegExp(r'/$'), '');
    },
  );
  try {
    final client =
        clientFactory?.call(callback.redirectUri, states) ??
        oauth(
          store,
          callback.redirectUri,
          states: states,
          transport: transport,
        );
    final url = await client.authorize(handle.replaceFirst(RegExp(r'^@'), ''));
    await open(url);
    return await client.callback(
      (await callback.callback.timeout(const Duration(minutes: 5))).toString(),
    );
  } finally {
    await callback.close();
  }
}

Map<String, String> identity(OAuthSession session) => {
  'did': session.sub,
  'pds': session.pds,
};
