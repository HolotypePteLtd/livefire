// ignore_for_file: deprecated_export_use
import 'package:physics_react3d/physics_react3d.dart';
import 'package:test/test.dart';

void main() {
  test('physics_react3d shim still re-exports package:livefire_node/react3d.dart', () {
    expect(const [React3dPhysicsBackend, PhysicsBackend], everyElement(isNotNull));
  });
}
