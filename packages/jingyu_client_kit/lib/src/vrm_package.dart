/// Device-local VRM (`*.vrm` / glTF-binary) safety checks.
///
/// Pure Dart, no file system or network: the caller hands the file bytes in and
/// receives a structured preflight result. This validates the GLB container and
/// the VRM extension a renderer needs, and it bounds what the local viewer may
/// decode (embedded images only, texture pixels, JSON size and depth). It does
/// not validate mesh geometry, materials or animation data.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

/// The largest VRM file the import accepts, in bytes (128 MiB).
const int maxVrmBytes = 128 * 1024 * 1024;

/// Limits for one VRM import.
class VrmPackageLimits {
  const VrmPackageLimits({
    this.maxBytes = maxVrmBytes,
    this.maxJsonBytes = 16 * 1024 * 1024,
    this.maxJsonDepth = 64,
    this.maxImages = 64,
    this.maxTextureEdge = 4096,
    this.maxTotalPixels = 64 * 1024 * 1024,
  });

  /// Whole-file cap. Callers must cap their own read before copying bytes.
  final int maxBytes;

  /// Cap for the GLB JSON chunk.
  final int maxJsonBytes;

  /// Maximum nesting of the JSON chunk.
  final int maxJsonDepth;

  /// Maximum number of images in the file.
  final int maxImages;

  /// Maximum width or height of one embedded image.
  final int maxTextureEdge;

  /// Sum of every embedded image's pixels.
  final int maxTotalPixels;
}

/// Why a VRM package was rejected.
enum VrmIssueCode {
  empty,
  tooLarge,
  badMagic,
  badVersion,
  badLength,
  badChunkLayout,
  chunkTooLarge,
  missingJsonChunk,
  duplicateJsonChunk,
  badJsonEncoding,
  jsonTooLarge,
  jsonTooDeep,
  jsonInvalid,
  invalidAssetVersion,
  invalidBuffer,
  externalResource,
  missingVrmExtension,
  unsupportedVrmVersion,
  missingHumanoid,
  missingRequiredBone,
  tooManyImages,
  badImageReference,
  badImageMagic,
  imageTooLarge,
  texturePixelsTooLarge,
}

/// One rejection reason with a human-readable detail.
final class VrmPackageIssue {
  const VrmPackageIssue(this.code, this.message);

  final VrmIssueCode code;
  final String message;

  @override
  String toString() => '${code.name}: $message';
}

/// The VRM version a validated file declares.
enum VrmSpec { vrm0, vrm1 }

/// The result of [validateVrmPackage]. [ok] is true only when [issues] is empty.
final class VrmPackageValidation {
  const VrmPackageValidation._({
    required this.issues,
    required this.sha256Hex,
    required this.byteLength,
    required this.spec,
    required this.title,
    required this.imageCount,
    required this.texturePixels,
  });

  /// Every problem found; empty when the file may be imported.
  final List<VrmPackageIssue> issues;

  /// SHA-256 of the whole file, hex. This is the device-local model ID.
  final String sha256Hex;

  /// Size of the file in bytes.
  final int byteLength;

  /// The declared VRM version, or null when no usable VRM extension was read.
  final VrmSpec? spec;

  /// `meta.name` (VRM 1.0) or `meta.title` (VRM 0.x), trimmed; null when absent.
  final String? title;

  /// Number of embedded images.
  final int imageCount;

  /// Sum of the embedded images' pixels.
  final int texturePixels;

  bool get ok => issues.isEmpty;

  /// The first issue, for an exception message.
  VrmPackageIssue get firstIssue => issues.first;

  Map<String, Object?> toJson() => {
    'sha256': sha256Hex,
    'bytes': byteLength,
    if (spec != null) 'spec': spec!.name,
    if (title != null) 'title': title,
    'images': imageCount,
    'pixels': texturePixels,
  };
}

