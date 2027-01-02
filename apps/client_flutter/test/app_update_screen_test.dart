import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/app_update/app_update_controller.dart';
import 'package:client_flutter/features/app_update/app_update_screen.dart';
import 'package:client_flutter/net/app_update_api.dart';
import 'package:client_flutter/platform/native_platform.dart';
import 'package:client_flutter/ui/ui.dart' show JySlab;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _FakePort extends AppUpdatePort {
  _FakePort({
    this.phase = AppUpdatePhase.idle,
    this.release,
    this.downloadedBytes = 0,
    this.totalBytes = 0,
    this.installPermissionMissing = false,
    this.notice,
    this.error,
  });

  @override
  AppUpdatePhase phase;
  @override
  InstalledAppVersion? currentVersion = const InstalledAppVersion(
    versionName: '1.0.1',
    versionCode: 2,
  );
  @override
  AppUpdateRelease? release;
  @override
  int downloadedBytes;
  @override
  int totalBytes;
  @override
  bool installPermissionMissing;
  @override
  String? notice;
  @override
  String? error;
  @override
  bool get busy =>
      phase == AppUpdatePhase.checking ||
      phase == AppUpdatePhase.downloading ||
      phase == AppUpdatePhase.installing;

  int initializeCalls = 0;
  int checkCalls = 0;
  int downloadCalls = 0;
  int cancelCalls = 0;
  int installCalls = 0;
  int settingsCalls = 0;
  int refreshCalls = 0;

  @override
  Future<void> initialize() async => initializeCalls++;
  @override
  Future<void> check() async {
    checkCalls++;
    phase = AppUpdatePhase.checking;
    notifyListeners();
  }

  @override
  Future<void> download() async => downloadCalls++;
  @override
  void cancelDownload() => cancelCalls++;
  @override
  Future<void> install() async => installCalls++;
  @override
  Future<void> openInstallPermissionSettings() async => settingsCalls++;
  @override
  Future<void> refreshInstallPermission() async => refreshCalls++;
}

AppUpdateRelease _release() => AppUpdateRelease(
  fileName: 'jingyu-1.0.2+3.apk',
  versionName: '1.0.2',
  versionCode: 3,
  sizeBytes: 40 * 1024 * 1024,
  sha256: 'a' * 64,
  publishedAt: DateTime.utc(2026, 12, 9, 10),
  downloadPath: '/api/v1/app/update/download/jingyu-1.0.2%2B3.apk',
);

Future<_FakePort> _pump(WidgetTester tester, _FakePort port) async {
  await tester.binding.setSurfaceSize(const Size(390, 844));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(home: AppUpdateScreen(port: port)));
  await tester.pump();
  return port;
}

