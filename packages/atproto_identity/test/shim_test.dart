// ignore_for_file: deprecated_export_use
import 'package:rooms_atproto/rooms_atproto.dart';
import 'package:test/test.dart';

void main() {
  test('rooms_atproto shim still re-exports package:livefire/atproto.dart', () {
    expect(const [AtprotoAccountManager, NodeAuthClient], everyElement(isNotNull));
  });
}
