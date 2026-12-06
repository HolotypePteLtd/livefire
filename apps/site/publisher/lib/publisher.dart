/// Publish a game to the Livefire hub from the developer's own identity.
///
/// A developer authorizes their own repository or unlocks a hosted account.
/// HubPublisher writes to that repository through the active credential.
///
/// Served as a static page (`tool/build.dart`). A loopback preview can use
/// `?node=` to select a local fixture; hosted builds use the configured node.
/// Every function returns its result as a JSON string (the page's JS and
/// the gauntlet `JSON.parse` it).
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:http/http.dart' as http;
import 'package:livefire_publishing/livefire_publishing.dart';
import 'package:livefire/livefire.dart';
import 'package:web/web.dart' as web;

import 'account.dart';
import 'browser_transport.dart';
import 'editor.dart';
import 'release_page.dart';

GuestPlayerSession? _session;
final _publicClient = ReleaseBrowserClient();
http.BaseClient _repositoryClient = _publicClient;
var _publisher = HubPublisher(client: _repositoryClient);
const _gatewayOrigin = String.fromEnvironment(
  'HUB_GATEWAY',
  defaultValue: defaultGateway,
);
const _assetDid = String.fromEnvironment(
  'HUB_ASSET_DID',
  defaultValue: defaultAssetDid,
);
final _gateway = Uri.parse(_gatewayOrigin);
ReleasePublisher _releases() => ReleasePublisher(
  ReleaseRepository(_who, _publicClient, _repositoryClient),
  gateway: _gateway,
  publisherOrigin: Uri.parse(Uri.base.origin),
  assetDid: _assetDid,
  client: _publicClient,
);
final _releasePage = ReleasePage(_gateway, _publicClient, _releases);
HubCredentials? _delegated;

/// The node this page talks to: `?node=<origin>`, else the page's own.
bool get _localPreview => const {
  'localhost',
  '127.0.0.1',
  '[::1]',
}.contains(web.window.location.hostname);

Uri get _node {
  const configured = String.fromEnvironment(
    'HUB_NODE',
    defaultValue: 'https://node.example.com',
  );
  final local = Uri.base.queryParameters['node'];
  if (_localPreview && local != null) {
    final target = Uri.parse(local);
    if (const {'localhost', '127.0.0.1', '::1'}.contains(target.host) &&
        const {'http', 'https'}.contains(target.scheme)) {
      return target;
    }
  }
  return Uri.parse(configured);
}

HubCredentials get _who {
  final delegated = _delegated;
  if (delegated != null) return delegated;
  final session = _session;
  if (session == null || !session.canWritePds) {
    throw StateError('Sign in to your publisher account first.');
  }
  return HubCredentials(
    did: session.did,
    pdsUrl: session.pdsUrl!,
    accessToken: session.pdsAccessJwt!,
  );
}

/// The public UI receives display fields. Only the loopback integration
/// fixture receives a token for writing its separate test verdict.
String _state() => jsonEncode({
  'did': _delegated?.did ?? _session?.did,
  'handle': _session?.handle,
  'pdsUrl': (_delegated?.pdsUrl ?? _session?.pdsUrl)?.toString(),
  if (_localPreview &&
      const {'localhost', '127.0.0.1', '::1'}.contains(_node.host))
    'accessToken': _session?.pdsAccessJwt,
  'canWritePds': _delegated != null || (_session?.canWritePds ?? false),
});

HubImage _image(Map<String, dynamic> json) => HubImage(
  base64Decode(json['base64'] as String),
  mimeType: json['mimeType'] as String? ?? 'image/png',
);

Future<JSString> publish(String payload) async {
  final json = jsonDecode(payload) as Map<String, dynamic>;
  final listing = GameListing(
    name: json['name'] as String,
    build: json['build'] is Map
        ? (
            uri: json['build']['uri'] as String,
            cid: json['build']['cid'] as String,
          )
        : null,
    tagline: json['tagline'] as String? ?? '',
    description: json['description'] as String? ?? '',
    playUrl: Uri.parse(json['playUrl'] as String),
    spectateUrl: json['spectateUrl'] == null
        ? null
        : Uri.parse(json['spectateUrl'] as String),
    icon: json['icon'] == null
        ? null
        : _image(json['icon'] as Map<String, dynamic>),
    screenshots: [
      for (final shot in json['screenshots'] as List? ?? const [])
        _image(shot as Map<String, dynamic>),
    ],
    tags: [for (final tag in json['tags'] as List? ?? const []) tag as String],
    players: json['players'] == null
        ? null
        : (
            min: (json['players'] as Map)['min'] as int,
            max: (json['players'] as Map)['max'] as int,
          ),
    version: json['version'] as String?,
    updatedAt: DateTime.now().toUtc(),
  );
  final fields = json['editCard'] == true
      ? {
          'name',
          'tagline',
          'playUrl',
          'tags',
          'build',
          'updatedAt',
          if (json['keepIcon'] != true) 'icon',
        }
      : null;
  final key = json['rkey'] as String?;
  final previous = json['expectedCid'] as String?;
  final result = listing.build == null
      ? await _publisher.publish(
          _who,
          listing,
          rkey: key,
          expectedCid: previous,
          updatedFields: fields,
        )
      : await _releases().publishListing(
          listing,
          game: key ?? tid(),
          expectedCid: previous,
          updatedFields: fields,
        );
  return jsonEncode({
    'uri': result.uri,
    'cid': result.cid,
    'rkey': result.rkey,
    'created': result.created,
  }).toJS;
}

