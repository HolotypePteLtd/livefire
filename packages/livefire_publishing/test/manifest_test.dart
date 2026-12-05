import 'package:livefire_publishing/livefire_publishing.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:test/test.dart';

void main() {
  test('asset grants use the existing canonical order and key', () {
    final cid = fileCid(utf8.encode('example!'));
    final plan = [
      {'size': 8, 'cid': cid, 'path': 'textures/z.png'},
      {'path': 'textures/A.png', 'cid': cid, 'size': 8},
    ];
    expect(
      assetPlanKey('did:web:studio.example.com', plan),
      '6d4043502e7594dedc1df6366174ef4fb1d0637b45fa39851d0b7c43c2942b5c',
    );
    expect(
      () => assetPlan([
        ...plan,
        {'path': 'copy.png', 'cid': cid, 'size': 7},
      ]),
      throwsFormatException,
    );
  });

  test(
    'release digest agrees with the gateway for split releases and sorted capabilities',
    () {
      final cid = fileCid(utf8.encode('example!'));
      expect(
        cid,
        'bafkreiboivi55acoe6vm6ihz35n6h2gnhbhnmreiwinla6p3ldumsadivm',
      );
      final blob = {
        r'$type': 'blob',
        'size': 8,
        'mimeType': 'application/octet-stream',
        'ref': {r'$link': cid},
      };
      final record = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'files': [
          for (final path in ['worker.wasm', 'index.html', 'guide.md'])
            {'path': path, 'blob': blob},
        ],
        'services': ['worker', 'room-state'],
        'worker': {
          'abi': 1,
          'module': 'worker.wasm',
          'operations': {
            'apply': {
              'callers': ['player', 'guest'],
              'capabilities': ['match.create'],
            },
          },
        },
        'agent': {
          'label': ' Design 🧭 ',
          'instructions': 'guide.md',
          'collection': 'com.example.design',
          'blobTypes': ['image/png', 'application/octet-stream'],
        },
        'assets': {
          'uri': 'at://$defaultAssetDid/$assetCollection/${'a' * 64}',
          'cid': 'bafyrei${'a' * 52}',
        },
      };
      expect(
        manifestKey(record, defaultAssetDid),
        '7225048e25d17723f49d1c8977eaf7c1',
      );
    },
  );

  test(
    'room-worker authorization and tick policy are part of the build key',
    () {
      final cid = fileCid(utf8.encode('example!'));
      final blob = {
        r'$type': 'blob',
        'size': 8,
        'mimeType': 'application/octet-stream',
        'ref': {r'$link': cid},
      };
      final room = {
        'capacity': 2,
        'tickHz': 20,
        'callers': ['player', 'guest'],
      };
      final record = <String, dynamic>{
        r'$type': buildCollection,
        'entry': 'index.html',
        'files': [
          for (final path in ['worker.wasm', 'index.html'])
            {'path': path, 'blob': blob},
        ],
        'services': ['worker', 'room-worker'],
        'worker': {
          'abi': 1,
          'module': 'worker.wasm',
          'operations': <String, dynamic>{},
          'room': room,
        },
      };
      expect(
        manifestKey(record, defaultAssetDid),
        '22bbc366ecb40d4239c3287b26da5f0d',
      );
      expect(
        () => manifestKey({
          ...record,
          'services': ['worker'],
        }, defaultAssetDid),
        throwsFormatException,
      );
      room['tickHz'] = 31;
      expect(() => manifestKey(record, defaultAssetDid), throwsFormatException);
    },
  );

  test(
    'Wasm ABI rejects a missing body and enforces its exported signatures',
    () {
      // Core Wasm with one memory and the expected alloc/invoke exports.
      final bytes = Uint8List.fromList([
        0,
        97,
        115,
        109,
        1,
        0,
        0,
        0,
        1,
        12,
        2,
        96,
        1,
        127,
        1,
        127,
        96,
        2,
        127,
        127,
        1,
        126,
        3,
        3,
        2,
        0,
        1,
        5,
        3,
        1,
        0,
        1,
        7,
        27,
        3,
        6,
        109,
        101,
        109,
        111,
        114,
        121,
        2,
        0,
        5,
        97,
        108,
        108,
        111,
        99,
        0,
        0,
        6,
        105,
        110,
        118,
        111,
        107,
        101,
        0,
        1,
        10,
        11,
        2,
        4,
        0,
        65,
        0,
        11,
        4,
        0,
        66,
        0,
        11,
      ]);
      expect(() => validateWorker(bytes), returnsNormally);
      expect(
        () => validateWorker(bytes.sublist(0, bytes.length - 1)),
        throwsFormatException,
      );
      bytes[21] = 127;
      expect(() => validateWorker(bytes), throwsFormatException);
    },
  );
}