/// Validates one VRM/GLB file. Never throws: every problem is an issue.
VrmPackageValidation validateVrmPackage(
  Uint8List bytes, {
  VrmPackageLimits limits = const VrmPackageLimits(),
}) {
  final issues = <VrmPackageIssue>[];
  final digest = crypto.sha256.convert(bytes).toString();
  final total = bytes.length;

  void reject(VrmIssueCode code, String message) =>
      issues.add(VrmPackageIssue(code, message));

  if (total == 0) {
    reject(VrmIssueCode.empty, 'the file is empty');
    return _result(issues, digest, total, null, null, 0, 0);
  }
  if (total > limits.maxBytes) {
    reject(
      VrmIssueCode.tooLarge,
      'the file is $total bytes; the limit is ${limits.maxBytes}',
    );
    return _result(issues, digest, total, null, null, 0, 0);
  }
  if (total < 20) {
    reject(VrmIssueCode.badLength, 'the GLB header needs at least 20 bytes');
    return _result(issues, digest, total, null, null, 0, 0);
  }

  final header = ByteData.sublistView(bytes, 0, 12);
  if (header.getUint32(0, Endian.little) != 0x46546c67) {
    reject(VrmIssueCode.badMagic, 'the file is not a GLB 2.0 container');
    return _result(issues, digest, total, null, null, 0, 0);
  }
  final version = header.getUint32(4, Endian.little);
  if (version != 2) {
    reject(
      VrmIssueCode.badVersion,
      'GLB version $version is not 2; export the model as VRM 0.x or 1.0 '
      'in a GLB 2.0 container',
    );
    return _result(issues, digest, total, null, null, 0, 0);
  }
  final declaredLength = header.getUint32(8, Endian.little);
  if (declaredLength != total) {
    reject(
      VrmIssueCode.badLength,
      'the header declares $declaredLength bytes but the file has $total',
    );
    return _result(issues, digest, total, null, null, 0, 0);
  }

  Uint8List? jsonChunk;
  Uint8List? binChunk;
  var offset = 12;
  while (offset < total) {
    if (total - offset < 8) {
      reject(VrmIssueCode.badChunkLayout, 'a GLB chunk header is truncated');
      break;
    }
    final chunkHeader = ByteData.sublistView(bytes, offset, offset + 8);
    final chunkLength = chunkHeader.getUint32(0, Endian.little);
    final chunkType = chunkHeader.getUint32(4, Endian.little);
    final dataStart = offset + 8;
    if (chunkLength > total - dataStart) {
      reject(
        VrmIssueCode.chunkTooLarge,
        'a GLB chunk declares $chunkLength bytes past the file end',
      );
      break;
    }
    if (chunkLength % 4 != 0) {
      reject(
        VrmIssueCode.badChunkLayout,
        'GLB chunk length $chunkLength is not 4-byte aligned',
      );
      break;
    }
    final data = Uint8List.sublistView(bytes, dataStart, dataStart + chunkLength);
    if (chunkType == _jsonChunkType) {
      if (jsonChunk != null) {
        reject(VrmIssueCode.duplicateJsonChunk, 'the GLB has two JSON chunks');
        break;
      }
      if (offset != 12) {
        reject(
          VrmIssueCode.badChunkLayout,
          'the JSON chunk is not the first chunk',
        );
        break;
      }
      jsonChunk = data;
    } else if (chunkType == _binChunkType) {
      binChunk ??= data;
    }
    // Unknown chunk types are skipped, as the glTF specification requires.
    offset = dataStart + chunkLength;
  }

  if (jsonChunk == null) {
    reject(VrmIssueCode.missingJsonChunk, 'the GLB has no JSON chunk');
    return _result(issues, digest, total, null, null, 0, 0);
  }
  if (jsonChunk.length > limits.maxJsonBytes) {
    reject(
      VrmIssueCode.jsonTooLarge,
      'the JSON chunk is ${jsonChunk.length} bytes; the limit is '
      '${limits.maxJsonBytes}',
    );
    return _result(issues, digest, total, null, null, 0, 0);
  }

  final Object? json = _decodeJson(jsonChunk, limits.maxJsonDepth, (code, text) {
    reject(code, text);
  });
  if (json == null) {
    return _result(issues, digest, total, null, null, 0, 0);
  }
  if (json is! Map<String, Object?>) {
    reject(VrmIssueCode.jsonInvalid, 'the JSON chunk is not an object');
    return _result(issues, digest, total, null, null, 0, 0);
  }

  final asset = json['asset'];
  final assetVersion = asset is Map<String, Object?> ? asset['version'] : null;
  if (assetVersion != '2.0') {
    reject(
      VrmIssueCode.invalidAssetVersion,
      'asset.version is ${assetVersion ?? 'missing'}, not 2.0',
    );
  }

  final buffers = json['buffers'];
  final imageList = json['images'];
  final images = imageList is List ? imageList : const <Object?>[];

  if (buffers != null && buffers is! List) {
    reject(VrmIssueCode.invalidBuffer, 'buffers is not a list');
  }
  if (buffers is List) {
    for (final buffer in buffers) {
      if (buffer is! Map<String, Object?>) {
        reject(VrmIssueCode.invalidBuffer, 'a buffer is not an object');
        continue;
      }
      final uri = buffer['uri'];
      if (uri == null) continue;
      if (uri is! String || !_isDataUri(uri)) {
        reject(
          VrmIssueCode.externalResource,
          'a buffer points at an external resource; the file must embed it',
        );
      }
    }
  }

  if (imageList != null && imageList is! List) {
    reject(VrmIssueCode.badImageReference, 'images is not a list');
  }
  if (images.length > limits.maxImages) {
    reject(
      VrmIssueCode.tooManyImages,
      'the file has ${images.length} images; the limit is ${limits.maxImages}',
    );
  }

  var imageCount = 0;
  var totalPixels = 0;
  for (final image in images) {
    if (image is! Map<String, Object?>) {
      reject(VrmIssueCode.badImageReference, 'an image is not an object');
      continue;
    }
    final uri = image['uri'];
    final bufferView = image['bufferView'];
    int? width;
    int? height;
    if (uri is String) {
      if (!_isDataUri(uri)) {
        reject(
          VrmIssueCode.externalResource,
          'an image points at an external resource; embed it in the file',
        );
        continue;
      }
      final payload = _decodeDataUri(uri);
      if (payload == null) {
        reject(VrmIssueCode.badImageReference, 'an image data URI is invalid');
        continue;
      }
      final size = _imageSize(payload);
      width = size?.$1;
      height = size?.$2;
      if (width == null || height == null) {
        reject(VrmIssueCode.badImageMagic, 'an image is not PNG, JPEG or WebP');
        continue;
      }
    } else if (bufferView is int) {
      final view = _bufferViewBytes(json, binChunk, bufferView);
      if (view == null) {
        reject(
          VrmIssueCode.badImageReference,
          'image $imageCount references a bufferView that is not in the file',
        );
        continue;
      }
      final size = _imageSize(view);
      if (size == null) {
        reject(VrmIssueCode.badImageMagic, 'an image is not PNG, JPEG or WebP');
        continue;
      }
      width = size.$1;
      height = size.$2;
    } else {
      reject(
        VrmIssueCode.badImageReference,
        'an image has neither an embedded bufferView nor a data URI',
      );
      continue;
    }
    imageCount += 1;
    if (width > limits.maxTextureEdge || height > limits.maxTextureEdge) {
      reject(
        VrmIssueCode.imageTooLarge,
        'an image is ${width}x$height; the edge limit is '
        '${limits.maxTextureEdge}',
      );
      continue;
    }
    totalPixels += width * height;
    if (totalPixels > limits.maxTotalPixels) {
      reject(
        VrmIssueCode.texturePixelsTooLarge,
        'the images total more than ${limits.maxTotalPixels} pixels',
      );
      totalPixels = limits.maxTotalPixels;
      break;
    }
  }

  final vrm = _readVrmExtension(json, reject);
  if (vrm == null) {
    return _result(issues, digest, total, null, null, imageCount, totalPixels);
  }
  return _result(
    issues,
    digest,
    total,
    vrm.spec,
    vrm.title,
    imageCount,
    totalPixels,
  );
}

