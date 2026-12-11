import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/onboarding_room_host.dart';

/// Before/After evidence for 初次设置 · 第 3 步「创建你的房间」(整合清单 A2).
///
/// This file is evidence tooling, not a normal test: without its
/// `--dart-define` values it skips, so an ordinary `flutter test` run stays
/// green. It drives the real [ClientRuntime] and the real shell
/// ([WhaleChatApp]) against [OnboardingRoomHost] at a fixed 392x844 viewport
/// and the app's light theme, and writes PNGs. The same file runs unchanged in
/// the pristine baseline tree, so the pair differs only by the shipped
/// behaviour, not by the capture harness.
///
/// Run with:
///   flutter test --no-pub test/onboarding_room_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=REPO/apps/client_flutter/evidence/onboarding-room \
///     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=FLUTTER_SDK/bin/cache/artifacts/material_fonts/materialicons-regular.otf
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Future<void> _loadFonts() async {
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
  HttpOverrides.global = null;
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

  testWidgets('capture the onboarding room step ($_mode)', (tester) async {
    tester.view.physicalSize = const Size(392, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final host = (await tester.runAsync(OnboardingRoomHost.start))!;
    ClientRuntime? runtime;
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      runtime?.dispose();
    });
    await tester.runAsync(() async {
      final opened = ClientRuntime();
      await opened.initialize();
      opened.reconnect?.cancel();
      await opened.refreshConversations();
      runtime = opened;
    });
    final model = runtime!;
    expect(
      model.authenticated,
      isTrue,
      reason: 'fixture session: ${model.error}',
    );
    expect(
      model.onboarded,
      isFalse,
      reason: 'a fresh account is in onboarding',
    );

    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundaryKey,
        child: WhaleChatApp(model: model),
      ),
    );
    await _pumpFor(tester);
    expect(find.text('选择你的形象'), findsOneWidget);

    // Step 2 (形象) → step 3 (房间) through the real host avatar routes.
    await tester.tap(find.text('下一步'));
    await _pumpUntil(tester, () => !model.busy);
    expect(model.error, isNull);
    expect(find.text('创建你的房间'), findsOneWidget);
    await _capture(tester, boundaryKey, '$_mode-room-step-initial.png');

    await tester.tap(find.text('生成预览'));
    await _pumpUntil(tester, () => !model.busy);
    await _capture(tester, boundaryKey, '$_mode-room-step-preview.png');

    final confirm = find.widgetWithText(FilledButton, '确认并进入');
    await tester.ensureVisible(confirm);
    await tester.pump();
    await tester.tap(confirm);
    await _pumpUntil(tester, () => !model.busy);
    // Let the shell settle on whatever it shows after the confirmation.
    await _pumpFor(tester, rounds: 10);
    await _capture(tester, boundaryKey, '$_mode-room-step-confirm.png');

    // The capture is evidence, not an assertion about the fix: both trees must
    // run to the end so the pair is produced the same way.
    stdout.writeln(
      'CAPTURE $_mode: error=${model.error} chatEntered=${model.chatEntered} '
      'puts=${host.puts.length} preview=${model.roomPreview}',
    );
  }, timeout: const Timeout(Duration(minutes: 5)));
}

/// Lets both the widget-test frame queue and the runtime's real-event-loop
/// futures progress (same shape as `runtime_offline_world_test.dart`).
Future<void> _pumpFor(
  WidgetTester tester, {
  int rounds = 30,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// The same, until [condition] holds: a save is real file + loopback HTTP
/// work, so a fixed number of rounds is not a reliable wait.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int rounds = 300,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds && !condition(); i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
  // The condition usually turns true on real async work, after the last pump.
  await tester.pump();
  expect(condition(), isTrue, reason: 'timed out waiting for the runtime');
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
  expect(
    bytes.lengthInBytes,
    greaterThan(0),
    reason: 'an empty capture is still a capture',
  );
}
