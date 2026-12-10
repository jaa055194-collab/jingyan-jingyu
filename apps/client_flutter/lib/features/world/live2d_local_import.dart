import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import '../../platform/native_platform.dart';
import 'live2d_import_panel.dart';
import 'live2d_kept_models.dart';
import 'live2d_preview_stage.dart';

const _maxArchiveBytes = 160 * 1024 * 1024;
// A panel can unmount while the picker or preparation worker is still active.
// Keep the in-flight guard independent of the widget's lifetime.
bool _importInProgress = false;

/// Prepares a selected file locally, without activating an avatar or contacting
/// the host. The native picker owns the Android transfer until it returns.
Future<Live2DImportSession?> openLocalLive2DZip({
  NativePlatform? platform,
}) async {
  if (_importInProgress) {
    throw const Live2DImportFailure('已有模型包正在处理，请稍后重试。');
  }
  _importInProgress = true;
  final native = platform ?? NativePlatform();
  Live2DPreviewStage? stage;
  File? temporaryZip;
  File? rarZip;
  try {
    final cache = await native.invoke<String>('getLive2DPreviewDirectory');
    if (cache == null || cache.isEmpty) {
      throw const Live2DImportFailure('本机预览目录不可用。');
    }
    final parent = Directory(cache).absolute;
    final selected = await native.invoke<Map<Object?, Object?>>(
      'pickLive2DZip',
    );
    if (selected == null) return null;
    final path = selected['path'];
    final temporary = selected['temporary'];
    if (path is! String || path.isEmpty || temporary is! bool) {
      throw const Live2DImportFailure('无法读取所选模型包。');
    }
    final file = File(path).absolute;
    if (temporary) {
      // Only remove the exact private file created by the Android picker.
      final name = file.uri.pathSegments.last;
      final expected = File.fromUri(parent.uri.resolve(name));
      if (file.path != expected.path ||
          !name.startsWith('live2d-') ||
          !name.endsWith('.zip')) {
        throw const Live2DImportFailure('无法读取所选模型包。');
      }
      temporaryZip = file;
    }
    final (staged, groups) = await _prepareArchive(
      native,
      file.path,
      selected['format'],
      parent.path,
      (zip) => rarZip = zip,
    );
    stage = staged;
    if (temporaryZip != null) {
      await temporaryZip.delete();
      temporaryZip = null;
    }
    if (rarZip != null) {
      await rarZip!.delete();
      rarZip = null;
    }
    final pickedName = selected['name'];
    return Live2DImportSession(
      staged.dispose,
      previewDirectory: staged.directory.path,
      displayName: live2dDisplayName(pickedName is String ? pickedName : null),
      groups: groups,
      readFiles: staged.readFiles,
    );
  } on Live2DPreviewCleanupFailure catch (failure) {
    await _tryCleanup(failure.retryCleanup);
    throw const Live2DImportFailure('无法暂存模型包。');
  } on PlatformException catch (error) {
    if (error.code == 'live2d_zip_too_large') {
      throw const Live2DImportFailure('模型包不能超过 160 MiB。');
    }
    throw const Live2DImportFailure('无法打开系统文件选择器。');
  } on FormatException catch (error) {
    throw Live2DImportFailure(_formatFailureMessage(error.message));
  } finally {
    final input = temporaryZip;
    final extracted = rarZip;
    try {
      if (input != null) {
        await _tryCleanup(() async => input.delete());
        if (stage != null) await _tryCleanup(stage.dispose);
      }
      if (extracted != null) {
        await _tryCleanup(() async => extracted.delete());
      }
    } finally {
      _importInProgress = false;
    }
  }
}

