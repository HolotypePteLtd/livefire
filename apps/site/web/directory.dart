import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'package:livefire_site/src/directory_cards.dart';

Future<void> main() async {
  final directory = web.document.querySelector('[data-directory]');
  if (directory == null || directory.hasAttribute('data-rendered')) return;
  final url = Uri.parse(web.window.location.href);
  String html;
  try {
    final api = url
        .resolve('/api/games')
        .replace(queryParameters: directoryQueryParams(url));
    final reply = await web.window.fetch(api.toString().toJS).toDart;
    if (!reply.ok) throw StateError('Catalog unavailable.');
    final raw = jsonDecode((await reply.text().toDart).toDart);
    html = renderDirectoryFromJson(url, Map<String, Object?>.from(raw as Map));
  } catch (_) {
    html = directoryErrorHtml(url);
  }
  (directory as JSObject).setProperty('innerHTML'.toJS, html.toJS);
}
