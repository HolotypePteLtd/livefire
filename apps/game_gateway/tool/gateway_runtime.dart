import 'dart:js_interop';

import 'package:livefire_hosting/livefire_hosting.dart';
import 'package:web/web.dart' as web;

import '../lib/src/archive.dart';
import '../lib/src/gateway.dart';
import '../lib/src/invoke.dart' as invoke;
import '../lib/src/shared_room.dart';

@JS('__livefireModule')
external set _module(JSObject value);

@JSExport()
class _Runtime {
  JSObject archive(ArchiveDatabase database, int limit) =>
      createJSInteropWrapper(ReleaseArchive(database, limit));

  JSPromise<web.Response> room(web.Request req, RoomStorage storage) =>
      hostPromise(() => roomRequest(req, storage));

  JSPromise<web.Response> workerRoute(invoke.WorkerInvocation args) =>
      hostPromise(() => invoke.workerRoute(args));

  JSPromise<web.Response> fetch(web.Request request, HostEnv env) =>
      hostPromise(() => Gateway(env).fetch(request));
}

void main() => _module = createJSInteropWrapper(_Runtime());
