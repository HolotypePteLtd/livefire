import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

extension type Ui(JSObject _) implements web.HTMLElement {
  bool get isHidden => hasAttribute('hidden');
  set isHidden(bool hidden) {
    if (hidden) {
      setAttribute('hidden', '');
    } else {
      removeAttribute('hidden');
    }
  }

  external String get value;
  external set value(String value);
  external bool get checked;
  external set checked(bool value);
  external set disabled(bool value);
  external set readOnly(bool value);
  external set href(String value);
  external String get href;
  external set src(String value);
  external void select();
  external void setCustomValidity(String message);
}

Ui el(String id) => Ui(web.document.getElementById(id)!);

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

void replaceChildren(web.Element parent, Iterable<web.Node> children) {
  parent.textContent = '';
  for (final child in children) {
    parent.appendChild(child);
  }
}
