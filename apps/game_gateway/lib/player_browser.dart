import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

typedef Message = Map<String, Object?>;

@JS('Object.is')
external bool sameWindow(JSAny? source, JSAny? target);

Message? messageData(JSAny? data) {
  final value = data.dartify();
  return value is Map ? Map<String, Object?>.from(value) : null;
}

void listen(
  web.EventTarget target,
  String type,
  FutureOr<void> Function(web.Event) handle,
) {
  target.addEventListener(
    type,
    ((web.Event event) => unawaited(Future.sync(() => handle(event)))).toJS,
  );
}

void send(web.MessagePort port, Message message) =>
    port.postMessage(message.jsify());

@JS('Error')
extension type PlayerError._(JSObject _) implements JSObject {
  external factory PlayerError(String message);
  external set status(int? value);
  external set requestId(String? value);
  external set current(JSAny? value);
}

@JS('Promise')
extension type _Promise._(JSObject _) implements JSObject {
  external factory _Promise(JSFunction execute);
}

/// Use native Promise rejection values for the public game API.
JSObject gamePromise(Future<JSAny?> Function() action) => _Promise(
  ((JSFunction resolve, JSFunction reject) {
    unawaited(() async {
      try {
        resolve.callAsFunction(null, await action());
      } catch (error) {
        reject.callAsFunction(null, switch (error) {
          GameFailure failure =>
            PlayerError(failure.message)
              ..status = failure.status
              ..requestId = failure.requestId
              ..current = failure.current?.jsify(),
          _ => PlayerError(error.toString()),
        });
      }
    }());
  }).toJS,
);

class GameFailure implements Exception {
  const GameFailure(this.message, {this.status, this.requestId, this.current});
  final String message;
  final int? status;
  final String? requestId;
  final Message? current;
  @override
  String toString() => message;
}

const storageAreas = ['localStorage', 'sessionStorage'];

Map<String, String> readEntries(Object? raw) => {
  if (raw is List)
    for (final row in raw)
      if (row is List &&
          row.length == 2 &&
          row[0] is String &&
          row[1] is String)
        row[0] as String: row[1] as String,
};

int storageSize(Map<String, String> entries) => entries.entries.fold(
  0,
  (sum, entry) => sum + entry.key.length + entry.value.length,
);

String? stringProperty(JSObject? object, String key) {
  final value = object?.getProperty<JSAny?>(key.toJS);
  return value.isA<JSString>() ? (value as JSString).toDart : null;
}