/// A VRM extension that a renderer can load.
final class _VrmExtension {
  const _VrmExtension(this.spec, this.title);

  final VrmSpec spec;
  final String? title;
}

_VrmExtension? _readVrmExtension(
  Map<String, Object?> json,
  void Function(VrmIssueCode, String) reject,
) {
  final extensions = json['extensions'];
  if (extensions is! Map<String, Object?>) {
    reject(
      VrmIssueCode.missingVrmExtension,
      'the file has no VRM extension; export it as VRM',
    );
    return null;
  }

  final vrm1 = extensions['VRMC_vrm'];
  if (vrm1 is Map<String, Object?>) {
    final specVersion = vrm1['specVersion'];
    if (specVersion is! String || !specVersion.startsWith('1.')) {
      reject(
        VrmIssueCode.unsupportedVrmVersion,
        'VRMC_vrm.specVersion is ${specVersion ?? 'missing'}',
      );
      return null;
    }
    if (!_hasRequiredBones(vrm1, isVrm1: true, reject: reject)) return null;
    final meta = vrm1['meta'];
    final name = meta is Map<String, Object?> ? meta['name'] : null;
    return _VrmExtension(
      VrmSpec.vrm1,
      name is String ? _trimTitle(name) : null,
    );
  }

  final vrm0 = extensions['VRM'];
  if (vrm0 is Map<String, Object?>) {
    final specVersion = vrm0['specVersion'];
    if (specVersion is! String || !specVersion.startsWith('0.')) {
      reject(
        VrmIssueCode.unsupportedVrmVersion,
        'VRM.specVersion is ${specVersion ?? 'missing'}',
      );
      return null;
    }
    if (!_hasRequiredBones(vrm0, isVrm1: false, reject: reject)) return null;
    final meta = vrm0['meta'];
    final title = meta is Map<String, Object?> ? meta['title'] : null;
    return _VrmExtension(
      VrmSpec.vrm0,
      title is String ? _trimTitle(title) : null,
    );
  }

  reject(
    VrmIssueCode.missingVrmExtension,
    'the file has no VRMC_vrm or VRM extension; export it as VRM',
  );
  return null;
}

