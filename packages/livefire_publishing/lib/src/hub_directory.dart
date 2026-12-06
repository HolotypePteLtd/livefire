import 'dart:convert';

import 'package:http/http.dart' as http;

import 'catalog.dart';
import 'hub_publisher.dart' show HubException;

/// One page of a directory listing.
final class HubPage<T> {
  const HubPage(this.items, {this.nextCursor});
  final List<T> items;
  final String? nextCursor;
  bool get hasMore => nextCursor != null;
}

/// A game as the hub directory lists it: the developer's record plus what
/// the node adds — the blob URLs for its images and how many players are in
/// its rooms right now. The record itself stays in the developer's repo.
final class HubGame {
  const HubGame({
    required this.did,
    required this.rkey,
    required this.uri,
    required this.cid,
    required this.record,
    required this.iconUrl,
    required this.screenshotUrls,
    required this.playingNow,
    required this.indexedAt,
  });

  final String did, rkey, uri, cid;
  final GameRecord record;
  final Uri? iconUrl;
  final List<Uri> screenshotUrls;
  final int playingNow;
  final DateTime indexedAt;

  String get name => record.name;
  List<String> get tags => record.tags;

  factory HubGame.fromJson(Map<String, dynamic> json) => HubGame(
    did: json['did'] as String,
    rkey: json['rkey'] as String,
    uri: json['uri'] as String,
    cid: json['cid'] as String,
    record: GameListing.fromRecord(json['record'] as Map<String, dynamic>),
    iconUrl: json['iconUrl'] == null
        ? null
        : Uri.parse(json['iconUrl'] as String),
    screenshotUrls: [
      for (final url in json['screenshots'] as List? ?? const [])
        Uri.parse(url as String),
    ],
    playingNow: json['playingNow'] as int? ?? 0,
    indexedAt: DateTime.parse(json['indexedAt'] as String),
  );
}

/// One entry of the hub's recent-activity feed: a game published or
/// unpublished, a result, anything a game's service account reports.
final class ActivityItem {
  const ActivityItem({
    required this.at,
    required this.kind,
    required this.title,
    required this.detail,
    required this.players,
    required this.uri,
    this.gameDid,
    this.gameRkey,
    this.gameName,
    this.spectateUrl,
  });

  final DateTime at;

  /// `publish`, `unpublish`, or `activity` (the shared envelope).
  final String kind;
  final String title, detail;
  final List<String> players;

  /// The record this item was indexed from (`at://…`).
  final String uri;
  final String? gameDid, gameRkey, gameName;
  final Uri? spectateUrl;

  factory ActivityItem.fromJson(Map<String, dynamic> json) => ActivityItem(
    at: DateTime.parse(json['at'] as String),
    kind: json['kind'] as String,
    title: json['title'] as String,
    detail: json['detail'] as String? ?? '',
    players: [
      for (final did in json['players'] as List? ?? const []) did as String,
    ],
    uri: json['uri'] as String,
    gameDid: json['gameDid'] as String?,
    gameRkey: json['gameRkey'] as String?,
    gameName: json['gameName'] as String?,
    spectateUrl: json['spectateUrl'] == null
        ? null
        : Uri.parse(json['spectateUrl'] as String),
  );
}

/// Reads a Livefire node's hub directory over HTTP — the same public
/// endpoints the hub page uses.
final class HubDirectory {
  HubDirectory(Uri nodeUrl, {http.Client? client})
    : _base = nodeUrl.replace(path: '/', query: '', fragment: ''),
      _http = client ?? http.Client();

  final Uri _base;
  final http.Client _http;

  void close() => _http.close();

  /// Games in publication order (newest first), optionally one tag.
  Future<HubPage<HubGame>> games({
    String? tag,
    int limit = 30,
    String? cursor,
  }) async => HubPage([
    for (final game in await _list('/v1/games', {
      'tag': ?tag,
      'limit': '$limit',
      'cursor': ?cursor,
    }))
      HubGame.fromJson(game),
  ], nextCursor: _cursor);

  /// One game; null once its record was deleted (the directory keeps a
  /// tombstone, which it does not hand out as a game).
  Future<HubGame?> game(String did, String rkey) async {
    final response = await _http.get(
      _base.resolve(
        '/v1/games/${Uri.encodeComponent(did)}/${Uri.encodeComponent(rkey)}',
      ),
    );
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw _failure(response);
    return HubGame.fromJson(_decode(response)['game'] as Map<String, dynamic>);
  }

  /// Recent activity across every game the node has seen.
  Future<HubPage<ActivityItem>> activity({
    int limit = 30,
    String? cursor,
  }) async => HubPage([
    for (final item in await _list('/v1/activity', {
      'limit': '$limit',
      'cursor': ?cursor,
    }))
      ActivityItem.fromJson(item),
  ], nextCursor: _cursor);

  String? _cursor;

  Future<List<Map<String, dynamic>>> _list(
    String path,
    Map<String, String> query,
  ) async {
    final response = await _http.get(
      _base.resolve(path).replace(queryParameters: query),
    );
    if (response.statusCode != 200) throw _failure(response);
    final body = _decode(response);
    _cursor = body['cursor'] as String?;
    return [
      for (final item in body['items'] as List? ?? const [])
        item as Map<String, dynamic>,
    ];
  }

  static Map<String, dynamic> _decode(http.Response response) {
    try {
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } on FormatException {
      throw HubException(
        'The node returned malformed JSON.',
        status: response.statusCode,
      );
    }
  }

  static HubException _failure(http.Response response) {
    final body = response.statusCode == 200 ? null : _decode(response);
    final error = body?['error'];
    return HubException(
      'The node refused the request (${response.statusCode}).',
      status: response.statusCode,
      code: error is Map ? error['code'] as String? : null,
    );
  }
}
