// 阶段七：视觉抽帧第二道校验测试（FR-33、AC-13）。
import 'dart:typed_data';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/voice/vision_guard.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

Uint8List _png({int width = 512, int height = 320, int entropy = 700}) {
  final bytes = Uint8List(28 + entropy);
  bytes.setAll(0, const <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  ]);
  final view = ByteData.sublistView(bytes);
  view.setUint32(8, 13, Endian.big);
  bytes.setAll(12, 'IHDR'.codeUnits);
  view.setUint32(16, width, Endian.big);
  view.setUint32(20, height, Endian.big);
  bytes[24] = 8;
  bytes[25] = 6;
  for (var i = 28; i < bytes.length; i++) {
    bytes[i] = (i * 31 + 7) & 0xff;
  }
  return bytes;
}

Uint8List _jpeg({int width = 1280, int height = 720, int entropy = 700}) {
  final header = <int>[
    0xFF, 0xD8, // SOI
    0xFF, 0xE0, 0x00, 0x10, // APP0 + 长度 16
    ...'JFIF'.codeUnits,
    0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00,
    0xFF, 0xC0, 0x00, 0x11, // SOF0 + 长度 17
    0x08, // precision
    (height >> 8) & 0xff, height & 0xff,
    (width >> 8) & 0xff, width & 0xff,
    0x03, // 3 个分量
    0x01, 0x11, 0x00,
    0x02, 0x11, 0x01,
    0x03, 0x11, 0x01,
  ];
  final bytes = Uint8List(header.length + entropy);
  bytes.setAll(0, header);
  for (var i = header.length; i < bytes.length; i++) {
    bytes[i] = (i * 29 + 3) & 0xff;
  }
  return bytes;
}

Uint8List _blankPng() {
  final bytes = Uint8List(512);
  bytes.setAll(0, const <int>[
    0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  ]);
  final view = ByteData.sublistView(bytes);
  view.setUint32(8, 13, Endian.big);
  bytes.setAll(12, 'IHDR'.codeUnits);
  view.setUint32(16, 256, Endian.big);
  view.setUint32(20, 256, Endian.big);
  bytes[24] = 8;
  bytes[25] = 6;
  // 其余字节全 0：明显空帧，必须被熵检查拒绝。
  return bytes;
}

void main() {
  group('VisionFrameGuard.validate', () {
    test('accepts a bounded PNG with matching declared long edge', () {
      final image = _png(width: 512, height: 320);
      expect(
        VisionFrameGuard.validate(
          mime: 'image/png',
          bytes: image,
          declaredLongEdge: 512,
        ),
        isNull,
      );
    });

    test('accepts a bounded JPEG with matching declared long edge', () {
      final image = _jpeg(width: 1280, height: 720);
      expect(
        VisionFrameGuard.validate(
          mime: 'image/jpeg',
          bytes: image,
          declaredLongEdge: 1280,
        ),
        isNull,
      );
    });

    test('rejects unsupported mime and control characters', () {
      final image = _png();
      for (final mime in <String>[
        'image/gif',
        'image/webp',
        'image/png\x00',
        '',
      ]) {
        final failure = VisionFrameGuard.validate(
          mime: mime,
          bytes: image,
          declaredLongEdge: 512,
        );
        expect(failure?.code, FailureCode.invalidArgument);
      }
    });

    test('rejects empty, truncated and oversized frames', () {
      final image = _png();
      expect(
        VisionFrameGuard.validate(
          mime: 'image/png',
          bytes: const <int>[],
          declaredLongEdge: 512,
        )?.code,
        FailureCode.invalidArgument,
      );
      expect(
        VisionFrameGuard.validate(
          mime: 'image/png',
          bytes: image.sublist(0, 12),
          declaredLongEdge: 512,
        )?.code,
        FailureCode.invalidArgument,
      );
      final oversized = Uint8List(maxVoiceImageBytes + 1);
      expect(
        VisionFrameGuard.validate(
          mime: 'image/png',
          bytes: oversized,
          declaredLongEdge: 512,
        )?.code,
        FailureCode.invalidArgument,
      );
    });

    test('rejects declared long edges outside 64..1280', () {
      final image = _png();
      for (final edge in <int>[0, 63, 1281, -1]) {
        expect(
          VisionFrameGuard.validate(
            mime: 'image/png',
            bytes: image,
            declaredLongEdge: edge,
          )?.code,
          FailureCode.invalidArgument,
        );
      }
    });

    test('rejects magic mismatch', () {
      final image = _png();
      expect(
        VisionFrameGuard.validate(
          mime: 'image/jpeg',
          bytes: image,
          declaredLongEdge: 512,
        )?.code,
        FailureCode.invalidArgument,
      );
      final jpeg = _jpeg();
      expect(
        VisionFrameGuard.validate(
          mime: 'image/png',
          bytes: jpeg,
          declaredLongEdge: 1280,
        )?.code,
        FailureCode.invalidArgument,
      );
    });

    test('rejects declared/actual long edge mismatch (size declaration lie)',
        () {
      final image = _png(width: 512, height: 320);
      final failure = VisionFrameGuard.validate(
        mime: 'image/png',
        bytes: image,
        declaredLongEdge: 1280,
      );
      expect(failure?.code, FailureCode.invalidArgument);
      expect(failure?.message, contains('不一致'));
    });

    test('rejects an empty/blank frame by entropy check', () {
      final failure = VisionFrameGuard.validate(
        mime: 'image/png',
        bytes: _blankPng(),
        declaredLongEdge: 256,
      );
      expect(failure?.code, FailureCode.invalidArgument);
    });
  });

  group('VisionFrameGuard.detectLongEdge', () {
    test('parses PNG IHDR width/height', () {
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/png',
          bytes: _png(width: 320, height: 512),
        ),
        512,
      );
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/png',
          bytes: _png(width: 640, height: 480),
        ),
        640,
      );
    });

    test('parses JPEG SOF dimensions', () {
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/jpeg',
          bytes: _jpeg(width: 720, height: 1280),
        ),
        1280,
      );
    });

    test('returns null for malformed headers and unknown mime', () {
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/png',
          bytes: Uint8List.fromList(List<int>.filled(64, 1)),
        ),
        isNull,
      );
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/jpeg',
          bytes: Uint8List.fromList(const <int>[0xFF, 0xD8, 0x00, 0x00]),
        ),
        isNull,
      );
      expect(
        VisionFrameGuard.detectLongEdge(
          mime: 'image/gif',
          bytes: _png(),
        ),
        isNull,
      );
    });
  });
}
