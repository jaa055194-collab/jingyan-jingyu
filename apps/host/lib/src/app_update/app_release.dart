/// 应用内更新：服务器上的安装包目录模型与文件名约定。
///
/// 发布方式对上传者只有一个要求：把 APK 放进宿主的安装包目录，文件名写成
/// `<任意前缀>-<versionName>+<versionCode>.apk`，例如 `jingyu-1.0.2+3.apk`。
/// 版本号取自 `apps/client_flutter/pubspec.yaml` 的 `version:`，不需要额外
/// 维护清单文件；不符合约定的文件会被忽略，不会出现在更新清单里。
library;

/// 解析发布文件名，返回版本名与版本号；格式不符返回 null。
///
/// 只接受单层文件名（禁止 `/`、`\`、NUL 与 `..` 片段），因此它不能携带
/// 目录穿越信息；目录存储层还会再做一次文件名与父目录校验。
({String versionName, int versionCode})? parseAppReleaseFileName(
  String fileName,
) {
  if (fileName.isEmpty ||
      fileName.length > 128 ||
      fileName.contains('/') ||
      fileName.contains(r'\') ||
      fileName.contains('\u0000') ||
      fileName.startsWith('.') ||
      fileName.contains('..')) {
    return null;
  }
  final match = RegExp(
    r'^.+-(\d+(?:\.\d+){1,3}(?:[-_][0-9A-Za-z][0-9A-Za-z.-]*)?)\+(\d+)\.apk$',
  ).firstMatch(fileName);
  if (match == null) return null;
  final versionName = match.group(1)!;
  final versionCode = int.tryParse(match.group(2)!);
  if (versionCode == null || versionCode < 1) return null;
  return (versionName: versionName, versionCode: versionCode);
}

/// 目录中一个已发布的安装包。
class AppRelease {
  const AppRelease({
    required this.fileName,
    required this.versionName,
    required this.versionCode,
    required this.sizeBytes,
    required this.sha256,
    required this.publishedAt,
    required this.path,
  });

  /// 单层文件名；客户端据此拼下载路径。
  final String fileName;

  /// 例如 `1.0.2`，仅用于展示。
  final String versionName;

  /// 例如 `3`，客户端与已安装版本比较的唯一依据。
  final int versionCode;

  final int sizeBytes;

  /// 小写十六进制 SHA-256，客户端下载后必须校验。
  final String sha256;

  /// 文件修改时间（UTC 序列化），用于展示与新旧排序。
  final DateTime publishedAt;

  /// 宿主机器上的绝对路径；只用于本地流式发送，绝不序列化给客户端。
  final String path;

  Map<String, Object?> toManifest({required String downloadPath}) => {
    'available': true,
    'fileName': fileName,
    'versionName': versionName,
    'versionCode': versionCode,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
    'publishedAt': publishedAt.toUtc().toIso8601String(),
    'downloadPath': downloadPath,
  };
}

/// 安装包目录读取接口；实现可以是内存假实现或磁盘目录。
abstract interface class AppReleaseStore {
  /// 最新发布：按 versionCode 降序，同版本取修改时间最新者。
  Future<AppRelease?> latest();

  /// 按文件名精确读取；不存在、不符合约定或不可读一律返回 null。
  Future<AppRelease?> byFileName(String fileName);
}
