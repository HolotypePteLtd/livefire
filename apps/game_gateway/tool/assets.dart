import 'dart:js_interop';

import 'package:livefire_hosting/asset_upload.dart';
import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

import '../lib/src/asset_credentials.dart';

@JS('__livefireModule')
external set _module(JSObject value);

void main() {
  _module =
      ((web.Request request, HostEnv env, [JSArray<JSString>? segments]) =>
              hostPromise(
                () => AssetUploads(env, assetToken).handle(request, [
                  for (final value in segments?.toDart ?? <JSString>[])
                    value.toDart,
                ]),
              ))
          .toJS;
}
