// 公开构造参数映射到私有字段，保持与既有控制器相同的装配写法。
// ignore_for_file: prefer_initializing_formals

import 'dart:io';

import '../../net/app_update_api.dart';
import '../../net/host_connection.dart';
import '../../platform/native_platform.dart';

/// 应用内更新需要的外部能力：宿主接口 + Android 平台能力。
///
/// 单独成接口是为了让界面与状态机可以在没有宿主连接、没有 Android 运行时
/// 的单元测试里用假实现完整驱动；生产实现只做装配，不含状态。
abstract interface class AppUpdateGateway {
  /// 服务器上最新已发布的安装包；null 表示没有发布。
  Future<AppUpdateRelease?> latest();

  /// 本机已安装版本。
  Future<InstalledAppVersion> currentVersion();

  /// 下载目录可用字节数。
  Future<int> freeSpace();

  /// 是否已获"安装未知应用"授权。
  Future<bool> canInstallPackages();

  /// 打开本应用的"安装未知应用"设置页。
  Future<bool> openInstallPackagesSettings();

  /// 把安装包交给系统安装程序。
  Future<ApkInstallLaunch> installApk(File file);

  /// 下载并校验安装包，返回可安装的文件。
  Future<File> download(
    AppUpdateRelease release, {
    required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
  });
}

/// 生产实现：宿主 API + Android 平台通道。
final class HostAppUpdateGateway implements AppUpdateGateway {
  HostAppUpdateGateway({
    required HostConnection connection,
    required NativePlatform platform,
  }) : _api = AppUpdateApi(connection),
       _platform = platform;

  final AppUpdateApi _api;
  final NativePlatform _platform;

  @override
  Future<AppUpdateRelease?> latest() => _api.latest();

  @override
  Future<InstalledAppVersion> currentVersion() => _platform.appVersion();

  @override
  Future<int> freeSpace() => _platform.appUpdateFreeSpace();

  @override
  Future<bool> canInstallPackages() => _platform.canInstallPackages();

  @override
  Future<bool> openInstallPackagesSettings() =>
      _platform.openInstallPackagesSettings();

  @override
  Future<ApkInstallLaunch> installApk(File file) => _platform.installApk(file);

  @override
  Future<File> download(
    AppUpdateRelease release, {
    required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    final directory = await _platform.appUpdateDirectory();
    return _api.download(
      release,
      directory,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }
}
