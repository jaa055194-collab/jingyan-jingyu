/// 安装包目录的磁盘实现（`dart:io` 适配层）。
///
/// 每次请求都重新扫描目录，因此上传一个文件名符合约定的新 APK 后，
/// 下一次检查更新立刻可见，不需要重启宿主或维护清单。
///
/// SHA-256 按 `(文件名, 大小, 修改时间)` 缓存：同一份文件只在第一次被读到
/// 时计算一次。上传未完成会表现为大小/修改时间仍在变化，因此发布时应先写
/// 临时文件再原子改名（见 `docs/app-update.md`）。
library;

import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'app_release.dart';

final class DirectoryAppReleaseStore implements AppReleaseStore {
  DirectoryAppReleaseStore(String directoryPath)
    : directoryPath = _normalize(directoryPath);

  /// 安装包所在目录；不存在时视为"没有发布"，请求返回 `available: false`。
  final String directoryPath;

  final Map<String, ({int size, int modifiedMicros, String sha256})> _hashes =
      {};

  static String _normalize(String path) {
    var value = path.replaceAll('\\', '/');
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }

  @override
  Future<AppRelease?> latest() async {
    final releases = await _scan();
    if (releases.isEmpty) return null;
    releases.sort((a, b) {
      final byVersion = b.versionCode.compareTo(a.versionCode);
      if (byVersion != 0) return byVersion;
      return b.publishedAt.compareTo(a.publishedAt);
    });
    return releases.first;
  }

  @override
  Future<AppRelease?> byFileName(String fileName) async {
    final version = parseAppReleaseFileName(fileName);
    // 名称本身已排除目录分隔符与 `..`，这里再确认解析后的父目录没有变化。
    if (version == null || fileName.contains('..')) return null;
    final file = File('$directoryPath/$fileName');
    if (_normalize(file.parent.path) != directoryPath) return null;
    return _describe(file, version);
  }

  Future<List<AppRelease>> _scan() async {
    try {
      final directory = Directory(directoryPath);
      if (!await directory.exists()) return const [];
      final releases = <AppRelease>[];
      final seen = <String>{};
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
        final version = parseAppReleaseFileName(name);
        if (version == null) continue;
        final file = File('$directoryPath/$name');
        final release = await _describe(file, version);
        if (release == null) continue;
        seen.add(file.path);
        releases.add(release);
      }
      _hashes.removeWhere((key, _) => !seen.contains(key));
      return releases;
    } on FileSystemException {
      return const [];
    }
  }

  Future<AppRelease?> _describe(
    File file,
    ({String versionName, int versionCode}) version,
  ) async {
    try {
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file) return null;
      if (stat.size < 1024) {
        // 空文件或占位文件不是可安装的 APK，不参与发布。
        return null;
      }
      final digest = await _sha256(file.path, stat);
      if (digest == null) return null;
      return AppRelease(
        fileName: file.uri.pathSegments.lastWhere((s) => s.isNotEmpty),
        versionName: version.versionName,
        versionCode: version.versionCode,
        sizeBytes: stat.size,
        sha256: digest,
        publishedAt: stat.modified.toUtc(),
        path: file.absolute.path,
      );
    } on FileSystemException {
      return null;
    }
  }

  Future<String?> _sha256(String path, FileStat stat) async {
    final cached = _hashes[path];
    if (cached != null &&
        cached.size == stat.size &&
        cached.modifiedMicros == stat.modified.microsecondsSinceEpoch) {
      return cached.sha256;
    }
    try {
      final digest = await sha256.bind(File(path).openRead()).last;
      _hashes[path] = (
        size: stat.size,
        modifiedMicros: stat.modified.microsecondsSinceEpoch,
        sha256: digest.toString(),
      );
      return digest.toString();
    } on FileSystemException {
      return null;
    }
  }
}
