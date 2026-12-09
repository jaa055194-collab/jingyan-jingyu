// 公开构造参数映射到私有字段，保持与 AndroidLocalModelController 相同的装配写法。
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../net/app_update_api.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';
import 'app_update_gateway.dart';

/// 更新页的阶段。每个阶段互斥，界面按阶段渲染，不从多个布尔值拼状态。
enum AppUpdatePhase {
  /// 尚未检查。
  idle,

  /// 正在向宿主读取清单。
  checking,

  /// 宿主没有发布任何安装包。
  noRelease,

  /// 宿主上的最新安装包不比本机新。
  upToDate,

  /// 有更新的安装包，等待用户下载。
  available,

  /// 正在下载。
  downloading,

  /// 已下载并校验，等待安装（可能先要授权"安装未知应用"）。
  ready,

  /// 已把安装包交给系统安装程序。
  installing,

  /// 明确的失败，保留原因，用户可重试。
  failed,
}

/// 更新页的状态与操作契约；界面只依赖它，测试可用假实现。
abstract class AppUpdatePort extends ChangeNotifier {
  AppUpdatePhase get phase;
  InstalledAppVersion? get currentVersion;
  AppUpdateRelease? get release;
  int get downloadedBytes;
  int get totalBytes;

  /// 已下载但还缺"安装未知应用"授权。
  bool get installPermissionMissing;

  String? get notice;
  String? get error;
  bool get busy;

  Future<void> initialize();
  Future<void> check();
  Future<void> download();
  void cancelDownload();
  Future<void> install();
  Future<void> openInstallPermissionSettings();
  Future<void> refreshInstallPermission();
}

/// 应用内更新状态机：检查 → 下载（校验）→ 安装，失败与取消都是显式状态。
final class AppUpdateController extends AppUpdatePort {
  AppUpdateController({required AppUpdateGateway gateway}) : _gateway = gateway;

  final AppUpdateGateway _gateway;

  AppUpdatePhase _phase = AppUpdatePhase.idle;
  InstalledAppVersion? _currentVersion;
  AppUpdateRelease? _release;
  File? _downloadedFile;
  int _downloadedBytes = 0;
  int _totalBytes = 0;
  bool _installPermissionMissing = false;
  bool _cancelRequested = false;
  bool _disposed = false;
  String? _notice;
  String? _error;

  @override
  AppUpdatePhase get phase => _phase;
  @override
  InstalledAppVersion? get currentVersion => _currentVersion;
  @override
  AppUpdateRelease? get release => _release;
  @override
  int get downloadedBytes => _downloadedBytes;
  @override
  int get totalBytes => _totalBytes;
  @override
  bool get installPermissionMissing => _installPermissionMissing;
  @override
  String? get notice => _notice;
  @override
  String? get error => _error;
  @override
  bool get busy =>
      _phase == AppUpdatePhase.checking ||
      _phase == AppUpdatePhase.downloading ||
      _phase == AppUpdatePhase.installing;

  /// 下载目录之外额外预留的余量，避免把手机存储写满。
  static const int downloadHeadroomBytes = 64 * 1024 * 1024;

  void _emit() {
    if (_disposed) return;
    notifyListeners();
  }

  @override
  Future<void> initialize() async {
    try {
      _currentVersion = await _gateway.currentVersion();
      _installPermissionMissing = !await _gateway.canInstallPackages();
      _phase = AppUpdatePhase.idle;
      _notice = null;
      _error = null;
    } on Object catch (error) {
      _phase = AppUpdatePhase.failed;
      _error = _describe(error);
    }
    _emit();
  }

  @override
  Future<void> check() async {
    if (busy) return;
    _phase = AppUpdatePhase.checking;
    _notice = null;
    _error = null;
    _release = null;
    _downloadedFile = null;
    _downloadedBytes = 0;
    _totalBytes = 0;
    _emit();
    try {
      _currentVersion ??= await _gateway.currentVersion();
      final latest = await _gateway.latest();
      if (latest == null) {
        _phase = AppUpdatePhase.noRelease;
        _notice = '服务器还没有发布安装包。';
      } else {
        _release = latest;
        final installed = _currentVersion;
        if (installed != null && latest.versionCode <= installed.versionCode) {
          _phase = AppUpdatePhase.upToDate;
          _notice = '已是最新版本 ${latest.versionName} (${latest.versionCode})。';
        } else {
          _phase = AppUpdatePhase.available;
          _totalBytes = latest.sizeBytes;
        }
      }
    } on HostRequestException catch (error) {
      _phase = AppUpdatePhase.failed;
      // 清单路由本身不存在（404）只可能是旧宿主；有发布与否都是 200。
      _error = error.failure.code == FailureCode.notFound
          ? '宿主版本较旧，没有应用内更新接口；请先升级宿主。'
          : _describe(error);
    } on Object catch (error) {
      _phase = AppUpdatePhase.failed;
      _error = _describe(error);
    }
    _emit();
  }