Future<JSString> unpublish(String payload) async {
  final json = jsonDecode(payload) as Map<String, dynamic>;
  await _releases().unpublish(
    json['rkey'] as String,
    json['expectedCid'] as String?,
  );
  return jsonEncode({'ok': true}).toJS;
}

Future<JSString> publishActivity(String payload) async {
  final json = jsonDecode(payload) as Map<String, dynamic>;
  final result = await _publisher.publishActivity(
    _who,
    ActivityEvent(
      gameUri: json['gameUri'] as String,
      gameCid: json['gameCid'] as String,
      kind: json['kind'] as String? ?? 'result',
      title: json['title'] as String,
      detail: json['detail'] as String? ?? '',
      players: [
        for (final did in json['players'] as List? ?? const []) did as String,
      ],
      at: DateTime.now().toUtc(),
    ),
  );
  return jsonEncode({
    'uri': result.uri,
    'cid': result.cid,
    'rkey': result.rkey,
  }).toJS;
}

Future<JSString> list(String payload) async {
  final json = jsonDecode(payload) as Map<String, dynamic>;
  final directory = HubDirectory(_node);
  final page = await directory.games(
    tag: json['tag'] as String?,
    limit: json['limit'] as int? ?? 30,
    cursor: json['cursor'] as String?,
  );
  return jsonEncode({
    'items': [
      for (final game in page.items)
        {
          'uri': game.uri,
          'did': game.did,
          'rkey': game.rkey,
          'name': game.name,
          'playingNow': game.playingNow,
          'iconUrl': game.iconUrl?.toString(),
        },
    ],
    'cursor': page.nextCursor,
  }).toJS;
}

void main() {
  final api = JSObject();
  api.setProperty('node'.toJS, _node.origin.toJS);
  api.setProperty('publisherScope'.toJS, publisherOAuthScope.toJS);
  api.setProperty('buildCollection'.toJS, buildCollection.toJS);
  api.setProperty(
    'listPublished'.toJS,
    ((JSString payload) => (() async {
      final input = object(jsonDecode(payload.toDart));
      return jsonEncode(
        await _releases().repo.listings(cursor: input['cursor'] as String?),
      ).toJS;
    })().toJS).toJS,
  );
  api.setProperty(
    'gameUrl'.toJS,
    ((JSString kind, JSString did, JSString rkey) => gameUrl(
      _gateway,
      kind.toDart,
      did.toDart,
      rkey.toDart,
    ).toString().toJS).toJS,
  );
  api.setProperty(
    'downloadRelease'.toJS,
    ((JSString payload) => (() async {
      await _releasePage.download(payload.toDart);
      return '{}'.toJS;
    })().toJS).toJS,
  );
  api.setProperty(
    'useRepository'.toJS,
    ((JSString did, JSString origin, JSFunction fetch) {
      _useRepository(did.toDart, Uri.parse(origin.toDart), (
        url,
        method,
        type,
        bytes,
      ) {
        final response =
            fetch.callAsFunction(
                  null,
                  url.toString().toJS,
                  method.toJS,
                  type.toJS,
                  bytes,
                )
                as JSPromise<web.Response>;
        return response.toDart;
      });
    }).toJS,
  );
  api.setProperty('newKey'.toJS, (() => tid().toJS).toJS);
  api.setProperty('signOut'.toJS, _clearRepository.toJS);
  // The isolated hub gauntlet creates disposable accounts directly.
  if (_localPreview &&
      const {'127.0.0.1', 'localhost', '::1'}.contains(_node.host)) {
    api.setProperty(
      'ensure'.toJS,
      (() => (() async {
        _session = await LivefireIdentity(nodeUrl: _node).ensureGuest();
        return _state().toJS;
      })().toJS).toJS,
    );
  }
  api.setProperty(
    'publish'.toJS,
    ((JSString payload) => publish(payload.toDart).toJS).toJS,
  );
  api.setProperty(
    'unpublish'.toJS,
    ((JSString payload) => unpublish(payload.toDart).toJS).toJS,
  );
  api.setProperty(
    'publishActivity'.toJS,
    ((JSString payload) => publishActivity(payload.toDart).toJS).toJS,
  );
  api.setProperty(
    'list'.toJS,
    ((JSString payload) => list(payload.toDart).toJS).toJS,
  );
  api.setProperty('state'.toJS, (() => _state().toJS).toJS);
  globalContext['hub'] = api;
  web.document.dispatchEvent(web.CustomEvent('hub-ready'));
  PublisherAccounts(
    useRepository: (who, fetch) =>
        _useRepository(who.did, Uri.parse(who.pds.origin), fetch),
    clearRepository: _clearRepository,
    onSignedIn: (account) => PublisherEditor(
      account: account,
      node: _node,
      gateway: _gateway,
      releasePage: _releasePage,
      repository: () => _releases().repo,
      publish: (draft) async =>
          object(jsonDecode((await publish(jsonEncode(draft))).toDart)),
      unpublish: (draft) async =>
          object(jsonDecode((await unpublish(jsonEncode(draft))).toDart)),
    ).mount(),
  ).mount();
}

void _useRepository(String did, Uri target, AuthorizedFetch fetch) {
  _session = null;
  _delegated = HubCredentials.delegated(did: did, pdsUrl: target);
  _repositoryClient = RepositoryBrowserClient(target, fetch);
  _publisher = HubPublisher(client: _repositoryClient);
}

void _clearRepository() {
  _session = null;
  _delegated = null;
  _repositoryClient = _publicClient;
  _publisher = HubPublisher(client: _repositoryClient);
}