void main() {
  testWidgets('without a port the page is honestly unavailable', (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const MaterialApp(home: AppUpdateScreen()));
    await tester.pump();
    expect(find.byKey(const Key('app-update-unavailable')), findsOneWidget);
    expect(find.byKey(const Key('app-update-check')), findsNothing);
  });

  testWidgets('idle shows the installed version and an explicit check', (tester) async {
    final port = await _pump(tester, _FakePort());
    expect(port.initializeCalls, 1);
    expect(find.text('1.0.1 (2)'), findsOneWidget);
    expect(find.byKey(const Key('app-update-check')), findsOneWidget);
    await tester.tap(find.byKey(const Key('app-update-check')));
    await tester.pump();
    expect(port.checkCalls, 1);
  });

  for (final (width, systemScale, appScale) in const [
    (320.0, 2.0, 1.5),
    (390.0, 1.0, 1.0),
  ]) {
    testWidgets(
      'checking shows the full status and spinner at ${width.toInt()}px '
      'with system scale $systemScale and app scale $appScale',
      (tester) async {
        final port = _FakePort();
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = Size(width, 844);
        tester.platformDispatcher.textScaleFactorTestValue = systemScale;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

        await tester.pumpWidget(
          MaterialApp(
            theme: buildAppTheme(Brightness.light),
            builder: (context, child) {
              // Match the shell's combination of system and in-app text scales.
              final media = MediaQuery.of(context);
              return MediaQuery(
                data: media.copyWith(
                  textScaler: TextScaler.linear(
                    media.textScaler.scale(1) * appScale,
                  ),
                ),
                child: child!,
              );
            },
            home: AppUpdateScreen(createPort: () => port),
          ),
        );
        final check = find.byKey(const Key('app-update-check'));
        await tester.ensureVisible(check);
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await tester.tap(check);
        await tester.pump();
        expect(port.checkCalls, 1);
        expect(tester.widget<FilledButton>(check).onPressed, isNull);

        final status = find.byKey(const Key('app-update-status'));
        final text = tester.renderObject<RenderParagraph>(status);
        expect(text.text.toPlainText(), '正在检查更新…');
        expect(text.textScaler.scale(1), systemScale * appScale);
        expect(text.didExceedMaxLines, isFalse);
        final label = tester.getRect(status);
        final spinner = tester.getRect(find.byType(CircularProgressIndicator));
        final card = find.ancestor(of: status, matching: find.byType(JySlab));
        final viewport = tester.getRect(find.byType(SingleChildScrollView));
        final visible = tester.getRect(card).intersect(viewport);
        expect(viewport.width, width);
        expect(tester.takeException(), isNull, reason: 'status $label in $visible');
        expect(spinner.isEmpty, isFalse);
        expect(visible.intersect(spinner), spinner);
        expect(visible.intersect(label), label);
        expect(label.overlaps(spinner), isFalse);
      },
    );
  }

  testWidgets('available shows the release and starts a download', (tester) async {
    final port = await _pump(
      tester,
      _FakePort(phase: AppUpdatePhase.available, release: _release()),
    );
    expect(find.textContaining('1.0.2 (3)'), findsOneWidget);
    expect(find.textContaining('40.0 MiB'), findsOneWidget);
    expect(find.byKey(const Key('app-update-download')), findsOneWidget);
    await tester.tap(find.byKey(const Key('app-update-download')));
    await tester.pump();
    expect(port.downloadCalls, 1);
  });

  testWidgets('downloading shows progress and can be cancelled', (tester) async {
    final port = await _pump(
      tester,
      _FakePort(
        phase: AppUpdatePhase.downloading,
        release: _release(),
        downloadedBytes: 10 * 1024 * 1024,
        totalBytes: 40 * 1024 * 1024,
      ),
    );
    final bar = tester.widget<LinearProgressIndicator>(
      find.byKey(const Key('app-update-progress')),
    );
    expect(bar.value, closeTo(0.25, 0.001));
    expect(find.textContaining('10.0 / 40.0 MiB'), findsOneWidget);
    await tester.tap(find.byKey(const Key('app-update-cancel')));
    await tester.pump();
    expect(port.cancelCalls, 1);
  });

  testWidgets('ready without permission asks for authorization first', (tester) async {
    final port = await _pump(
      tester,
      _FakePort(
        phase: AppUpdatePhase.ready,
        release: _release(),
        installPermissionMissing: true,
      ),
    );
    expect(find.byKey(const Key('app-update-permission')), findsOneWidget);
    final install = tester.widget<FilledButton>(
      find.byKey(const Key('app-update-install')),
    );
    expect(install.onPressed, isNull);
    await tester.tap(find.byKey(const Key('app-update-open-settings')));
    await tester.pump();
    expect(port.settingsCalls, 1);
  });

  testWidgets('ready with permission installs through the system installer', (tester) async {
    final port = await _pump(
      tester,
      _FakePort(phase: AppUpdatePhase.ready, release: _release()),
    );
    expect(find.byKey(const Key('app-update-permission')), findsNothing);
    await tester.tap(find.byKey(const Key('app-update-install')));
    await tester.pump();
    expect(port.installCalls, 1);
  });

  testWidgets('up to date and failure are distinct readable states', (tester) async {
    await _pump(
      tester,
      _FakePort(phase: AppUpdatePhase.upToDate, notice: '已是最新版本 1.0.1 (2)。'),
    );
    expect(find.text('已是最新版本。'), findsOneWidget);
    expect(find.byKey(const Key('app-update-download')), findsNothing);

    await _pump(
      tester,
      _FakePort(phase: AppUpdatePhase.failed, error: '无法连接宿主，请稍后重试。'),
    );
    expect(find.byKey(const Key('app-update-error')), findsOneWidget);
    expect(find.byKey(const Key('app-update-check')), findsOneWidget);
  });

  testWidgets('returning from system settings refreshes the permission', (tester) async {
    final port = await _pump(
      tester,
      _FakePort(
        phase: AppUpdatePhase.ready,
        release: _release(),
        installPermissionMissing: true,
      ),
    );
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(port.refreshCalls, 1);
  });

  testWidgets('route rebuild keeps one controller and never cancels the download', (
    tester,
  ) async {
    final port = _FakePort(
      phase: AppUpdatePhase.downloading,
      release: _release(),
      downloadedBytes: 10 * 1024 * 1024,
      totalBytes: 40 * 1024 * 1024,
    );
    var created = 0;
    AppUpdatePort factory() {
      created++;
      return port;
    }

    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: AppUpdateScreen(createPort: factory)),
    );
    await tester.pump();
    expect(created, 1);

    // A route/page rebuild passes a fresh widget with the same factory; the
    // download state must survive because the screen owns one controller.
    await tester.pumpWidget(
      MaterialApp(home: AppUpdateScreen(createPort: factory)),
    );
    await tester.pump();
    expect(created, 1);
    expect(port.initializeCalls, 1);
    expect(port.cancelCalls, 0);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
  });
}
