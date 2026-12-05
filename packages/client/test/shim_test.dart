// ignore_for_file: deprecated_export_use
import 'package:client/client.dart';
import 'package:test/test.dart';

void main() {
  test('client shim still re-exports package:livefire/livefire.dart', () {
    expect(const [RoomClient, PlaybackClock], everyElement(isNotNull));
  });
}
