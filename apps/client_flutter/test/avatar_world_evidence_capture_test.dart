import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/world/live2d_avatar_card.dart';
import 'package:client_flutter/features/world/world_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'live2d_fake_store.dart';

/// Before/After evidence for the World page avatar section. This file is
/// evidence tooling, not a normal test: without its `--dart-define` values it
/// skips, so an ordinary `flutter test` run stays green.
///
/// It renders the real `WorldScreen` with a minimal view-model double, at a
/// fixed 392x844 viewport and the light theme, and writes a PNG. The same file
/// runs unchanged in the pristine baseline tree, so the pair differs only by
/// the shipped UI, not by the capture harness.
///
/// Run with:
///   flutter test --no-pub test/avatar_world_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=apps/client_flutter/evidence/avatar-world \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

class _Model extends ChangeNotifier implements ShellViewModel {
  @override
  bool busy = false;
  @override
  bool appLockEnabled = false;
  @override
  bool onboarded = true;
  @override
  Object? get ownAiSessionContext => authenticated ? 1 : null;
  @override
  String? connectedAccountId = 'alice';
  @override
  bool get authenticated => connectedAccountId != null;
  @override
  bool get reduceMotion => false;
  @override
  bool get conversationsLoaded => true;
  @override
  String? get partnerConversationId => null;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty ||
      _directory.isEmpty ||
      _cjk.isEmpty ||
      _icons.isEmpty ||
      !File(_cjk).existsSync() ||
      !File(_icons).existsSync()) {
    test(
      'evidence capture requires its dart-defines',
      () {},
      skip: 'evidence capture only; run with CAPTURE_* dart-defines',
    );
    return;
  }
  setUpAll(_loadFonts);

  testWidgets('capture the world page ($_mode)', (tester) async {
    tester.view.physicalSize = const Size(392, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final model = _Model();
    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Scaffold(
          body: RepaintBoundary(
            key: boundaryKey,
            child: WorldScreen(model: model, onOpenSetup: () {}),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _capture(tester, boundaryKey, '$_mode-world-page.png');
    model.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('capture the chat avatar card ($_mode)', (tester) async {
    tester.view.physicalSize = const Size(392, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final store = FakeLive2DFileStore();
    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 360,
              // A fixed-height box keeps the boundary measurable even when the
              // baseline card is hidden (SizedBox.shrink).
              height: 260,
              child: RepaintBoundary(
                key: boundaryKey,
                child: Live2DAvatarCard(
                  openStore: () async => store,
                  supported: true,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _capture(tester, boundaryKey, '$_mode-chat-avatar-card.png');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

/// Writes one PNG of [boundaryKey] into `CAPTURE_DIR`.
Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundaryKey,
  String name,
) async {
  final boundary =
      boundaryKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  late ByteData bytes;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 2);
    bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    image.dispose();
  });
  final directory = Directory(_directory);
  directory.createSync(recursive: true);
  final file = File('${directory.path}${Platform.pathSeparator}$name');
  file.writeAsBytesSync(bytes.buffer.asUint8List());
  expect(file.existsSync(), isTrue);
  expect(bytes.lengthInBytes, greaterThan(0), reason: 'an empty capture is still a capture');
}