  @override
  Future<void> download() async {
    final release = _release;
    if (_phase != AppUpdatePhase.available || release == null) return;
    _cancelRequested = false;
    _downloadedBytes = 0;
    _totalBytes = release.sizeBytes;
    _notice = null;
    _error = null;
    _phase = AppUpdatePhase.downloading;
    _emit();
    try {
      final free = await _gateway.freeSpace();
      if (free < release.sizeBytes + downloadHeadroomBytes) {
        throw const FileSystemException('手机存储空间不足');
      }
      final file = await _gateway.download(
        release,
        onProgress: (received, total) {
          if (_disposed || _cancelRequested) return;
          _downloadedBytes = received;
          _totalBytes = total;
          _emit();
        },
        isCancelled: () => _cancelRequested || _disposed,
      );
      if (_disposed) return;
      _downloadedFile = file;
      _downloadedBytes = release.sizeBytes;
      _installPermissionMissing = !await _gateway.canInstallPackages();
      _phase = AppUpdatePhase.ready;
      _notice = _installPermissionMissing
          ? '安装包已下载。请先允许本应用安装未知应用，再点安装。'
          : '安装包已下载并校验，点击安装。';
    } on AppUpdateCancelled {
      _phase = AppUpdatePhase.available;
      _notice = '已取消下载。';
      _downloadedBytes = 0;
    } on Object catch (error) {
      _phase = AppUpdatePhase.failed;
      _error = _describe(error);
    }
    _emit();
  }

  @override
  void cancelDownload() {
    if (_phase != AppUpdatePhase.downloading) return;
    _cancelRequested = true;
    _emit();
  }

  @override
  Future<void> install() async {
    final file = _downloadedFile;
    if (file == null) return;
    _notice = null;
    _error = null;
    try {
      final result = await _gateway.installApk(file);
      switch (result) {
        case ApkInstallLaunch.started:
          _phase = AppUpdatePhase.installing;
          _notice = '已调起系统安装程序，请在系统界面确认安装。';
        case ApkInstallLaunch.permissionRequired:
          _installPermissionMissing = true;
          _phase = AppUpdatePhase.ready;
          _notice = '需要先在设置里允许本应用安装未知应用。';
        case ApkInstallLaunch.unavailable:
          _phase = AppUpdatePhase.failed;
          _error = '无法调起系统安装程序，请确认系统安装器可用。';
      }
    } on Object catch (error) {
      _phase = AppUpdatePhase.failed;
      _error = _describe(error);
    }
    _emit();
  }

  @override
  Future<void> openInstallPermissionSettings() async {
    try {
      final opened = await _gateway.openInstallPackagesSettings();
      _notice = opened
          ? '授权完成后返回本页，再点安装。'
          : '无法打开系统设置，请在系统设置里允许本应用安装未知应用。';
    } on Object catch (error) {
      _error = _describe(error);
    }
    _emit();
  }

  @override
  Future<void> refreshInstallPermission() async {
    try {
      _installPermissionMissing = !await _gateway.canInstallPackages();
      if (!_installPermissionMissing &&
          (_phase == AppUpdatePhase.ready ||
              _phase == AppUpdatePhase.installing)) {
        _notice = '安装包已下载并校验，点击安装。';
      }
    } on Object {
      // 授权状态未知时保持原样，安装时平台还会再拒绝一次。
    }
    _emit();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelRequested = true;
    super.dispose();
  }

  /// 把失败转成用户可读的原因；不暴露内部异常细节。
  String _describe(Object error) {
    if (error is HostRequestException) {
      return switch (error.failure.code) {
        FailureCode.unauthenticated => '登录已失效，请重新连接宿主后再更新。',
        FailureCode.notFound => '服务器上的安装包不存在，请重新检查更新。',
        FailureCode.forbidden => '当前账号无权下载该安装包。',
        FailureCode.unavailable => '无法连接宿主，请稍后重试。',
        _ => '宿主拒绝了更新请求，请稍后重试。',
      };
    }
    if (error is SocketException) return '无法连接宿主（离线）。';
    if (error is TimeoutException) return '连接宿主超时，请稍后重试。';
    if (error is FileSystemException) {
      return error.message.isEmpty ? '手机存储写入失败。' : error.message;
    }
    if (error is FormatException) return error.message;
    return '更新失败，请重试。';
  }
}
