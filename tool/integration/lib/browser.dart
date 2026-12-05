import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'harness.dart';

class Browser {
  Browser._(this.raw);
  final JSObject raw;

  static Future<Browser> open() async {
    final chromium = node.api
        .invoke('playwright')
        .object
        .get('chromium')
        .object;
    final driver = await chromium.invoke('launch', [
      {'channel': node.env('CHROME_CHANNEL') ?? 'chrome', 'headless': true},
    ]).settle;
    return Browser._(driver.object);
  }

  Future<BrowserContext> context([
    Map<String, Object?> options = const {},
  ]) async =>
      BrowserContext((await raw.invoke('newContext', [options]).settle).object);

  Future<void> close() async => raw.invoke('close').settle;
}

class BrowserContext {
  BrowserContext(this.raw);
  final JSObject raw;
  Future<Page> page() async =>
      Page((await raw.invoke('newPage').settle).object);
  Future<void> route(
    String pattern,
    Future<JSAny?> Function(BrowserRoute) handler,
  ) async {
    await raw.invoke('route', [
      pattern,
      ((JSObject route) => _handleRoute(route, handler).toJS).toJS,
    ]).settle;
  }

  Future<JSAny?> _handleRoute(
    JSObject raw,
    Future<JSAny?> Function(BrowserRoute) handler,
  ) async {
    try {
      return await handler(BrowserRoute(raw));
    } catch (error, stack) {
      throw StateError('$error\n$stack');
    }
  }

  Future<void> initScript(String script) async =>
      raw.invoke('addInitScript', [script]).settle;

  Future<JSAny?> get(String url) =>
      raw.get('request').object.invoke('get', [url]).settle;

  Future<void> clipboardFor(String origin) async =>
      raw.invoke('grantPermissions', [
        ['clipboard-read', 'clipboard-write'],
        {'origin': origin},
      ]).settle;
}

class BrowserRoute {
  BrowserRoute(this.raw);
  final JSObject raw;
  late final JSObject _request = raw.invoke('request').object;
  late final Uri url = Uri.parse(_request.invoke('url').text);
  String get method => _request.invoke('method').text;
  Map<String, String> get headers =>
      Map<String, String>.from(_request.invoke('headers').dartify() as Map);
  String? get postData => _request.invoke('postData')?.text;
  Uint8List? get postBytes => _request.invoke('postDataBuffer')?.bytes;
  Map<String, dynamic> get postJson =>
      jsonDecode(postData!) as Map<String, dynamic>;
  Future<JSAny?> proceed() => raw.invoke('continue').settle;
  Future<JSAny?> abort() => raw.invoke('abort').settle;

  Future<JSAny?> fulfill(Map<String, Object?> options) =>
      raw.invoke('fulfill', [options]).settle;
  Future<JSAny?> send(
    Object? data, {
    int code = 200,
    Map<String, String>? headers,
  }) => fulfill({
    'json': data,
    'status': code,
    if (headers != null) 'headers': headers,
  });
  Future<JSAny?> relay(web.Response response) async {
    final headers = <String, String>{};
    (response.headers as JSObject).invoke('forEach', [
      ((String value, String name) {
        headers[name] = value;
      }).toJS,
    ]);
    return fulfill({
      'status': response.status,
      'headers': headers,
      'body': node.api.invoke('buffer', [await response.readBytes()]),
    });
  }
}

class BrowserFind {
  BrowserFind(this.raw);
  final JSObject raw;

  Locator locator(String selector) =>
      Locator(raw.invoke('locator', [selector]).object);
  Locator text(String text, {bool? exact}) => Locator(
    raw.invoke('getByText', [
      text,
      {if (exact != null) 'exact': exact},
    ]).object,
  );
  Locator label(String text) =>
      Locator(raw.invoke('getByLabel', [text]).object);
  Locator role(String role, {String? name, bool? exact}) => Locator(
    raw.invoke('getByRole', [
      role,
      {if (name != null) 'name': name, if (exact != null) 'exact': exact},
    ]).object,
  );

  Future<JSAny?> evaluate(String expression, [Object? arg]) =>
      raw.invoke('evaluate', [
        node.api.invoke('expression', [expression]),
        arg,
      ]).settle;
  Future<void> waitFor(String expression, [Object? arg]) async =>
      raw.invoke('waitForFunction', [
        node.api.invoke('expression', [expression]),
        arg,
      ]).settle;
}

class Page extends BrowserFind {
  Page(super.raw);
  BrowserFind frame(String selector) =>
      BrowserFind(raw.invoke('frameLocator', [selector]).object);
  BrowserFind get innerFrame {
    final frames = raw.invoke('frames') as JSArray<JSObject>;
    return BrowserFind(
      frames.toDart.firstWhere((frame) => frame.invoke('parentFrame') != null),
    );
  }

  Future<void> go(String url) async => raw.invoke('goto', [url]).settle;
  Future<void> reload() async => raw.invoke('reload').settle;
  Future<void> fill(String selector, String value) =>
      locator(selector).fill(value);
  Future<void> click(String selector) => locator(selector).click();
  Future<void> check(String selector) => locator(selector).check();
  Future<String> value(String selector) async =>
      (await locator(selector).raw.invoke('inputValue').settle).text;
  Future<String> title() async => (await raw.invoke('title').settle).text;
  String get url => raw.invoke('url').text;

  Future<void> viewport(int width, int height) async =>
      raw.invoke('setViewportSize', [
        {'width': width, 'height': height},
      ]).settle;
  Future<void> capture(String? path, {bool fullPage = false}) async {
    if (path != null)
      await raw.invoke('screenshot', [
        {'path': path, 'fullPage': fullPage},
      ]).settle;
  }

  void errors(List<String> errors) {
    raw.invoke('on', [
      'pageerror',
      ((JSObject error) {
        errors.add(error.get('message').text);
      }).toJS,
    ]);
  }
}

class Locator {
  Locator(this.raw);
  final JSObject raw;

  Future<void> wait({int? timeout}) async => raw.invoke('waitFor', [
    {if (timeout != null) 'timeout': timeout},
  ]).settle;
  Future<void> click() async => raw.invoke('click').settle;
  Future<void> fill(String value) async => raw.invoke('fill', [value]).settle;
  Future<void> check() async => raw.invoke('check').settle;
  Future<void> select(String value) async =>
      raw.invoke('selectOption', [value]).settle;
  Future<void> files(Object value) async =>
      raw.invoke('setInputFiles', [value]).settle;
  Future<int> count() async => (await raw.invoke('count').settle).integer;
  Future<String> text() async => (await raw.invoke('innerText').settle).text;
  Future<bool> hidden() async => (await raw.invoke('isHidden').settle).boolean;
  Future<bool> disabled() async =>
      (await raw.invoke('isDisabled').settle).boolean;
  Future<bool> checked() async =>
      (await raw.invoke('isChecked').settle).boolean;
  Future<List<String>> allText() async =>
      (await raw.invoke('allTextContents').settle as JSArray<JSString>).toDart
          .map((text) => text.toDart)
          .toList();
}

Uri localAddress(String? url) {
  final address = Uri.parse(url ?? 'http://127.0.0.1:8899');
  if (address.host != '127.0.0.1' || address.scheme != 'http') {
    throw ArgumentError(
      'Use the loopback publisher build at http://127.0.0.1.',
    );
  }
  return address;
}
