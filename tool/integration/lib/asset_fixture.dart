import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:livefire/livefire.dart';
import 'package:web/web.dart' as web;

import 'harness.dart';

export 'package:livefire_publishing/livefire_publishing.dart'
    show buildCollection, catalogCollection, grantCollection;

typedef Json = Map<String, Object?>;

class AssetFixture {
  AssetFixture._(
    this.owner,
    this.repository,
    this.rules,
    this._assetUpload,
    this._gateway,
    this.assetServiceDid,
    this.assetNode,
    this.assetPds,
  );

  final String owner;
  final String repository;
  final JSObject rules;
  final JSAny? _assetUpload;
  final JSObject _gateway;
  final String assetServiceDid;
  final String assetNode;
  final String assetPds;

  final db = Database();
  final records = <String, Json>{};
  final blobs = <String, Uint8List>{};
  int assetWrites = 0;
  int codeWrites = 0;
  late final Json env;

  static Future<AssetFixture> open(
    String owner,
    String repository, {
    String? assetServiceDid,
    String assetNode = 'https://node.example.com',
    String assetPds = 'https://pds.example.com',
  }) async {
    final rules = await node.load('apps/game_gateway/build/release_rules.mjs');
    final assets = await node.load('apps/game_gateway/build/assets.mjs');
    final gateway = await node.load('apps/game_gateway/worker.mjs');
    final fixture = AssetFixture._(
      owner,
      repository,
      rules,
      assets.get('default'),
      gateway.get('default').object,
      assetServiceDid ?? rules.get('assetServiceDid').text,
      assetNode,
      assetPds,
    );
    await fixture._install();
    return fixture;
  }

  String uri(String did, String collection, String key) =>
      'at://$did/$collection/$key';

  Json? loadRecord(web.URL url) =>
      records[uri(
        url.searchParams.get('repo')!,
        url.searchParams.get('collection')!,
        url.searchParams.get('rkey')!,
      )];

  Future<String> fileCid(Uint8List bytes) async =>
      (await rules.invoke('fileCid', [bytes]).settle).text;
  Future<String> planKey(String did, List<Json> files) async =>
      (await rules.invoke('assetPlanKey', [did, files]).settle).text;
  Future<String> buildKey(Json build) async =>
      (await rules.invoke('manifestKey', [build, assetServiceDid]).settle).text;
  Future<String> tokenHash(String secret) async =>
      (await rules.invoke('sha256Hex', [secret]).settle).text;

  Future<Json> row(
    String repo,
    String collection,
    String key,
    Json value,
  ) async {
    final address = uri(repo, collection, key);
    final cid = (await fileCid(
      _utf8(jsonEncode(value)),
    )).replaceFirst('bafkrei', 'bafyrei');
    return records[address] = {'uri': address, 'cid': cid, 'value': value};
  }

  Future<Json> blob(
    String did,
    Uint8List bytes, [
    String type = 'application/octet-stream',
  ]) async {
    final cid = await fileCid(bytes);
    blobs['$did/$cid'] = bytes;
    if (did == assetServiceDid) {
      assetWrites++;
    } else {
      codeWrites++;
    }
    return {
      r'$type': 'blob',
      'ref': {r'$link': cid},
      'size': bytes.length,
      'mimeType': type,
    };
  }

  Future<web.Response> upload(web.Request request) async =>
      (await _assetUpload.call([
            request,
            env,
            Uri.parse(
              request.url,
            ).pathSegments.skip(2).where((part) => part.isNotEmpty).toList(),
          ]).settle)
          as web.Response;

  Future<web.Response> play(web.Request request) async =>
      (await _gateway.invoke('fetch', [request, env]).settle) as web.Response;

  Future<void> _install() async {
    db.exec(node.readRepo('apps/site/migrations/0003_asset_uploads.sql'));
    final key = Es256KeyPair.generate();
    final publicKey = await importSigningKey(key.publicJwk);
    env = {
      'ASSET_DID': assetServiceDid,
      'ASSET_PDS_ORIGIN': assetPds,
      'ASSET_NODE_ORIGIN': assetNode,
      'ASSET_SIGNING_KEY': jsonEncode(key.privateJwk),
      'PUBLISHERS': db.d1,
    };
    node.mockFetch((url, init) async {
      final method = url.pathname.split('.').last;
      if (url.host == owner.substring('did:web:'.length) ||
          url.host == 'plc.directory') {
        final did = url.host == 'plc.directory' ? assetServiceDid : owner;
        return json(didDocument(did, did == owner ? repository : assetPds));
      }
      if (url.origin == assetNode) {
        if (url.pathname == '/ident/nonce') return json({'nonce': 'fixture'});
        equal(url.pathname, '/ident/recover');
        final body = inputJson(init);
        equal(body['did'], assetServiceDid);
        expect(await verifySignature(publicKey, body['assertion'] as String));
        return json({
          'did': assetServiceDid,
          'pdsUrl': assetPds,
          'accessJwt': 'fixture-service',
        });
      }
      expect({repository, assetPds}.contains(url.origin), url.href);
      if (method == 'getRecord') {
        final current = loadRecord(url);
        return current == null
            ? json({'error': 'RecordNotFound'}, 400)
            : json(current);
      }
      if (method == 'getBlob') {
        final did = url.searchParams.get('did');
        equal(url.origin, did == owner ? repository : assetPds);
        final stored = blobs['$did/${url.searchParams.get('cid')}'];
        return stored == null ? status(404) : response(stored);
      }
      equal(url.origin, assetPds);
      equal(
        init.get('headers').object.get('Authorization').text,
        'Bearer fixture-service',
      );
      if (method == 'uploadBlob') {
        return json({
          'blob': await blob(assetServiceDid, init.get('body').bytes),
        });
      }
      equal(method, 'createRecord');
      final body = inputJson(init);
      equal(body['repo'], assetServiceDid);
      final collection = body['collection'] as String;
      final key = body['rkey'] as String;
      if (records.containsKey(uri(assetServiceDid, collection, key))) {
        return json({'error': 'RecordAlreadyExists'}, 400);
      }
      return json(
        await row(assetServiceDid, collection, key, body['record'] as Json),
      );
    });
  }
}

Uint8List _utf8(String value) => Uint8List.fromList(utf8.encode(value));
