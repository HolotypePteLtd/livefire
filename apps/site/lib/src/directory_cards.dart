import 'dart:convert';
import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

const _escape = HtmlEscape(
  HtmlEscapeMode(escapeLtGt: true, escapeQuot: true, escapeApos: true),
);
String _html(Object? text) => _escape.convert(text?.toString() ?? '');

String? _link(Object? raw) {
  if (raw is! String) return null;
  final url = Uri.tryParse(raw);
  if (url == null ||
      !['http', 'https'].contains(url.scheme) ||
      url.host.isEmpty ||
      url.userInfo.isNotEmpty)
    return null;
  return (url.path.isEmpty ? url.replace(path: '/') : url).toString();
}

String _filterLink(String tag, [String cursor = '']) =>
    tag.isEmpty && cursor.isEmpty
    ? '/'
    : _html(
        Uri(
          path: '/',
          queryParameters: {
            if (tag.isNotEmpty) 'tag': tag,
            if (cursor.isNotEmpty) 'cursor': cursor,
          },
        ),
      );

String _card(HostJson game, HostJson record, String play, bool featured) {
  final name = _html(record['name']), watch = _link(record['spectateUrl']);
  final screenshots = game['screenshots'];
  final artwork =
      _link(screenshots is List ? screenshots.firstOrNull : null) ??
      _link(game['iconUrl']);
  final tags = record['tags'];
  final players = hostObject(record['players']), active = game['playingNow'];
  final min = players?['min'], max = players?['max'];
  final details = [
    if (min is int && max is int) '${min == max ? min : '$min–$max'} players',
    if (active is num && active > 0) '$active playing now',
  ];
  final tagList = tags is List
      ? [
          for (final raw in tags.take(5).whereType<String>())
            '<li><a href="${_filterLink(raw)}" aria-label="Browse games tagged ${_html(raw)}">${_html(raw)}</a></li>',
        ].join()
      : '';
  final tagline = record['tagline'];
  final description = tagline is String && tagline.isNotEmpty
      ? tagline
      : record['description'];
  return [
    '<article class="game${featured ? ' feature' : ''}${artwork == null ? '' : ' has-art'}"><div class="game-info">',
    if (tagList.isNotEmpty)
      '<ul class="tags" aria-label="Game genres">$tagList</ul>',
    '<h2>$name</h2>',
    if (description is String && description.isNotEmpty)
      '<p>${_html(description)}</p>',
    '<div class="game-actions"><a class="button play-button" href="${_html(play)}">Play $name</a>',
    if (watch != null)
      '<a class="watch" href="${_html(watch)}">Watch $name</a>',
    '</div>',
    if (details.isNotEmpty)
      '<p class="game-meta">${details.map(_html).join(' · ')}</p>',
    '</div>',
    if (artwork != null)
      '<div class="game-art"><img src="${_html(artwork)}" alt="" ${featured ? 'fetchpriority="high"' : 'loading="lazy"'} referrerpolicy="no-referrer"></div>',
    '</article>',
  ].join();
}

String _crop(String value, int max) =>
    value.length > max ? value.substring(0, max) : value;

typedef DirectoryReader =
    Future<web.Response> Function(Uri url, web.RequestInit options);

Future<String> renderDirectory(Uri url, [DirectoryReader? fetch]) async {
  final tag = _crop((url.queryParameters['tag'] ?? '').trim(), 24);
  final cursor = _crop(url.queryParameters['cursor'] ?? '', 512);
  final params = {
    'limit': '24',
    if (tag.isNotEmpty) 'tag': tag,
    if (cursor.isNotEmpty) 'cursor': cursor,
  };
  try {
    final api = url.resolve('/api/games').replace(queryParameters: params);
    final options = web.RequestInit(
      signal: web.AbortSignal.timeout(6500),
      redirect: 'manual',
    );
    final reply = fetch == null
        ? await hostFetch(api.toString(), options).toDart
        : await fetch(api, options);
    if (!reply.ok) throw StateError('Catalog unavailable.');
    final results = hostObject(jsonDecode((await reply.text().toDart).toDart))!;
    final items = results['items'] as List;
    final cards = <String>[];
    for (final item in items) {
      final game = hostObject(item), record = hostObject(game?['record']);
      final href = _link(record?['playUrl']);
      if (href == null || record?['name'] is! String || record?['name'] == '')
        continue;
      cards.add(
        _card(
          game!,
          record!,
          href,
          tag.isEmpty && cursor.isEmpty && cards.isEmpty,
        ),
      );
    }
    final explanation = tag.isEmpty
        ? 'More games'
        : 'Games tagged <strong>${_html(tag)}</strong>';
    final empty = tag.isEmpty
        ? 'There are no games on this page.'
        : 'There are no published games with this tag.';
    final next = results['cursor'];
    return [
      if (tag.isNotEmpty || cursor.isNotEmpty)
        '<p class="filter-state">$explanation · <a href="/">See all games</a></p>',
      if (cards.isEmpty)
        '<p class="notice">$empty</p>'
      else
        '<div class="game-grid">${cards.join()}</div>',
      if (next is String && next.isNotEmpty && next != cursor)
        '<a class="more-games" href="${_filterLink(tag, next)}">More games</a>',
    ].join();
  } catch (_) {
    return '<p class="notice" role="status">The game directory is temporarily unavailable. '
        '<a href="${_filterLink(tag, cursor)}">Try again</a>.</p>';
  }
}
