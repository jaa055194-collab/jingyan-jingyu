import 'dart:io';

import 'package:client_flutter/features/app_update/app_update_controller.dart';
import 'package:client_flutter/features/app_update/app_update_screen.dart';
import 'package:client_flutter/net/app_update_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// 更新页各状态的 After 证据（新页面，基线 revision 不存在）。
///
/// 用固定假状态驱动真实页面组件，视口 390x844、浅色主题，与设置页证据一致。
/// 运行方式见本目录 README.md。
class _CapturePort extends AppUpdatePort {
  _CapturePort({
    required this.phase,
    this.release,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.installPermissionMissing = false,
    this.notice,
    this.error,
  });

  @override
  final AppUpdatePhase phase;
  @override
  InstalledAppVersion? currentVersion = const InstalledAppVersion(
    versionName: '1.0.2',
    versionCode: 3,
  );
  @override
  final AppUpdateRelease? release;
  @override
  final int downloadedBytes;
  @override
  final int totalBytes;
  @override
  final bool installPermissionMissing;
  @override
  final String? notice;
  @override
  final String? error;
  @override
  bool get busy =>
      phase == AppUpdatePhase.checking ||
      phase == AppUpdatePhase.downloading ||
      phase == AppUpdatePhase.installing;

  @override
  Future<void> initialize() async {}
  @override
  Future<void> check() async {}
  @override
  Future<void> download() async {}
  @override
  void cancelDownload() {}
  @override
  Future<void> install() async {}
  @override
  Future<void> openInstallPermissionSettings() async {}
  @override
  Future<void> refreshInstallPermission() async {}
}

AppUpdateRelease _release() => AppUpdateRelease(
  fileName: 'jingyu-1.0.3+4.apk',
  versionName: '1.0.3',
  versionCode: 4,
  sizeBytes: 96 * 1024 * 1024,
  sha256: 'a' * 64,
  publishedAt: DateTime.utc(2026, 12, 9, 10),
  downloadPath: '/api/v1/app/update/download/jingyu-1.0.3%2B4.apk',
);

void main() {
  testWidgets('app update screen states', (tester) async {
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const font = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    expect(font, isNotEmpty);
    expect(icons, isNotEmpty);
    for (final (family, path) in [
      ('Roboto', font),
      ('Ahem', font),
      ('FlutterTest', font),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final port = switch (mode) {
      'idle' => _CapturePort(phase: AppUpdatePhase.idle),
      'available' => _CapturePort(
        phase: AppUpdatePhase.available,
        release: _release(),
        totalBytes: _release().sizeBytes,
      ),
      'downloading' => _CapturePort(
        phase: AppUpdatePhase.downloading,
        release: _release(),
        downloadedBytes: 36 * 1024 * 1024,
        totalBytes: _release().sizeBytes,
      ),
      'ready' => _CapturePort(
        phase: AppUpdatePhase.ready,
        release: _release(),
        downloadedBytes: _release().sizeBytes,
        totalBytes: _release().sizeBytes,
        notice: '安装包已下载并校验，点击安装。',
      ),
      'permission' => _CapturePort(
        phase: AppUpdatePhase.ready,
        release: _release(),
        downloadedBytes: _release().sizeBytes,
        totalBytes: _release().sizeBytes,
        installPermissionMissing: true,
        notice: '安装包已下载。请先允许本应用安装未知应用，再点安装。',
      ),
      'installing' => _CapturePort(
        phase: AppUpdatePhase.installing,
        release: _release(),
        notice: '已调起系统安装程序，请在系统界面确认安装。',
      ),
      'uptodate' => _CapturePort(
        phase: AppUpdatePhase.upToDate,
        notice: '已是最新版本 1.0.2 (3)。',
      ),
      'failed' => _CapturePort(
        phase: AppUpdatePhase.failed,
        error: '无法连接宿主，请稍后重试。',
      ),
      _ => throw StateError('Unknown CAPTURE_MODE: $mode'),
    };
    addTearDown(port.dispose);

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.light(useMaterial3: true),
          home: AppUpdateScreen(port: port),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('app-update-screen-$mode.png'),
    );
  });
}
