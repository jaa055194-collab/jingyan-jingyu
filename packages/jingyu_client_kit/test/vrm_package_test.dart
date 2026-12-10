import 'dart:convert';
import 'dart:typed_data';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:test/test.dart';

/// A PNG header carrying only the signature and IHDR, which is all the VRM
/// validator reads (it does not decode image data).
Uint8List pngBytes(int width, int height) {
  final bytes = Uint8List(33);
  bytes.setAll(0, const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]);
  bytes.setAll(8, const [0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52]);
  final view = ByteData.sublistView(bytes);
  view.setUint32(16, width, Endian.big);
  view.setUint32(20, height, Endian.big);
  return bytes;
}

Uint8List jpegBytes(int width, int height) {
  // SOI, a minimal APP0 segment, then SOF0 with the dimensions the validator reads.
  final bytes = <int>[
    0xff, 0xd8, // SOI
    0xff, 0xe0, 0x00, 0x02, // APP0 with a two-byte length only
    0xff, 0xc0, 0x00, 0x11, 0x08, // SOF0, length 17, 8-bit precision
    (height >> 8) & 0xff, height & 0xff,
    (width >> 8) & 0xff, width & 0xff,
  ];
  bytes.addAll(List<int>.filled(8, 0));
  return Uint8List.fromList(bytes);
}

Map<String, Object?> vrm1Json({
  String? name,
  Map<String, Object?>? humanBones,
  List<Object?>? images,
  List<Object?>? bufferViews,
  int? binLength,
  Object? asset = const {'version': '2.0', 'generator': 'test'},
}) => {
  'asset': asset,
  'extensions': {
    'VRMC_vrm': {
      'specVersion': '1.0',
      'meta': {'name': ?name},
      'humanoid': {
        'humanBones': humanBones ??
            const {
              'hips': {'node': 0},
              'head': {'node': 1},
            },
      },
    },
  },
  'bufferViews': ?bufferViews,
  'images': ?images,
  if (binLength != null) 'buffers': [
    {'byteLength': binLength},
  ],
};

Map<String, Object?> vrm0Json({
  String? title,
  List<Object?>? humanBones,
}) => {
  'asset': const {'version': '2.0'},
  'extensions': {
    'VRM': {
      'specVersion': '0.0',
      'meta': {'title': title ?? 'Legacy avatar'},
      'humanoid': {
        'humanBones':
            humanBones ??
            const [
              {'bone': 'hips', 'node': 0},
              {'bone': 'head', 'node': 1},
            ],
      },
    },
  },
};

/// Builds a GLB 2.0 container with a JSON chunk and an optional BIN chunk.
Uint8List buildGlb(Map<String, Object?> json, {Uint8List? bin}) {
  final jsonBytes = utf8.encode(jsonEncode(json));
  final jsonPadding = (4 - jsonBytes.length % 4) % 4;
  final jsonChunk = <int>[
    ...jsonBytes,
    ...List<int>.filled(jsonPadding, 0x20),
  ];
  final chunks = <int>[
    0x4e, 0x4f, 0x53, 0x4a, // 'JSON'
  ];
  final out = <int>[];
  void u32(int value) {
    out.addAll([
      value & 0xff,
      (value >> 8) & 0xff,
      (value >> 16) & 0xff,
      (value >> 24) & 0xff,
    ]);
  }

  final binPadding = bin == null ? 0 : (4 - bin.length % 4) % 4;
  final binChunk = bin == null
      ? const <int>[]
      : <int>[...bin, ...List<int>.filled(binPadding, 0)];
  final total =
      12 +
      8 +
      jsonChunk.length +
      (bin == null ? 0 : 8 + binChunk.length);
  // header
  out.addAll([0x67, 0x6c, 0x54, 0x46]); // 'glTF'
  u32(2);
  u32(total);
  // JSON chunk: the chunk header is {length, type}, then the payload.
  u32(jsonChunk.length);
  // type bytes little-endian: 'JSON' = 0x4E4F534A
  out.addAll([0x4a, 0x53, 0x4f, 0x4e]);
  out.addAll(jsonChunk);
  if (bin != null) {
    u32(binChunk.length);
    out.addAll([0x42, 0x49, 0x4e, 0x00]);
    out.addAll(binChunk);
  }
  // chunks variable is unused; keep the compiler honest about it.
  chunks.clear();
  return Uint8List.fromList(out);
}

