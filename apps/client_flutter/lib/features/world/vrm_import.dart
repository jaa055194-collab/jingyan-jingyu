import 'dart:io';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import '../../platform/native_platform.dart';
import 'vrm_kept_models.dart';

/// A picked VRM that passed the structural checks and is waiting to be kept.
final class VrmImportCandidate {
  const VrmImportCandidate({
    required this.bytes,
    required this.displayName,
    required this.validation,
  });

  /// The whole file; at most [maxVrmBytes].
  final List<int> bytes;

  final String displayName;
  final VrmPackageValidation validation;

  /// The model ID the store uses: the content SHA-256.
  String get modelId => validation.sha256Hex;

  /// A short Chinese summary of what was validated, shown before keeping.
  String get summary {
    final spec = switch (validation.spec) {
      VrmSpec.vrm1 => 'VRM 1.0',
      VrmSpec.vrm0 => 'VRM 0.x',
      null => 'VRM',
    };
    final megabytes = (validation.byteLength / (1024 * 1024)).toStringAsFixed(1);
    return '$spec · $megabytes MiB · ${validation.imageCount} 张纹理';
  }
}

/// A rejected import with a user-facing reason.
final class VrmImportFailure implements Exception {
  const VrmImportFailure(this.message);

  final String message;
}

// A panel can unmount while the picker or the validation worker is active.
bool _importInProgress = false;

/// Picks a `.vrm`/`.glb`, reads it and validates it locally, without activating
/// an avatar or contacting the host. Returns null when the user cancelled.
///
/// The native picker owns the copy into the app cache; it is deleted before
/// this returns, whatever the outcome.
Future<VrmImportCandidate?> openLocalVrm({NativePlatform? platform}) async {
  if (_importInProgress) {
    throw const VrmImportFailure('已有模型正在处理，请稍后重试。');
  }
  _importInProgress = true;
  final native = platform ?? NativePlatform();
  File? temporary;
  try {
    final selected = await native.invoke<Map<Object?, Object?>>('pickVrmFile');
    if (selected == null) return null;
    final path = selected['path'];
    final temporaryFlag = selected['temporary'];
    if (path is! String || path.isEmpty || temporaryFlag is! bool) {
      throw const VrmImportFailure('无法读取所选文件。');
    }
    final file = File(path).absolute;
    if (temporaryFlag) temporary = file;
    final name = selected['name'];
    final bytes = await _readAndValidate(file.path, displayName: name is String ? name : null);
    return bytes;
  } on PlatformException catch (error) {
    if (error.code == 'vrm_too_large') {
      throw const VrmImportFailure('VRM 文件不能超过 128 MiB。');
    }
    if (error.code == 'vrm_pick_busy') {
      throw const VrmImportFailure('已有文件选择正在进行。');
    }
    throw const VrmImportFailure('无法打开系统文件选择器。');
  } finally {
    final input = temporary;
    if (input != null) {
      try {
        await input.delete();
      } on FileSystemException {
        // The cache sweep removes it next run.
      }
    }
    _importInProgress = false;
  }
}

Future<VrmImportCandidate> _readAndValidate(
  String path, {
  required String? displayName,
}) => Isolate.run(() async {
  final file = File(path);
  final length = await file.length();
  if (length > maxVrmBytes) {
    throw const VrmImportFailure('VRM 文件不能超过 128 MiB。');
  }
  final bytes = await file.readAsBytes();
  final validation = validateVrmPackage(bytes);
  if (!validation.ok) {
    throw VrmImportFailure(_rejectionText(validation.firstIssue));
  }
  return VrmImportCandidate(
    bytes: bytes,
    displayName: vrmDisplayName(displayName ?? file.uri.pathSegments.last),
    validation: validation,
  );
});

String _rejectionText(VrmPackageIssue issue) => switch (issue.code) {
  VrmIssueCode.empty => '文件是空的。',
  VrmIssueCode.tooLarge => 'VRM 文件不能超过 128 MiB。',
  VrmIssueCode.badMagic ||
  VrmIssueCode.badVersion ||
  VrmIssueCode.badLength ||
  VrmIssueCode.badChunkLayout ||
  VrmIssueCode.chunkTooLarge ||
  VrmIssueCode.missingJsonChunk ||
  VrmIssueCode.duplicateJsonChunk => '这不是有效的 VRM/GLB 文件（容器校验失败）。',
  VrmIssueCode.badJsonEncoding ||
  VrmIssueCode.jsonTooLarge ||
  VrmIssueCode.jsonTooDeep ||
  VrmIssueCode.jsonInvalid ||
  VrmIssueCode.invalidAssetVersion => 'VRM 内部数据无法解析或超出限制。',
  VrmIssueCode.invalidBuffer => 'VRM 的缓冲区结构无效。',
  VrmIssueCode.externalResource => 'VRM 引用了外部文件；请导出为单文件 VRM。',
  VrmIssueCode.missingVrmExtension ||
  VrmIssueCode.unsupportedVrmVersion => '这不是受支持的 VRM（需要 VRM 0.x 或 1.0）。',
  VrmIssueCode.missingHumanoid ||
  VrmIssueCode.missingRequiredBone => 'VRM 缺少 humanoid 骨架，无法作为形象。',
  VrmIssueCode.tooManyImages ||
  VrmIssueCode.badImageReference ||
  VrmIssueCode.badImageMagic ||
  VrmIssueCode.imageTooLarge ||
  VrmIssueCode.texturePixelsTooLarge =>
    'VRM 纹理超出本机限制（单边 ≤4096，总量 ≤6400 万像素）。',
};

/// Stores [candidate] in the device VRM store and returns the entry.
///
/// The caller must have shown the usage notice and received the confirmation
/// before calling this.
Future<VrmStoredModel> keepVrmCandidate(
  VrmFileStore store,
  VrmImportCandidate candidate, {
  bool replace = false,
}) => store.importModel(
  modelId: candidate.modelId,
  displayName: candidate.displayName,
  bytes: candidate.bytes,
  replace: replace,
);