bool _hasRequiredBones(
  Map<String, Object?> extension, {
  required bool isVrm1,
  required void Function(VrmIssueCode, String) reject,
}) {
  final humanoid = extension['humanoid'];
  if (humanoid is! Map<String, Object?>) {
    reject(
      VrmIssueCode.missingHumanoid,
      'the VRM extension has no humanoid; the viewer needs a humanoid rig',
    );
    return false;
  }
  final bones = humanoid['humanBones'];
  final names = <String>{};
  if (isVrm1) {
    // VRM 1.0: an object keyed by bone name, each {node}.
    if (bones is! Map<String, Object?>) {
      reject(
        VrmIssueCode.missingHumanoid,
        'VRMC_vrm.humanoid.humanBones is not an object',
      );
      return false;
    }
    names.addAll(bones.keys);
  } else {
    // VRM 0.x: an array of {bone, node}.
    if (bones is! List) {
      reject(
        VrmIssueCode.missingHumanoid,
        'VRM.humanoid.humanBones is not a list',
      );
      return false;
    }
    for (final bone in bones) {
      if (bone is Map<String, Object?> && bone['bone'] is String) {
        names.add(bone['bone']! as String);
      }
    }
  }
  if (!names.contains('hips') || !names.contains('head')) {
    reject(
      VrmIssueCode.missingRequiredBone,
      'the humanoid rig is missing hips/head',
    );
    return false;
  }
  return true;
}

