import 'dart:io';

import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

/// 把已校验的插件包文件落到应用私有目录，供 Android WebView 的
/// `WebViewAssetLoader` 从唯一根目录只读加载。
///
/// 只接受 [LoadedPluginBundle.files] 中已经由包校验器 sanitize 过的相对路径；
/// 这里再做一次纵深校验，先写临时目录，全部成功后才 rename 为目标目录。
class PluginRuntimeStager {
  PluginRuntimeStager(this.root);

  /// 应用私有目录下的暂存根，例如 `<appData>/plugins/runtime`。
  final Directory root;

  static final RegExp _sha256Pattern = RegExp(r'^[0-9a-f]{64}$');
  static const String _temporaryPrefix = '.tmp-';

  /// 暂存并返回本次 bundle 的只读资源根；同一 sha 已存在时直接复用。
  Future<Directory> stage(LoadedPluginBundle bundle) async {
    if (!_sha256Pattern.hasMatch(bundle.sha256Hex)) {
      throw ArgumentError.value(
        bundle.sha256Hex,
        'bundle.sha256Hex',
        '必须是 64 位小写十六进制',
      );
    }
    for (final path in bundle.files.keys) {
      if (!_isSafeRelativePath(path)) {
        throw ArgumentError.value(path, 'bundle.files', '路径不能离开暂存根');
      }
    }

    final target = Directory(
      '${root.path}${Platform.pathSeparator}${bundle.sha256Hex}',
    );
    if (await target.exists()) return target;

    await root.create(recursive: true);
    final temporary = Directory(
      '${root.path}${Platform.pathSeparator}$_temporaryPrefix'
      '${bundle.sha256Hex}-${DateTime.now().microsecondsSinceEpoch}',
    );
    await temporary.create(recursive: true);
    try {
      for (final entry in bundle.files.entries) {
        final file = File(
          '${temporary.path}${Platform.pathSeparator}'
          '${entry.key.replaceAll('/', Platform.pathSeparator)}',
        );
        await file.parent.create(recursive: true);
        await file.writeAsBytes(entry.value, flush: true);
      }
      try {
        await temporary.rename(target.path);
      } on FileSystemException {
        // 另一个调用可能已完成同一 sha 的暂存；复用完整目标而非覆盖。
        if (await target.exists()) {
          if (await temporary.exists()) {
            await temporary.delete(recursive: true);
          }
          return target;
        }
        rethrow;
      }
      return target;
    } catch (_) {
      if (await temporary.exists()) {
        await temporary.delete(recursive: true);
      }
      rethrow;
    }
  }

  /// 包内相对路径：正斜杠、无绝对前缀、无空段/`.`/`..`、无 NUL。
  static bool _isSafeRelativePath(String path) {
    if (path.isEmpty ||
        path.startsWith('/') ||
        path.startsWith('\\') ||
        path.contains('\\') ||
        path.contains('\u0000')) {
      return false;
    }
    return path.split('/').every(
      (segment) =>
          segment.isNotEmpty && segment != '.' && segment != '..',
    );
  }

  /// 删除一个已经不再使用的包暂存目录；失败由调用方决定是否提示。
  Future<void> remove(String sha256Hex) async {
    if (!_sha256Pattern.hasMatch(sha256Hex)) {
      throw ArgumentError.value(sha256Hex, 'sha256Hex', '哈希格式非法');
    }
    final target = Directory(
      '${root.path}${Platform.pathSeparator}$sha256Hex',
    );
    if (await target.exists()) await target.delete(recursive: true);
  }
}