import 'dart:js_interop';

import 'asset_checks.dart';
import 'gateway_checks.dart';
import 'harness.dart';
import 'publisher_atproto.dart';
import 'publisher_ui.dart';
import 'site_checks.dart';
import 'worker_browser.dart';

@JS('__livefireModule')
external set _entry(JSFunction callback);

void main() {
  _entry = ((JSObject api, JSArray<JSString> arguments) {
    node = Node(api);
    return _checks(arguments.toDart.map((arg) => arg.toDart).toList()).toJS;
  }).toJS;
}

Future<JSAny?> _checks(List<String> arguments) async {
  switch (arguments) {
    case []:
    case ['server']:
      await siteChecks();
      await gatewayChecks();
      await assetChecks();
    case ['publisher-ui', ...final urls] when urls.length <= 1:
      publisherUi(urls.firstOrNull);
    case ['publisher-oauth', ...final urls] when urls.length <= 1:
      publisherAtproto(urls.firstOrNull);
    case ['worker-player']:
      workerBrowser(realtime: false);
    case ['room-player']:
      workerBrowser(realtime: true);
    default:
      throw ArgumentError(
        'Use server, publisher-ui [URL], or publisher-oauth [URL], worker-player, or room-player [Wasm file].',
      );
  }
  return null;
}
