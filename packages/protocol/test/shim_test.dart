// ignore_for_file: deprecated_export_use
import 'package:protocol/protocol.dart';
import 'package:test/test.dart';

void main() {
  test('protocol shim still re-exports package:livefire/engine.dart', () {
    expect(const [RoomHub, MemoryTransportPair, WireStateCodec], everyElement(isNotNull));
  });
}
