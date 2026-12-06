import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'release_manifest.dart';

class PublishingException implements Exception {
  const PublishingException(this.message, {this.detail, this.status});
  final String message;
  final Json? detail;
  final int? status;
  @override
  String toString() => message;
}

String message(Object error) => switch (error) {
  PublishingException(:final message) => message,
  FormatException(:final message) => message,
  StateError(:final message) => message,
  _ => error.toString(),
};

http.Request request(
  String method,
  Uri url, {
  Map<String, String> headers = const {},
  Object? body,
}) {
  final result = http.Request(method, url)
    ..followRedirects = false
    ..headers.addAll(headers);
  if (body is List<int>) result.bodyBytes = body;
  if (body is Map) {
    result.headers['content-type'] = 'application/json';
    result.bodyBytes = utf8.encode(jsonEncode(body));
  }
  return result;
}

Future<http.Response> response(
  http.Client client,
  http.BaseRequest req, {
  Duration timeout = const Duration(seconds: 12),
  int max = 640 * 1024,
}) => (() async {
  final stream = await client.send(req);
  final bytes = BytesBuilder(copy: false);
  await for (final chunk in stream.stream) {
    if (bytes.length + chunk.length > max) {
      throw const PublishingException('Response exceeds its size limit.');
    }
    bytes.add(chunk);
  }
  return http.Response.bytes(
    bytes.takeBytes(),
    stream.statusCode,
    headers: stream.headers,
    request: req,
  );
})().timeout(timeout);

Json? decode(http.Response response) {
  try {
    final value = jsonDecode(utf8.decode(response.bodyBytes));
    return value is Json ? value : null;
  } on FormatException {
    return null;
  }
}

Future<Json?> readJson(
  http.Client client,
  Uri uri, {
  bool missing = false,
  String method = 'GET',
  Map<String, String> headers = const {},
  Object? body,
  Duration timeout = const Duration(seconds: 12),
}) async {
  final reply = await response(
    client,
    request(method, uri, headers: headers, body: body),
    timeout: timeout,
  );
  final payload = decode(reply);
  if (missing &&
      (reply.statusCode == 404 ||
          reply.statusCode == 400 && payload?['error'] == 'RecordNotFound')) {
    return null;
  }
  if (reply.statusCode < 200 || reply.statusCode >= 300 || payload == null) {
    throw PublishingException(
      'Request failed (HTTP ${reply.statusCode}) at ${uri.path}.',
      status: reply.statusCode,
    );
  }
  return payload;
}
