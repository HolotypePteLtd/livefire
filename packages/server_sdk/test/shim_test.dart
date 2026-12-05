// ignore_for_file: deprecated_export_use
import 'package:server_sdk/server_sdk.dart';
import 'package:test/test.dart';

void main() {
  test('server_sdk shim still re-exports package:livefire_server/livefire_server.dart', () {
    expect(const [RoomServer, RoomsListener, NodeStore], everyElement(isNotNull));
  });
}
