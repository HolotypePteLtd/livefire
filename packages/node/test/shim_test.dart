// ignore_for_file: deprecated_export_use
import 'package:rooms_node/rooms_node.dart';
import 'package:test/test.dart';

void main() {
  test('rooms_node shim still re-exports package:livefire_node/livefire_node.dart', () {
    expect(const [startNode, NodeConfig], everyElement(isNotNull));
  });
}
