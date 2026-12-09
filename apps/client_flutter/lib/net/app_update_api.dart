import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 宿主 `GET /api/v1/app/update` 清单里的一条已发布安装包。
///
/// 字段全部来自宿主，使用前已按线协议严格校验；下载文件必须匹配
/// [sizeBytes] 与 [sha256]，校验失败不会交给安装程序。
class AppUpdateRelease {
  const AppUpdateRelease({
    required this.fileName,
    required this.versionName,
    required this.versionCode,
    required this.sizeBytes,
    required this.sha256,
    required this.publishedAt,
    required this.downloadPath,
  });

  final String fileName;
  final String versionName;
  final int versionCode;
  final int sizeBytes;
  final String sha256;
  final DateTime publishedAt;
  final String downloadPath;

  @override
  String toString() =>
      'AppUpdateRelease($versionName+$versionCode, $sizeBytes bytes)';
}

/// 用户主动取消下载；不是失败，调用方不应把它当错误提示。
class AppUpdateCancelled implements Exception {
  const AppUpdateCancelled();
  @override
  String toString() => '下载已取消';
}

/// 应用内更新 API：读取清单与下载安装包。
class AppUpdateApi {
  AppUpdateApi(this._connection);

  final HostConnection _connection;

  /// 清单是元数据，远小于任何正文接口。
  static const int maxManifestBytes = 8 * 1024;

  /// 安装包上限，防止宿主返回异常大的声明把手机存储写满。
  static const int maxApkBytes = 1024 * 1024 * 1024;

  /// 最新已发布安装包；`null` 表示宿主当前没有发布（`available: false`）。
  Future<AppUpdateRelease?> latest() async {
    final json = await _connection.getBoundedJson(
      Routes.appUpdate,
      maxResponseBytes: maxManifestBytes,
    );
    final available = json['available'];
    if (available is! bool) throw const FormatException('更新清单无效');
    if (!available) return null;

    final fileName = json['fileName'];
    final versionName = json['versionName'];
    final versionCode = json['versionCode'];
    final sizeBytes = json['sizeBytes'];
    final sha = json['sha256'];
    final publishedAt = json['publishedAt'];
    final downloadPath = json['downloadPath'];
    if (fileName is! String ||
        !RegExp(r'^[^/\\\u0000]+\.apk$').hasMatch(fileName) ||
        fileName.contains('..') ||
        fileName.length > 128 ||
        versionName is! String ||
        versionName.isEmpty ||
        versionCode is! int ||
        versionCode < 1 ||
        sizeBytes is! int ||
        sizeBytes < 1 ||
        sizeBytes > maxApkBytes ||
        sha is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(sha) ||
        publishedAt is! String ||
        downloadPath is! String ||
        !downloadPath.startsWith('${Routes.prefix}/') ||
        downloadPath.contains('://') ||
        downloadPath.contains('..')) {
      throw const FormatException('更新清单无效');
    }
    final published = DateTime.tryParse(publishedAt);
    if (published == null) throw const FormatException('更新清单无效');
    // 下载路径必须正好指向清单声明的那个文件，避免清单内部不一致把客户端
    // 引向另一个安装包。宿主用同一路由常量与编码规则生成该路径。
    final expectedPath = Routes.appUpdateDownload.replaceAll(
      '{fileName}',
      Uri.encodeComponent(fileName),
    );
    if (downloadPath != expectedPath) {
      throw const FormatException('更新清单无效');
    }
    return AppUpdateRelease(
      fileName: fileName,
      versionName: versionName,
      versionCode: versionCode,
      sizeBytes: sizeBytes,
      sha256: sha,
      publishedAt: published.toUtc(),
      downloadPath: downloadPath,
    );
  }

  /// 把 [release] 下载到 [directory] 并返回校验通过的文件。
  ///
  /// 先写 `.part` 临时文件，边下边算 SHA-256；大小与摘要都匹配才原子改名，
  /// 任何失败都会删除临时文件，不会留下半成品供安装程序读取。
  Future<File> download(
    AppUpdateRelease release,
    Directory directory, {
    required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    if (!directory.isAbsolute) throw const FormatException('下载目录无效');
    await directory.create(recursive: true);
    final target = File('${directory.path}/${release.fileName}');
    final temp = File('${target.path}.part');
    if (await temp.exists()) await temp.delete();
    final response = await _connection.openDownload(release.downloadPath);
    IOSink? out;
    var completed = false;
    try {
      final declared = response.contentLength;
      if (declared >= 0 && declared != release.sizeBytes) {
        throw const FormatException('安装包大小不符');
      }
      out = temp.openWrite();
      final digestSink = _DigestSink();
      final hasher = sha256.startChunkedConversion(digestSink);
      var received = 0;
      await for (final chunk in response) {
        if (isCancelled()) throw const AppUpdateCancelled();
        received += chunk.length;
        if (received > release.sizeBytes) {
          throw const FormatException('安装包过大');
        }
        hasher.add(chunk);
        out.add(chunk);
        onProgress(received, release.sizeBytes);
      }
      hasher.close();
      await out.flush();
      await out.close();
      out = null;
      if (received != release.sizeBytes) {
        throw const FormatException('安装包不完整');
      }
      if (digestSink.value?.toString() != release.sha256) {
        throw const FormatException('安装包校验失败');
      }
      if (await target.exists()) await target.delete();
      await temp.rename(target.path);
      completed = true;
      return target;
    } finally {
      if (!completed) {
        try {
          await out?.close();
        } on Object {
          // The temporary file is deleted below regardless.
        }
        try {
          if (await temp.exists()) await temp.delete();
        } on Object {
          // A leftover .part is overwritten by the next download attempt.
        }
      }
    }
  }
}

/// crypto 的分块哈希需要 `Sink<Digest>`；这里只保留最终摘要。
class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}