/// Prepares a ZIP directly, or unpacks a RAR on this device first.
///
/// The native extractor enforces the RAR rules (single volume, unencrypted,
/// non-solid, strict entry allowlist, streaming byte caps); the resulting ZIP
/// then goes through exactly the same structure validation as a picked ZIP.
Future<(Live2DPreviewStage, List<Live2DModelGroup>)> _prepareArchive(
  NativePlatform native,
  String path,
  Object? format,
  String directory,
  void Function(File) onZip,
) async {
  if (format != 'rar') return await _prepareAndStage(path, directory);
  try {
    final extracted = await native.invoke<Map<Object?, Object?>>(
      'extractLive2DRar',
      <String, Object?>{'path': path},
    );
    final zipPath = extracted?['path'];
    if (zipPath is! String || zipPath.isEmpty) {
      throw const Live2DImportFailure('无法解包此 RAR。');
    }
    final zip = File(zipPath).absolute;
    onZip(zip);
    return await _prepareAndStage(zip.path, directory);
  } on PlatformException catch (error) {
    throw Live2DImportFailure(_rarFailureText(error.code));
  }
}

String _rarFailureText(String code) => switch (code) {
  'rar_encrypted' => '暂不支持加密的 RAR；请先解密后重新打包。',
  'rar_multi_volume' => '暂不支持多卷 RAR；请合并为单卷后再导入。',
  'rar_solid' => '暂不支持固实（solid）RAR；请用非固实方式重新打包。',
  'rar_unsafe_entry' => 'RAR 里有不安全的路径，已拒绝导入。',
  'rar_disallowed_entry' => 'RAR 里有不允许的文件类型（脚本/可执行文件等），已拒绝导入。',
  'rar_too_large' => 'RAR 包不能超过 160 MiB。',
  'rar_entry_too_large' => 'RAR 里有超过单文件上限的条目。',
  'rar_total_too_large' => 'RAR 解压后的总量超过上限。',
  'rar_too_many_entries' => 'RAR 里的文件条目过多。',
  'rar_compression_ratio' => 'RAR 的压缩比异常，疑似压缩炸弹，已拒绝导入。',
  'rar_not_rar' => '这不是有效的 RAR 文件。',
  'rar_empty' => 'RAR 里没有可导入的文件。',
  'rar_busy' => '已有 RAR 正在解包，请稍后重试。',
  _ => '无法解包此 RAR（文件损坏或不受支持）。',
};

/// A preflight rejection names its issue code, and a missingModel3 diagnosis
/// says whether the entries look like a foreign format (MMD) or a Live2D
/// package that lost its manifest. Keep those apart from other format and
/// limit failures so the user knows what to change. The kit's diagnosis text
/// is pinned by tests on both sides (live2d_package_test.dart and
/// live2d_local_import_format_test.dart).
String _formatFailureMessage(String message) {
  if (message.startsWith('Live2D preview rejected: missingModel3')) {
    if (message.contains('MMD (MikuMikuDance)')) {
      return '这不是 Live2D 模型包：检测到 MMD（MikuMikuDance）模型文件。'
          '请改用包含 *.model3.json 与 .moc3 的 Live2D 模型包；'
          '本应用不支持 MMD，也不会转换格式。';
    }
    if (message.contains('.moc3')) {
      return 'Live2D 模型包不完整或已损坏：找到 .moc3，但缺少 *.model3.json 清单。'
          '请重新导出或更换模型包。';
    }
    return '这不是 Live2D 模型包：未找到 *.model3.json 清单。'
        '请选用 Live2D 导出的完整模型包。';
  }
  return '模型包格式有误，或超出本机预览限制。';
}

/// Prepares and stages the ZIP at [path] in a worker isolate, and returns
/// the stage with the model3 groups that feed the mapping suggestions.
Future<(Live2DPreviewStage, List<Live2DModelGroup>)> _prepareAndStage(
  String path,
  String directory,
) => Isolate.run(() async {
      final file = File(path);
      if (await file.length() > _maxArchiveBytes) {
        throw const Live2DImportFailure('模型包不能超过 160 MiB。');
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        if (chunk.length > _maxArchiveBytes - bytes.length) {
          throw const Live2DImportFailure('模型包不能超过 160 MiB。');
        }
        bytes.add(chunk);
      }
      final bundle = prepareLive2DPreview(bytes.takeBytes());
      final stage = await stageLive2DPreview(Directory(directory), bundle);
      return (stage, bundle.groups);
    });

Future<void> _tryCleanup(Future<void> Function() cleanup) async {
  try {
    await cleanup();
  } catch (_) {
    try {
      await cleanup();
    } catch (_) {}
  }
}
