import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import '../lib/src/directory_cards.dart';

Future<void> main() async {
  // The directory also works when the site is served by a static host.
  final directory = web.document.querySelector('[data-directory]');
  if (directory == null || directory.hasAttribute('data-rendered')) return;
  final html = await renderDirectory(Uri.parse(web.window.location.href));
  // renderDirectory escapes catalog text and only renders validated HTTP links.
  (directory as JSObject).setProperty('innerHTML'.toJS, html.toJS);
}
