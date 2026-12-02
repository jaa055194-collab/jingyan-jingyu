import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:client_flutter/features/model_center/android_local_model_screen.dart';
import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<_FakePort> pump(
    WidgetTester tester, {
    bool supported = true,
    bool installed = false,
    DeviceLocalBackend backend = DeviceLocalBackend.remote,
  }) async {
    final port = _FakePort(
      supported: supported,
      installed: installed,
      backend: backend,
    );
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(home: AndroidLocalModelScreen(controller: port)),
    );
    await tester.pumpAndSettle();
    return port;
  }

  testWidgets(
    'download requires confirmation and canary precedes local selection',
    (tester) async {
      // Break caught: a large download or backend switch firing from page load.
      final port = await pump(tester);
      expect(port.downloadCalls, 0);
      expect(port.activateCalls, 0);
      expect(find.textContaining('llama.cpp'), findsOneWidget);
      expect(find.textContaining('469 MiB'), findsOneWidget);
      expect(find.textContaining('Ollama'), findsNothing);

      await tester.tap(find.byKey(const Key('device-local-download')));
      await tester.pumpAndSettle();
      expect(port.downloadCalls, 0);
      await tester.tap(find.byKey(const Key('device-local-download-confirm')));
      await tester.pumpAndSettle();
      expect(port.downloadCalls, 1);
      expect(port.activateCalls, 0);

      await tester.tap(find.byKey(const Key('device-local-activate')));
      await tester.pumpAndSettle();
      expect(port.activateCalls, 1);
      expect(find.textContaining('当前：本机模型'), findsOneWidget);
    },
  );

  testWidgets(
    'uninstall is separately confirmed and preserves remote configuration copy',
    (tester) async {
      // Break caught: deleting weights without a hard destructive-action gate.
      final port = await pump(
        tester,
        installed: true,
        backend: DeviceLocalBackend.local,
      );
      final remove = find.byKey(const Key('device-local-remove'));
      await tester.ensureVisible(remove);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(port.removeCalls, 0);
      expect(find.textContaining('不会删除远程 API 配置'), findsWidgets);

      await tester.tap(find.byKey(const Key('device-local-remove-confirm')));
      await tester.pumpAndSettle();
      expect(port.removeCalls, 1);
    },
  );

  testWidgets(
    'progress, cancellation, errors and unsupported ABI remain visible',
    (tester) async {
      // Break caught: hiding long-running state or enabling an impossible download.
      final port = await pump(tester, supported: false);
      final download = tester.widget<FilledButton>(
        find.byKey(const Key('device-local-download')),
      );
      expect(download.onPressed, isNull);
      expect(find.textContaining('ARM64'), findsWidgets);

      port.supported = true;
      port.busy = true;
      port.progress = 0.42;
      port.downloaded = 42;
      port.error = '下载未通过校验';
      port.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('下载未通过校验'), findsOneWidget);
      await tester.tap(find.byKey(const Key('device-local-cancel-download')));
      expect(port.cancelCalls, 1);
    },
  );
  testWidgets('opens the bundled runtime and model license notices', (
    tester,
  ) async {
    // Break caught: shipping native code or downloading weights without readable notices.
    await pump(tester);

    await tester.tap(find.byKey(const Key('device-local-licenses')));
    await tester.pumpAndSettle();

    expect(find.textContaining('The ggml authors'), findsOneWidget);
    expect(find.textContaining('Alibaba Cloud'), findsOneWidget);
    expect(find.textContaining('Apache License'), findsOneWidget);
  });
}

final class _FakePort extends AndroidLocalModelPort {
  _FakePort({
    required this.supported,
    required this.installed,
    required this.backend,
  });

  @override
  final LocalModelSpec spec = localModelCatalog.single;
  @override
  bool supported;
  @override
  bool installed;
  @override
  DeviceLocalBackend backend;
  @override
  bool initialized = false;
  @override
  bool busy = false;
  @override
  bool runtimeLoaded = false;
  @override
  bool isGenerating = false;
  double? progress;
  int downloaded = 0;
  @override
  String? notice;
  @override
  String? error;

  var downloadCalls = 0;
  var activateCalls = 0;
  var removeCalls = 0;
  var cancelCalls = 0;

  @override
  double? get downloadProgress => progress;
  @override
  int get downloadedBytes => downloaded;

  @override
  Future<void> initialize() async {
    initialized = true;
    notifyListeners();
  }

  @override
  Future<void> download() async {
    downloadCalls++;
    installed = true;
    progress = null;
    notice = '模型已下载并校验';
    notifyListeners();
  }

  @override
  Future<void> activate() async {
    activateCalls++;
    backend = DeviceLocalBackend.local;
    runtimeLoaded = true;
    notifyListeners();
  }

  @override
  Future<void> deactivate() async {
    backend = DeviceLocalBackend.remote;
    runtimeLoaded = false;
    notifyListeners();
  }

  @override
  Future<void> remove() async {
    removeCalls++;
    installed = false;
    backend = DeviceLocalBackend.remote;
    runtimeLoaded = false;
    notifyListeners();
  }

  @override
  void cancelDownload() {
    cancelCalls++;
  }
}
