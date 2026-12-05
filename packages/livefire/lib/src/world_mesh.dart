/// Mesh blob codec for the shared-world demo (`WorldLayout`'s library
/// doc has the spec): format v1, little-endian —
///
/// - magic `"OFM1"` (4 bytes),
/// - uint32 vertexCount, uint32 indexCount,
/// - vertexCount x {int16 x,y,z (mm, plot-local), int16 nx,ny,nz
///   (unit normal * 10000)},
/// - indexCount x uint16 (vertex indices; indexCount % 3 == 0).
///
/// OFM2 uses the same layout with magic "OFM2" and two additional
/// uint16 fields per vertex for normalized atlas UVs (top-left origin).
///
/// triCount = indexCount / 3. Pure Dart, shared with the client; the
/// node decodes uploads to validate them (`decode` throws
/// [WorldMeshException] on anything malformed), the client encodes.
library;

import 'dart:typed_data';

/// Why a mesh blob was rejected.
class WorldMeshException implements Exception {
  const WorldMeshException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// One mesh vertex: position in millimetres (plot-local), normal as a
/// unit vector scaled by 10000 (all int16 on the wire).
class WorldMeshVertex {
  const WorldMeshVertex({
    required this.x,
    required this.y,
    required this.z,
    required this.nx,
    required this.ny,
    required this.nz,
    this.u,
    this.v,
  });

  final int x, y, z, nx, ny, nz;

  /// OFM2 atlas UVs in unsigned normalized 16-bit units, origin top left.
  final int? u, v;
}

/// A decoded mesh: vertices + triangle indices.
class WorldMesh {
  WorldMesh({required this.vertices, required this.indices})
    : assert(indices.length % 3 == 0);

  final List<WorldMeshVertex> vertices;
  final List<int> indices;

  int get triCount => indices.length ~/ 3;

  /// Encodes to the wire format. Throws [WorldMeshException] when a
  /// value cannot be represented (int16 vertex/normal fields, uint16
  /// indices) so callers never emit silent wraparound.
  static List<int> encode(List<WorldMeshVertex> vertices, List<int> indices) {
    if (indices.length % 3 != 0) {
      throw const WorldMeshException('indexCount must be a multiple of 3');
    }
    if (vertices.length > 0xFFFFFFFF || indices.length > 0xFFFFFFFF) {
      throw const WorldMeshException('too many vertices or indices');
    }
    final bytes = BytesBuilder();
    void u8(int v) => bytes.addByte(v);
    void u16(int v) {
      if (v < 0 || v > 0xFFFF) {
        throw const WorldMeshException('uint16 field out of range');
      }
      u8(v & 0xFF);
      u8((v >> 8) & 0xFF);
    }

    void u32(int v) {
      u8(v & 0xFF);
      u8((v >> 8) & 0xFF);
      u8((v >> 16) & 0xFF);
      u8((v >> 24) & 0xFF);
    }

    void i16(int v) {
      if (v < -0x8000 || v > 0x7FFF) {
        throw const WorldMeshException('int16 field out of range');
      }
      u16(v & 0xFFFF);
    }

    u8(0x4F); // 'O'
    u8(0x46); // 'F'
    u8(0x4D); // 'M'
    final textured = vertices.isNotEmpty && vertices.first.u != null;
    u8(textured ? 0x32 : 0x31);
    u32(vertices.length);
    u32(indices.length);
    for (final v in vertices) {
      i16(v.x);
      i16(v.y);
      i16(v.z);
      i16(v.nx);
      i16(v.ny);
      i16(v.nz);
      if ((v.u != null) != textured || (v.v != null) != textured) {
        throw const WorldMeshException('incomplete vertex UV');
      }
      if (textured) {
        u16(v.u!);
        u16(v.v!);
      }
    }
    for (final index in indices) {
      u16(index);
    }
    return bytes.toBytes();
  }

  /// Decodes and validates: exact magic, exact byte length for the
  /// declared counts, indexCount % 3 == 0, every index within
  /// [0, vertexCount), and at least one triangle. Throws
  /// [WorldMeshException] with a specific message otherwise.
  static WorldMesh decode(List<int> input) {
    const headerSize = 12;
    if (input.length < headerSize) {
      throw const WorldMeshException('mesh blob shorter than its header');
    }
    if (input[0] != 0x4F ||
        input[1] != 0x46 ||
        input[2] != 0x4D ||
        (input[3] != 0x31 && input[3] != 0x32)) {
      throw const WorldMeshException('mesh blob magic is not OFM1 or OFM2');
    }
    final data = ByteData.sublistView(
      input is Uint8List ? input : Uint8List.fromList(input),
    );
    final vertexCount = data.getUint32(4, Endian.little);
    final indexCount = data.getUint32(8, Endian.little);
    final stride = input[3] == 0x32 ? 16 : 12;
    final expected = headerSize + vertexCount * stride + indexCount * 2;
    if (input.length != expected) {
      throw WorldMeshException(
        'mesh blob length ${input.length} does not match its counts '
        '(expected $expected)',
      );
    }
    if (indexCount % 3 != 0) {
      throw const WorldMeshException('indexCount must be a multiple of 3');
    }
    if (indexCount == 0 || vertexCount == 0) {
      throw const WorldMeshException('mesh blob has no triangles');
    }
    var offset = headerSize;
    final vertices = <WorldMeshVertex>[];
    for (var v = 0; v < vertexCount; v++) {
      vertices.add(
        WorldMeshVertex(
          x: data.getInt16(offset, Endian.little),
          y: data.getInt16(offset + 2, Endian.little),
          z: data.getInt16(offset + 4, Endian.little),
          nx: data.getInt16(offset + 6, Endian.little),
          ny: data.getInt16(offset + 8, Endian.little),
          nz: data.getInt16(offset + 10, Endian.little),
          u: stride == 16 ? data.getUint16(offset + 12, Endian.little) : null,
          v: stride == 16 ? data.getUint16(offset + 14, Endian.little) : null,
        ),
      );
      offset += stride;
    }
    final indices = <int>[];
    for (var t = 0; t < indexCount; t++) {
      final index = data.getUint16(offset, Endian.little);
      if (index >= vertexCount) {
        throw WorldMeshException(
          'mesh index $index is out of bounds (vertexCount $vertexCount)',
        );
      }
      indices.add(index);
      offset += 2;
    }
    return WorldMesh(vertices: vertices, indices: indices);
  }
}
