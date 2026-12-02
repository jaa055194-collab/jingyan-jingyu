import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:client_flutter/features/model_center/android_local_model_screen.dart';
import 'package:client_flutter/features/model_center/local_model_catalog.dart';
import 'package:client_flutter/features/model_center/local_model_settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/local_model_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Future<void> _loadFonts() async {
  expect(_cjk, isNotEmpty);
  expect(_icons, isNotEmpty);
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(_loadFonts);

  testWidgets('capture identical first-open model setup scenarios', (
    tester,
  ) async {
    expect(
      _mode,
      anyOf('before', 'after', 'after-dark', 'after-narrow', 'after-landscape'),
    );
    expect(_directory, isNotEmpty);
    final dark = _mode == 'after-dark';
    final size = switch (_mode) {
      'after-narrow' => const Size(320, 700),
      'after-landscape' => const Size(844, 390),
      _ => const Size(390, 844),
    };
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = dark ? 1.3 : 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final boundary = GlobalKey();
    final host = _CaptureConnection();
    addTearDown(host.close);
    final port = _CapturePort();
    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(dark ? Brightness.dark : Brightness.light),
        home: RepaintBoundary(
          key: boundary,
          child: _mode == 'before'
              ? LocalModelSettingsScreen(api: LocalModelApi(host))
              : AndroidLocalModelScreen(controller: port),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    if (_mode == 'before') {
      expect(find.textContaining('未内置推理运行时'), findsOneWidget);
    } else {
      expect(find.textContaining('无需另装兼容服务'), findsOneWidget);
      expect(find.byKey(const Key('device-local-download')), findsOneWidget);
    }
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        expect((image.width, image.height), (size.width, size.height));
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    final file = File('$_directory/$_mode/local-model-page.png');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  });
}

final class _CaptureConnection extends HostConnection {
  _CaptureConnection() : super(Uri.parse('http://capture.invalid'), 'capture');

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async => const {
    'backend': 'flash',
    'configured': false,
    'installed': false,
    'model': null,
    'displayName': null,
    'endpointMasked': null,
    'lastChangedAt': null,
    'lastChangedBy': null,
  };
}

final class _CapturePort extends AndroidLocalModelPort {
  @override
  LocalModelSpec get spec => localModelCatalog.single;
  @override
  bool get initialized => true;
  @override
  bool get supported => true;
  @override
  bool get busy => false;
  @override
  bool get installed => false;
  @override
  bool get runtimeLoaded => false;
  @override
  bool get isGenerating => false;
  @override
  DeviceLocalBackend get backend => DeviceLocalBackend.remote;
  @override
  double? get downloadProgress => null;
  @override
  int get downloadedBytes => 0;
  @override
  String? get notice => null;
  @override
  String? get error => null;

  @override
  Future<void> initialize() async {}
  @override
  Future<void> download() async {}
  @override
  Future<void> activate() async {}
  @override
  Future<void> deactivate() async {}
  @override
  Future<void> remove() async {}
  @override
  void cancelDownload() {}
}
