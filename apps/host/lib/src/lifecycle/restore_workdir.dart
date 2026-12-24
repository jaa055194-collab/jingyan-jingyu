/// R3/E2 隔离恢复工作目录守卫（FR-64，§4.4 步骤 1）。
///
/// 与 `migration/drill_service.dart` 的 `drillHostPackage` 同一组约束（不存在
/// 或空目录、非符号链接、非文件、0700、绝不等于活数据目录），供隔离恢复复用。
/// 说明：架构门禁禁止 `lifecycle → migration` 新依赖，所以这里是独立实现；
/// `migration/drill_service.dart` 的 `prepareIsolatedWorkDir()` 服务
/// `age_sqlite_recovery` 工具的演练 CLI，两者行为由各自测试固定。
library;

import 'dart:io';

/// 工作目录不可用（安全类别码，如 `work_dir_is_symlink` / `work_dir_not_empty`）。
class RestoreWorkDirException implements Exception {
  const RestoreWorkDirException(this.reason, {this.detail});

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'RestoreWorkDirException($reason${detail == null ? '' : ': $detail'})';
}

/// 准备隔离恢复目录并返回其绝对路径。
///
/// * [workDir] 必须是不存在或空目录；不能是符号链接/文件；
/// * 不能等于或位于 [liveDataDir] 内（绝不覆盖活数据目录）；
/// * POSIX 上尽量设置为 0700（`dart:io` 无 chmod API，经外部 `chmod` 尽力而为）。
Future<String> prepareIsolatedRestoreDir({
  required String workDir,
  String? liveDataDir,
}) async {
  final absolute = Directory(workDir).absolute;
  if (!_isAbsolutePath(workDir)) {
    throw const RestoreWorkDirException('work_dir_not_absolute');
  }
  if (liveDataDir != null && liveDataDir.isNotEmpty) {
    final live = _normalize(Directory(liveDataDir).absolute.path);
    final candidate = _normalize(absolute.path);
    if (candidate == live || candidate.startsWith('$live/')) {
      throw const RestoreWorkDirException('work_dir_is_live_data_dir');
    }
  }
  final type = await FileSystemEntity.type(absolute.path, followLinks: false);
  if (type == FileSystemEntityType.link) {
    throw const RestoreWorkDirException('work_dir_is_symlink');
  }
  if (type == FileSystemEntityType.file) {
    throw const RestoreWorkDirException('work_dir_is_file');
  }
  if (type == FileSystemEntityType.directory) {
    if (!await absolute.list(followLinks: false).isEmpty) {
      throw const RestoreWorkDirException('work_dir_not_empty');
    }
  } else {
    await absolute.create(recursive: true);
  }
  await _applyDirMode0700(absolute.path);
  return absolute.path;
}

/// 仅把目录设为 0700（POSIX 尽力而为）；失败不影响安全结论（隔离由路径与
/// 数据目录守卫保证）。
Future<void> _applyDirMode0700(String path) async {
  if (Platform.isWindows) return;
  try {
    await Process.run('chmod', ['700', path]);
  } on ProcessException {
    // 没有 chmod 的环境：忽略。
  }
}

bool _isAbsolutePath(String path) {
  if (path.isEmpty) return false;
  if (path.startsWith('/') || path.startsWith('\\')) return true;
  return path.length >= 3 && path[1] == ':' && (path[2] == '\\' || path[2] == '/');
}

String _normalize(String path) {
  final replaced = path.replaceAll('\\', '/');
  final parts = <String>[];
  for (final segment in replaced.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isNotEmpty) parts.removeLast();
      continue;
    }
    parts.add(segment);
  }
  final joined = parts.join('/');
  return Platform.isWindows ? joined.toLowerCase() : joined;
}
