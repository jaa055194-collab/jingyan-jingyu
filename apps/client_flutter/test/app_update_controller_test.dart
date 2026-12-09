import 'dart:io';

import 'package:client_flutter/features/app_update/app_update_controller.dart';
import 'package:client_flutter/features/app_update/app_update_gateway.dart';
import 'package:client_flutter/net/app_update_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

AppUpdateRelease release({int versionCode = 3, int size = 4096}) =>
    AppUpdateRelease(
      fileName: 'jingyu-1.0.2+$versionCode.apk',
      versionName: '1.0.2',
      versionCode: versionCode,
      sizeBytes: size,
      sha256: 'a' * 64,
      publishedAt: DateTime.utc(2026, 12, 9, 10),
      downloadPath: '/api/v1/app/update/download/jingyu-1.0.2%2B$versionCode.apk',
    );

class _FakeGateway implements AppUpdateGateway {
  _FakeGateway(this.directory);

  final Directory directory;
  AppUpdateRelease? published = release();
  InstalledAppVersion installed = const InstalledAppVersion(
    versionName: '1.0.1',
    versionCode: 2,
  );
  bool permission = true;
  bool settingsOpened = true;
  ApkInstallLaunch launch = ApkInstallLaunch.started;
  int freeBytes = 1 << 30;
  Object? latestError;
  Object? downloadError;
  int chunks = 4;
  int installCalls = 0;
  int settingsCalls = 0;

  @override
  Future<AppUpdateRelease?> latest() async {
    if (latestError != null) throw latestError!;
    return published;
  }

  @override
  Future<InstalledAppVersion> currentVersion() async => installed;

  @override
  Future<int> freeSpace() async => freeBytes;

  @override
  Future<bool> canInstallPackages() async => permission;

  @override
  Future<bool> openInstallPackagesSettings() async {
    settingsCalls++;
    return settingsOpened;
  }

  @override
  Future<ApkInstallLaunch> installApk(File file) async {
    installCalls++;
    return launch;
  }

  @override
  Future<File> download(
    AppUpdateRelease release, {
    required void Function(int received, int total) onProgress,
    required bool Function() isCancelled,
  }) async {
    for (var i = 1; i <= chunks; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
      if (isCancelled()) throw const AppUpdateCancelled();
      onProgress(release.sizeBytes * i ~/ chunks, release.sizeBytes);
    }
    if (downloadError != null) throw downloadError!;
    final file = File('${directory.path}/${release.fileName}');
    await file.writeAsBytes(List<int>.filled(release.sizeBytes, 7));
    return file;
  }
}

void main() {
  late Directory directory;
  late _FakeGateway gateway;
  late AppUpdateController controller;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('jingyu-update-controller-');
    gateway = _FakeGateway(directory);
    controller = AppUpdateController(gateway: gateway);
  });

  tearDown(() async {
    controller.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('initialize reads the installed version and permission', () async {
    await controller.initialize();
    expect(controller.phase, AppUpdatePhase.idle);
    expect(controller.currentVersion?.label, '1.0.1 (2)');
    expect(controller.installPermissionMissing, isFalse);
  });

  test('check with nothing published is an explicit no-release state', () async {
    gateway.published = null;
    await controller.initialize();
    await controller.check();
    expect(controller.phase, AppUpdatePhase.noRelease);
    expect(controller.notice, contains('还没有发布'));
    expect(controller.error, isNull);
  });

  test('check finds a newer release and keeps the installed version', () async {
    await controller.initialize();
    await controller.check();
    expect(controller.phase, AppUpdatePhase.available);
    expect(controller.release?.versionCode, 3);
    expect(controller.currentVersion?.versionCode, 2);
    expect(controller.totalBytes, 4096);
  });

  test('same or older server version is up to date, never a downgrade', () async {
    gateway.published = release(versionCode: 2);
    await controller.initialize();
    await controller.check();
    expect(controller.phase, AppUpdatePhase.upToDate);
    gateway.published = release(versionCode: 1);
    await controller.check();
    expect(controller.phase, AppUpdatePhase.upToDate);
  });

  test('host failure is a readable error, not a silent success', () async {
    gateway.latestError = const HostRequestException(
      Failure(FailureCode.unavailable, '宿主请求失败 (503)'),
    );
    await controller.initialize();
    await controller.check();
    expect(controller.phase, AppUpdatePhase.failed);
    expect(controller.error, contains('无法连接宿主'));
  });

  test('download reports progress, verifies and becomes ready to install', () async {
    await controller.initialize();
    await controller.check();
    final downloading = controller.download();
    await Future<void>.delayed(const Duration(milliseconds: 12));
    expect(controller.phase, AppUpdatePhase.downloading);
    expect(controller.downloadedBytes, greaterThan(0));
    await downloading;
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.downloadedBytes, 4096);
    expect(controller.installPermissionMissing, isFalse);
    await controller.install();
    expect(controller.phase, AppUpdatePhase.installing);
    expect(gateway.installCalls, 1);
    expect(controller.notice, contains('系统安装程序'));
  });

  test('missing install permission is surfaced before installing', () async {
    gateway.permission = false;
    await controller.initialize();
    await controller.check();
    await controller.download();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.installPermissionMissing, isTrue);
    await controller.openInstallPermissionSettings();
    expect(gateway.settingsCalls, 1);
    gateway.permission = true;
    await controller.refreshInstallPermission();
    expect(controller.installPermissionMissing, isFalse);
  });

  test('cancel returns to available without an error', () async {
    gateway.chunks = 40;
    await controller.initialize();
    await controller.check();
    final downloading = controller.download();
    await Future<void>.delayed(const Duration(milliseconds: 12));
    controller.cancelDownload();
    await downloading;
    expect(controller.phase, AppUpdatePhase.available);
    expect(controller.notice, contains('已取消'));
    expect(controller.error, isNull);
    expect(controller.downloadedBytes, 0);
  });

  test('insufficient free space fails before downloading', () async {
    gateway.freeBytes = 1024;
    await controller.initialize();
    await controller.check();
    await controller.download();
    expect(controller.phase, AppUpdatePhase.failed);
    expect(controller.error, contains('存储空间不足'));
  });

  test('installer refusing without permission asks for authorization', () async {
    await controller.initialize();
    await controller.check();
    await controller.download();
    gateway.launch = ApkInstallLaunch.permissionRequired;
    await controller.install();
    expect(controller.phase, AppUpdatePhase.ready);
    expect(controller.installPermissionMissing, isTrue);
    gateway.launch = ApkInstallLaunch.unavailable;
    await controller.install();
    expect(controller.phase, AppUpdatePhase.failed);
    expect(controller.error, contains('安装程序'));
  });

  test('dispose cancels an in-flight download', () async {
    gateway.chunks = 40;
    final disposing = AppUpdateController(gateway: gateway);
    await disposing.initialize();
    await disposing.check();
    final downloading = disposing.download();
    await Future<void>.delayed(const Duration(milliseconds: 12));
    disposing.dispose();
    await downloading;
    expect(disposing.phase, AppUpdatePhase.available);
    expect(disposing.downloadedBytes, 0);
  });
}
