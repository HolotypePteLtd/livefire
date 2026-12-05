import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'hub_publisher.dart';
import 'release_http.dart' as net;
import 'release_manifest.dart';

class ReleaseRepository {
  ReleaseRepository(this.credentials, this.publicClient, this.authorized)
    : hub = HubPublisher(client: authorized);
  final HubCredentials credentials;
  String get did => credentials.did;
  Uri get pds => credentials.pdsUrl;
  final http.Client publicClient, authorized;
  final HubPublisher hub;
  String uri(String collection, String key) => 'at://$did/$collection/$key';

  Future<Json?> read(String collection, String key) async {
    final endpoint = pds
        .resolve('/xrpc/com.atproto.repo.getRecord')
        .replace(
          queryParameters: {'repo': did, 'collection': collection, 'rkey': key},
        );
    final row = await net.readJson(authorized, endpoint, missing: true);
    if (row != null &&
        (row['uri'] != uri(collection, key) ||
            !validRecordCid(row['cid']) ||
            object(row['value'])[r'$type'] != collection)) {
      throw const net.PublishingException('Unexpected repository record.');
    }
    return row;
  }

  Future<Json> listings({String? cursor}) async {
    final endpoint = pds
        .resolve('/xrpc/com.atproto.repo.listRecords')
        .replace(
          queryParameters: {
            'repo': did,
            'collection': catalogCollection,
            'limit': '50',
            'cursor': ?cursor,
          },
        );
    final page = (await net.readJson(publicClient, endpoint))!;
    final rows = page['records'];
    if (rows is! List ||
        rows.length > 50 ||
        (page['cursor'] != null && page['cursor'] is! String)) {
      throw const net.PublishingException('Invalid list of published games.');
    }
    final prefix = 'at://$did/$catalogCollection/';
    final listings = <Json>[];
    for (final row in rows.whereType<Json>()) {
      final address = row['uri'], value = row['value'];
      if (address is! String ||
          !address.startsWith(prefix) ||
          !validRecordCid(row['cid']) ||
          value is! Json ||
          value[r'$type'] != catalogCollection) {
        continue;
      }
      final key = address.substring(prefix.length);
      final url = value['playUrl'];
      final playable = url is String ? Uri.tryParse(url) : null;
      if (!isTid(key) ||
          playable == null ||
          playable.scheme != 'https' ||
          !playable.hasAuthority ||
          playable.host.isEmpty ||
          playable.userInfo.isNotEmpty) {
        continue;
      }
      listings.add({...row, 'key': key, 'url': playable.toString()});
    }
    return {'records': listings, 'cursor': page['cursor']};
  }

  Future<Json> upload(Uint8List bytes) =>
      hub.uploadBuildFile(credentials, bytes);

  Future<Json> saveBuild(String key, Json manifest) =>
      hub.saveBuild(credentials, key, manifest);

  Future<Json> writeAssetGrant(
    String key, {
    Json? record,
    String? previous,
  }) async {
    const collection = grantCollection;
    final method = record == null ? 'deleteRecord' : 'createRecord';
    final req = net.request(
      'POST',
      pds.resolve('/xrpc/com.atproto.repo.$method'),
      headers: {
        if (credentials.accessToken.isNotEmpty)
          'authorization': 'Bearer ${credentials.accessToken}',
      },
      body: {
        'repo': did,
        'collection': collection,
        'rkey': key,
        'record': ?record,
        'swapRecord': ?previous,
      },
    );
    final response = await net.response(
      authorized,
      req,
      timeout: const Duration(seconds: 65),
      max: 128 * 1024,
    );
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final code = net.decode(response)?['error'];
      final conflict =
          response.statusCode == 409 ||
          {'InvalidSwap', 'RecordAlreadyExists'}.contains(code);
      throw net.PublishingException(
        conflict
            ? 'The repository changed. Check status before retrying.'
            : 'Repository write failed (HTTP ${response.statusCode}).',
        status: response.statusCode,
      );
    }
    if (method == 'deleteRecord') return {};
    final row = net.decode(response);
    if (row == null ||
        row['uri'] != uri(collection, key) ||
        !validRecordCid(row['cid'])) {
      throw const net.PublishingException(
        'The repository returned an unexpected write result.',
      );
    }
    return row;
  }
}