String? _trimTitle(String raw) {
  final title = raw.trim();
  if (title.isEmpty) return null;
  return title.length <= 128 ? title : title.substring(0, 128);
}

VrmPackageValidation _result(
  List<VrmPackageIssue> issues,
  String sha256Hex,
  int byteLength,
  VrmSpec? spec,
  String? title,
  int imageCount,
  int texturePixels,
) => VrmPackageValidation._(
  issues: List.unmodifiable(issues),
  sha256Hex: sha256Hex,
  byteLength: byteLength,
  spec: spec,
  title: title,
  imageCount: imageCount,
  texturePixels: texturePixels,
);

const int _jsonChunkType = 0x4e4f534a;
const int _binChunkType = 0x004e4942;

/// Decodes the JSON chunk, checking UTF-8, size, depth and JSON validity.
Object? _decodeJson(
  Uint8List bytes,
  int maxDepth,
  void Function(VrmIssueCode, String) reject,
) {
  final text = _decodeUtf8(bytes, reject);
  if (text == null) return null;
  final depth = _jsonDepth(text);
  if (depth < 0) {
    reject(VrmIssueCode.jsonInvalid, 'the JSON chunk is not valid JSON');
    return null;
  }
  if (depth > maxDepth) {
    reject(
      VrmIssueCode.jsonTooDeep,
      'the JSON chunk nests $depth levels; the limit is $maxDepth',
    );
    return null;
  }
  try {
    return jsonDecode(text);
  } on FormatException {
    reject(VrmIssueCode.jsonInvalid, 'the JSON chunk is not valid JSON');
    return null;
  }
}

String? _decodeUtf8(
  Uint8List bytes,
  void Function(VrmIssueCode, String) reject,
) {
  try {
    return utf8.decode(bytes);
  } on FormatException {
    reject(VrmIssueCode.badJsonEncoding, 'the JSON chunk is not valid UTF-8');
    return null;
  }
}

/// Returns the maximum nesting depth of [text], or -1 when it is not JSON-like.
///
/// A cheap bracket scan: it only counts `{`/`[` outside strings, so a hostile
/// payload cannot make it allocate.
int _jsonDepth(String text) {
  var depth = 0;
  var max = 0;
  var inString = false;
  var escaped = false;
  var sawValue = false;
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (inString) {
      if (escaped) {
        escaped = false;
      } else if (unit == 0x5c) {
        escaped = true;
      } else if (unit == 0x22) {
        inString = false;
      }
      continue;
    }
    switch (unit) {
      case 0x22:
        inString = true;
        sawValue = true;
      case 0x7b || 0x5b:
        depth += 1;
        sawValue = true;
        if (depth > max) max = depth;
      case 0x7d || 0x5d:
        depth -= 1;
        if (depth < 0) return -1;
      case 0x20 || 0x09 || 0x0a || 0x0d || 0x3a || 0x2c:
        break;
      default:
        sawValue = true;
    }
  }
  if (inString || depth != 0 || !sawValue) return -1;
  return max;
}

bool _isDataUri(String uri) => uri.startsWith('data:');

Uint8List? _decodeDataUri(String uri) {
  final comma = uri.indexOf(',');
  if (comma < 0) return null;
  final header = uri.substring(5, comma);
  if (!header.endsWith(';base64')) return null;
  try {
    return base64Decode(uri.substring(comma + 1));
  } on FormatException {
    return null;
  }
}

/// The bytes of `bufferViews[index]` inside the BIN chunk.
Uint8List? _bufferViewBytes(
  Map<String, Object?> json,
  Uint8List? binChunk,
  int index,
) {
  final views = json['bufferViews'];
  final buffers = json['buffers'];
  if (views is! List ||
      index < 0 ||
      index >= views.length ||
      binChunk == null ||
      buffers is! List ||
      buffers.isEmpty) {
    return null;
  }
  final view = views[index];
  if (view is! Map<String, Object?>) return null;
  final buffer = view['buffer'];
  if (buffer is! int || buffer != 0) return null;
  final offset = view['byteOffset'] is int ? view['byteOffset']! as int : 0;
  final length = view['byteLength'];
  if (length is! int || length < 0 || offset < 0) return null;
  if (offset + length > binChunk.length) return null;
  return Uint8List.sublistView(binChunk, offset, offset + length);
}

