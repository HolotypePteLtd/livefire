import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

import '../lib/src/directory_cards.dart';

@JS('__livefireModule')
external set _module(JSObject value);

void main() {
  _module = ((web.URL url, [JSFunction? read]) => hostPromise(
    () async => (await renderDirectory(
      Uri.parse(url.href),
      read == null
          ? null
          : (api, options) async =>
                await hostResult(
                      read.callAsFunction(
                        null,
                        web.URL(api.toString()),
                        options,
                      ),
                    )
                    as web.Response,
    )).toJS,
  )).toJS;
}
