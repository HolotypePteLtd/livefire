import 'dart:convert';
import 'dart:typed_data';

import 'package:atproto/atproto.dart' as atp;
import 'package:atproto_core/atproto_core.dart' as core;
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

  atp.ATProto _atp(
    http.Client client, {
    bool authenticated = false,
    Duration timeout = const Duration(seconds: 12),
    int max = 640 * 1024,
  }) {
    final protocol = pds.scheme == 'http'
        ? core.Protocol.http
        : core.Protocol.https;
    Future<http.Response> getClient(
      Uri url, {
      Map<String, String>? headers,
    }) => net.response(
      client,
      net.request('GET', url, headers: headers ?? const {}),
      timeout: timeout,
      max: max,
    );
    Future<http.Response> postClient(
      Uri url, {
      Map<String, String>? headers,
      Object? body,
      Encoding? encoding,
    }) {
      final req = net.request('POST', url, headers: headers ?? const {});
      if (body is List<int>) {
        req.bodyBytes = body;
      } else if (body is String) {
        req.body = body;
      }
      return net.response(client, req, timeout: timeout, max: max);
    }

    if (authenticated && credentials.accessToken.isNotEmpty) {
      return atp.ATProto.fromSession(
        core.Session(
          did: did,
          handle: '',
          accessJwt: credentials.accessToken,
          refreshJwt: '',
        ),
        protocol: protocol,
        service: pds.authority,
        getClient: getClient,
        postClient: postClient,
      );
    }
    return atp.ATProto.anonymous(
      protocol: protocol,
      service: pds.authority,
      getClient: getClient,
      postClient: postClient,
    );
  }

  Future<Json?> read(String collection, String key) async {
    try {
      final res = await _atp(authorized, authenticated: true).repo.getRecord(
        repo: did,
        collection: collection,
        rkey: key,
      );
      final address = res.data.uri.toString();
      final cid = res.data.cid;
      final value = res.data.value;
      if (address != uri(collection, key) ||
          !validRecordCid(cid) ||
          value[r'$type'] != collection) {
        throw const net.PublishingException('Unexpected repository record.');
      }
      return {'uri': address, 'cid': cid, 'value': value};
    } on core.XRPCException catch (error) {
      final status = error.response.status.code;
      if (status == 404 ||
          (status == 400 && error.response.data.error == 'RecordNotFound')) {
        return null;
      }
      throw net.PublishingException(
        'Request failed (HTTP $status) at /xrpc/com.atproto.repo.getRecord.',
        status: status,
      );
    } on FormatException {
      throw const net.PublishingException('Unexpected repository record.');
    }
  }

  Future<Json> listings({String? cursor}) async {
    try {
      final res = await _atp(publicClient).repo.listRecords(
        repo: did,
        collection: catalogCollection,
        limit: 50,
        cursor: cursor,
      );
      final rows = res.data.records;
      if (rows.length > 50) {
        throw const net.PublishingException('Invalid list of published games.');
      }
      final prefix = 'at://$did/$catalogCollection/';
      final listings = <Json>[];
      for (final row in rows) {
        final address = row.uri.toString();
        final value = row.value;
        if (!address.startsWith(prefix) ||
            !validRecordCid(row.cid) ||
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
        listings.add({
          'uri': address,
          'cid': row.cid,
          'value': value,
          'key': key,
          'url': playable.toString(),
        });
      }
      return {'records': listings, 'cursor': res.data.cursor};
    } on core.XRPCException catch (error) {
      final status = error.response.status.code;
      throw net.PublishingException(
        'Request failed (HTTP $status) at /xrpc/com.atproto.repo.listRecords.',
        status: status,
      );
    } on FormatException {
      throw const net.PublishingException('Invalid list of published games.');
    }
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
    final client = _atp(
      authorized,
      authenticated: true,
      timeout: const Duration(seconds: 65),
      max: 128 * 1024,
    );
    try {
      if (record == null) {
        await client.repo.deleteRecord(
          repo: did,
          collection: collection,
          rkey: key,
          swapRecord: previous,
        );
        return {};
      }
      final res = await client.repo.createRecord(
        repo: did,
        collection: collection,
        rkey: key,
        record: record,
      );
      final address = res.data.uri.toString();
      final cid = res.data.cid;
      if (address != uri(collection, key) || !validRecordCid(cid)) {
        throw const net.PublishingException(
          'The repository returned an unexpected write result.',
        );
      }
      return {'uri': address, 'cid': cid};
    } on core.XRPCException catch (error) {
      final status = error.response.status.code;
      final code = error.response.data.error;
      final conflict =
          status == 409 ||
          const {'InvalidSwap', 'RecordAlreadyExists'}.contains(code);
      throw net.PublishingException(
        conflict
            ? 'The repository changed. Check status before retrying.'
            : 'Repository write failed (HTTP $status).',
        status: status,
      );
    } on FormatException {
      throw const net.PublishingException(
        'The repository returned an unexpected write result.',
      );
    }
  }
}