void main() {
  group('validateVrmPackage accepts a well-formed VRM', () {
    test('VRM 1.0 with an embedded PNG', () {
      final png = pngBytes(1024, 512);
      final bin = png;
      final json = vrm1Json(
        name: 'Test avatar',
        images: [
          {'bufferView': 0, 'mimeType': 'image/png'},
        ],
        bufferViews: [
          {'buffer': 0, 'byteOffset': 0, 'byteLength': png.length},
        ],
        binLength: bin.length,
      );
      final result = validateVrmPackage(buildGlb(json, bin: bin));
      expect(result.issues, isEmpty, reason: result.issues.join(', '));
      expect(result.ok, isTrue);
      expect(result.spec, VrmSpec.vrm1);
      expect(result.title, 'Test avatar');
      expect(result.imageCount, 1);
      expect(result.texturePixels, 1024 * 512);
      expect(result.sha256Hex, hasLength(64));
    });

    test('VRM 0.x with no images', () {
      final result = validateVrmPackage(buildGlb(vrm0Json()));
      expect(result.issues, isEmpty, reason: result.issues.join(', '));
      expect(result.spec, VrmSpec.vrm0);
      expect(result.title, 'Legacy avatar');
      expect(result.imageCount, 0);
    });

    test('a data-URI JPEG image counts toward the pixel budget', () {
      final jpeg = jpegBytes(96, 64);
      final json = vrm1Json(
        images: [
          {
            'uri': 'data:image/jpeg;base64,${base64Encode(jpeg)}',
            'mimeType': 'image/jpeg',
          },
        ],
      );
      final result = validateVrmPackage(buildGlb(json));
      expect(result.issues, isEmpty, reason: result.issues.join(', '));
      expect(result.texturePixels, 96 * 64);
    });

    test('a missing title is allowed', () {
      final result = validateVrmPackage(buildGlb(vrm1Json(name: null)));
      expect(result.ok, isTrue);
      expect(result.title, isNull);
    });
  });

  group('validateVrmPackage rejects a bad container', () {
    test('empty file', () {
      final result = validateVrmPackage(Uint8List(0));
      expect(result.issues.single.code, VrmIssueCode.empty);
    });

    test('not a GLB', () {
      final result = validateVrmPackage(
        Uint8List.fromList(List<int>.filled(20, 0x7a)),
      );
      expect(result.issues.single.code, VrmIssueCode.badMagic);
    });

    test('GLB version 1', () {
      final bytes = buildGlb(vrm1Json());
      bytes[4] = 1;
      final result = validateVrmPackage(bytes);
      expect(result.issues.single.code, VrmIssueCode.badVersion);
    });

    test('declared length does not match', () {
      final bytes = buildGlb(vrm1Json());
      bytes[8] = (bytes[8] + 1) & 0xff;
      final result = validateVrmPackage(bytes);
      expect(result.issues.single.code, VrmIssueCode.badLength);
    });

    test('file above the size limit', () {
      final result = validateVrmPackage(
        buildGlb(vrm1Json()),
        limits: const VrmPackageLimits(maxBytes: 16),
      );
      expect(result.issues.single.code, VrmIssueCode.tooLarge);
    });

    test('chunk length runs past the file', () {
      final bytes = buildGlb(vrm1Json());
      // The JSON chunk length lives right after the 12-byte header.
      bytes[12] = 0xff;
      bytes[13] = 0xff;
      final result = validateVrmPackage(bytes);
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.chunkTooLarge),
      );
    });

    test('chunk length is not 4-byte aligned', () {
      final bytes = buildGlb(vrm1Json());
      final head = ByteData.sublistView(bytes);
      final jsonLength = head.getUint32(12, Endian.little);
      // Grow the JSON chunk by one byte and the file with it, so the length still fits the
      // file: the only remaining problem is the 4-byte alignment.
      head.setUint32(12, jsonLength + 1, Endian.little);
      head.setUint32(8, bytes.length + 1, Endian.little);
      final grown = Uint8List(bytes.length + 1)..setAll(0, bytes);
      final result = validateVrmPackage(grown);
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.badChunkLayout),
      );
    });
  });

  group('validateVrmPackage rejects a bad payload', () {
    test('a glTF JSON file without the VRM extension', () {
      final json = {
        'asset': {'version': '2.0'},
      };
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.missingVrmExtension),
      );
    });

    test('an external buffer URI', () {
      final json = <String, Object?>{
        ...vrm1Json(),
        'buffers': [
          {'byteLength': 12, 'uri': 'https://example.invalid/model.bin'},
        ],
      };
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.externalResource),
      );
    });

    test('an external image URI', () {
      final json = vrm1Json(
        images: [
          {'uri': 'textures/body.png'},
        ],
      );
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.externalResource),
      );
    });

    test('a humanoid without hips/head', () {
      final json = vrm1Json(
        humanBones: const {
          'spine': {'node': 0},
        },
      );
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.missingRequiredBone),
      );
    });

    test('a VRM extension without humanoid', () {
      final json = <String, Object?>{
        'asset': {'version': '2.0'},
        'extensions': {
          'VRMC_vrm': {'specVersion': '1.0'},
        },
      };
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.missingHumanoid),
      );
    });

    test('too deeply nested JSON', () {
      final deep = <String, Object?>{'a': null};
      var cursor = deep;
      for (var i = 0; i < 8; i++) {
        final next = <String, Object?>{'a': null};
        cursor['a'] = next;
        cursor = next;
      }
      final json = <String, Object?>{
        ...vrm1Json(),
        'extras': deep,
      };
      final result = validateVrmPackage(
        buildGlb(json),
        limits: const VrmPackageLimits(maxJsonDepth: 4),
      );
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.jsonTooDeep),
      );
    });

    test('a JSON chunk above its cap', () {
      final result = validateVrmPackage(
        buildGlb(vrm1Json()),
        limits: const VrmPackageLimits(maxJsonBytes: 32),
      );
      expect(result.issues.single.code, VrmIssueCode.jsonTooLarge);
    });

    test('an image that is not PNG/JPEG/WebP', () {
      final bin = Uint8List.fromList(List<int>.filled(32, 0x00));
      final json = vrm1Json(
        images: [
          {'bufferView': 0, 'mimeType': 'image/png'},
        ],
        bufferViews: [
          {'buffer': 0, 'byteOffset': 0, 'byteLength': bin.length},
        ],
        binLength: bin.length,
      );
      final result = validateVrmPackage(buildGlb(json, bin: bin));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.badImageMagic),
      );
    });

    test('a texture above the edge limit', () {
      final png = pngBytes(64, 64);
      final json = vrm1Json(
        images: [
          {'bufferView': 0},
        ],
        bufferViews: [
          {'buffer': 0, 'byteOffset': 0, 'byteLength': png.length},
        ],
        binLength: png.length,
      );
      final result = validateVrmPackage(
        buildGlb(json, bin: png),
        limits: const VrmPackageLimits(maxTextureEdge: 32),
      );
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.imageTooLarge),
      );
    });

    test('textures above the total pixel budget', () {
      final png = pngBytes(64, 64);
      final json = vrm1Json(
        images: [
          {'bufferView': 0},
          {'bufferView': 0},
        ],
        bufferViews: [
          {'buffer': 0, 'byteOffset': 0, 'byteLength': png.length},
        ],
        binLength: png.length,
      );
      final result = validateVrmPackage(
        buildGlb(json, bin: png),
        limits: const VrmPackageLimits(maxTotalPixels: 5000),
      );
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.texturePixelsTooLarge),
      );
    });

    test('too many images', () {
      final json = vrm1Json(
        images: List<Object?>.generate(4, (index) => {'bufferView': 0}),
        bufferViews: const [
          {'buffer': 0, 'byteOffset': 0, 'byteLength': 24},
        ],
        binLength: 24,
      );
      final result = validateVrmPackage(
        buildGlb(json, bin: Uint8List(32)),
        limits: const VrmPackageLimits(maxImages: 2),
      );
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.tooManyImages),
      );
    });

    test('an unsupported VRM spec version', () {
      final json = <String, Object?>{
        'asset': {'version': '2.0'},
        'extensions': {
          'VRMC_vrm': {
            'specVersion': '2.0',
            'humanoid': {
              'humanBones': {
                'hips': {'node': 0},
                'head': {'node': 1},
              },
            },
          },
        },
      };
      final result = validateVrmPackage(buildGlb(json));
      expect(
        result.issues.map((issue) => issue.code),
        contains(VrmIssueCode.unsupportedVrmVersion),
      );
    });
  });
}
