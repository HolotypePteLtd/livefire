import 'dart:convert';

import 'package:http/http.dart' as http;

/// Client for the node's control plane. Keep its service key on the backend.
class ControlPlaneClient {
  ControlPlaneClient(this.baseUrl, this.apiKey, {http.Client? httpClient})
    : _client = httpClient ?? http.Client();

  final String baseUrl;
  final String apiKey;
  final http.Client _client;
  Uri? _bound;

  Uri get base => _bound ??= Uri.parse(baseUrl);
  set base(Uri value) => _bound = value;

  Future<Map<String, dynamic>> createRoom(
    String template,
    Map<String, dynamic> config, {
    Map<String, dynamic> extra = const {},
  }) => _send(
    'POST',
    '/v1/rooms',
    body: {'template': template, 'config': config, ...extra},
  );

  Future<Map<String, dynamic>> mintToken(
    String roomId, {
    bool creator = false,
  }) =>
      _send('POST', '${_roomPath(roomId)}/tokens', body: {'creator': creator});

  Future<Map<String, dynamic>> listRooms({int? limit}) =>
      _send('GET', limit == null ? '/v1/rooms' : '/v1/rooms?limit=$limit');

  Future<Map<String, dynamic>> room(String roomId) =>
      _send('GET', _roomPath(roomId));

  Future<void> deleteRoom(String roomId) async {
    await _send('DELETE', _roomPath(roomId));
  }

  void close() => _client.close();

  static String _roomPath(String id) => '/v1/rooms/${Uri.encodeComponent(id)}';

  Future<Map<String, dynamic>> _send(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    final request = http.Request(method, base.resolve(path));
    request.headers['Authorization'] = 'Bearer $apiKey';
    if (body != null) {
      request.headers['Content-Type'] = 'application/json';
      request.body = jsonEncode(body);
    }
    final response = await http.Response.fromStream(
      await _client.send(request),
    );
    if (response.statusCode >= 400) {
      throw http.ClientException(
        '$method $path -> ${response.statusCode}: ${response.body}',
        request.url,
      );
    }
    return response.body.isEmpty
        ? {}
        : jsonDecode(response.body) as Map<String, dynamic>;
  }
}
