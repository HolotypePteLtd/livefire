import 'dart:typed_data';

import 'package:livefire/engine.dart';
import 'package:test/test.dart';

/// One triangle sitting on the ground, normal straight up.
const triangle = [
  WorldMeshVertex(x: 0, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
  WorldMeshVertex(x: 1000, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
  WorldMeshVertex(x: 0, y: 0, z: 1000, nx: 0, ny: 10000, nz: 0),
];
const triangleIndices = [0, 1, 2];

void main() {
  group('WorldMesh codec (format v1, little-endian)', () {
    test('encodes the documented byte layout exactly', () {
      final bytes = Uint8List.fromList(
        WorldMesh.encode(triangle, triangleIndices),
      );
      expect(bytes.length, 12 + 3 * 12 + 3 * 2);
      expect(String.fromCharCodes(bytes.sublist(0, 4)), 'OFM1');
      final data = ByteData.sublistView(bytes);
      expect(data.getUint32(4, Endian.little), 3);
      expect(data.getUint32(8, Endian.little), 3);
      // Vertex 0: position mm, normal *10000 — both int16 LE.
      expect(data.getInt16(12, Endian.little), 0);
      expect(data.getInt16(12 + 8, Endian.little), 10000);
      // Indices follow the vertices.
      expect(data.getUint16(12 + 36, Endian.little), 0);
      expect(data.getUint16(12 + 38, Endian.little), 1);
      expect(data.getUint16(12 + 40, Endian.little), 2);
    });

    test('round-trips vertices, indices and triCount', () {
      final bytes = WorldMesh.encode(triangle, triangleIndices);
      final mesh = WorldMesh.decode(bytes);
      expect(mesh.vertices, hasLength(3));
      expect(mesh.indices, triangleIndices);
      expect(mesh.triCount, 1);
      final v = mesh.vertices[1];
      expect(v.x, 1000);
      expect(v.ny, 10000);

      // Negative fields survive (two's-complement int16).
      final odd = WorldMesh.encode(
        [
          const WorldMeshVertex(
              x: -32768, y: 32767, z: -1, nx: -10000, ny: 1, nz: -32768),
          ...triangle,
        ],
        [0, 1, 2, 1, 2, 0],
      );
      final decoded = WorldMesh.decode(odd);
      expect(decoded.vertices.first.x, -32768);
      expect(decoded.vertices.first.y, 32767);
      expect(decoded.vertices.first.nz, -32768);
      expect(decoded.triCount, 2);
    });

    test('rejects malformed blobs with specific reasons', () {
      void rejects(List<int> bytes, String because) {
        expect(() => WorldMesh.decode(bytes),
            throwsA(isA<WorldMeshException>().having(
                (e) => e.message, 'message', contains(because))),
            reason: because);
      }

      rejects([], 'shorter than its header');
      rejects([0x4F, 0x46, 0x4D, 0x31], 'shorter than its header');
      // Wrong magic.
      rejects(
        [0x4F, 0x46, 0x4D, 0x30, 0, 0, 0, 0, 0, 0, 0, 0],
        'magic',
      );
      // Counts that do not match the length.
      final good = WorldMesh.encode(triangle, triangleIndices);
      final inflated = Uint8List.fromList(good)
        ..[4] = 9; // vertexCount 9 instead of 3
      rejects(inflated, 'does not match its counts');
      // indexCount not a multiple of 3 — hand-crafted (the encoder
      // refuses to produce one): valid header claiming 2 indices.
      final jagged = <int>[
        ...'OFM1'.codeUnits,
        3, 0, 0, 0, // vertexCount 3
        2, 0, 0, 0, // indexCount 2
        // Three vertices, 12 bytes each: x,y,z (mm) then the normal.
        for (final v in triangle) ...[
          v.x & 0xFF, (v.x >> 8) & 0xFF,
          v.y & 0xFF, (v.y >> 8) & 0xFF,
          v.z & 0xFF, (v.z >> 8) & 0xFF,
          v.nx & 0xFF, (v.nx >> 8) & 0xFF,
          v.ny & 0xFF, (v.ny >> 8) & 0xFF,
          v.nz & 0xFF, (v.nz >> 8) & 0xFF,
        ],
        0, 0, 1, 0, // two uint16 indices
      ];
      rejects(jagged, 'multiple of 3');
      // Index out of bounds.
      rejects(
        WorldMesh.encode(triangle, [0, 1, 3]),
        'out of bounds',
      );
      // No triangles at all.
      rejects(
        WorldMesh.encode(const [], const []),
        'no triangles',
      );
    });

    test('encode refuses values it cannot represent (no wraparound)', () {
      expect(
        () => WorldMesh.encode(
          [
            const WorldMeshVertex(
                x: 32768, y: 0, z: 0, nx: 0, ny: 10000, nz: 0),
          ],
          [0, 0, 0],
        ),
        throwsA(isA<WorldMeshException>()),
      );
      expect(
        () => WorldMesh.encode(triangle, [0, 1, 65536]),
        throwsA(isA<WorldMeshException>()),
      );
    });
  });
}