/// `(width, height)` for a PNG, JPEG or WebP payload, or null.
(int, int)? _imageSize(Uint8List bytes) {
  if (_isPng(bytes)) return _pngSize(bytes);
  if (_isJpeg(bytes)) return _jpegSize(bytes);
  if (_isWebp(bytes)) return _webpSize(bytes);
  return null;
}

bool _isPng(Uint8List b) =>
    b.length >= 24 &&
    b[0] == 0x89 &&
    b[1] == 0x50 &&
    b[2] == 0x4e &&
    b[3] == 0x47 &&
    b[4] == 0x0d &&
    b[5] == 0x0a &&
    b[6] == 0x1a &&
    b[7] == 0x0a;

(int, int)? _pngSize(Uint8List b) {
  if (b.length < 24) return null;
  final view = ByteData.sublistView(b);
  final width = view.getUint32(16, Endian.big);
  final height = view.getUint32(20, Endian.big);
  if (width < 1 || height < 1) return null;
  return (width, height);
}

bool _isJpeg(Uint8List b) =>
    b.length >= 4 && b[0] == 0xff && b[1] == 0xd8 && b[2] == 0xff;

(int, int)? _jpegSize(Uint8List b) {
  var offset = 2;
  while (offset + 9 < b.length) {
    if (b[offset] != 0xff) return null;
    final marker = b[offset + 1];
    if (marker == 0xd8 || marker == 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      offset += 2;
      continue;
    }
    if (marker == 0xd9 || marker == 0xda) return null;
    if (offset + 3 >= b.length) return null;
    final length = (b[offset + 2] << 8) | b[offset + 3];
    if (length < 2) return null;
    // SOF0..SOF15, except the DHT/JPG/DAC markers.
    if (marker >= 0xc0 &&
        marker <= 0xcf &&
        marker != 0xc4 &&
        marker != 0xc8 &&
        marker != 0xcc) {
      if (offset + 9 >= b.length) return null;
      final height = (b[offset + 5] << 8) | b[offset + 6];
      final width = (b[offset + 7] << 8) | b[offset + 8];
      if (width < 1 || height < 1) return null;
      return (width, height);
    }
    offset += 2 + length;
  }
  return null;
}

bool _isWebp(Uint8List b) =>
    b.length >= 30 &&
    b[0] == 0x52 &&
    b[1] == 0x49 &&
    b[2] == 0x46 &&
    b[3] == 0x46 &&
    b[8] == 0x57 &&
    b[9] == 0x45 &&
    b[10] == 0x42 &&
    b[11] == 0x50;

(int, int)? _webpSize(Uint8List b) {
  if (b.length < 30) return null;
  final chunk = String.fromCharCodes(b.sublist(12, 16));
  if (chunk == 'VP8 ') {
    final width = (b[26] | (b[27] << 8)) & 0x3fff;
    final height = (b[28] | (b[29] << 8)) & 0x3fff;
    return (width, height);
  }
  if (chunk == 'VP8L') {
    final bits = b[21] | (b[22] << 8) | (b[23] << 16) | (b[24] << 24);
    final width = (bits & 0x3fff) + 1;
    final height = ((bits >> 14) & 0x3fff) + 1;
    return (width, height);
  }
  if (chunk == 'VP8X') {
    final width =
        (b[24] | (b[25] << 8) | (b[26] << 16)) + 1;
    final height =
        (b[27] | (b[28] << 8) | (b[29] << 16)) + 1;
    return (width, height);
  }
  return null;
}
