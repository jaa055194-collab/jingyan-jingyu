import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/agent/agent_run_timeline.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Real-widget Before/After capture of the run timeline for the global run
/// queue ticket (C4). The harness imports only APIs that already exist at the
/// baseline head and feeds the controller a queued run through the ordinary
/// wire JSON, so the byte-identical file produces the Before captures on the
/// clean base and the After captures once the client model knows `queued`.
///
/// Run from apps/client_flutter:
///
/// ```powershell
/// flutter test --no-pub evidence/agent-queue/agent_queue_capture_test.dart `
///   --dart-define=CAPTURE_MODE=before `
///   --dart-define=CAPTURE_DIR=evidence/agent-queue `
///   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
///   --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
/// ```
///
/// Scenario: the owner's second request arrives while the first Agent run is
/// still active, so the host reports the second run as `queued` with queue
/// position 1. At the baseline that status is not part of the client model, so
/// the same wire response renders the controller's "cannot read state" notice;
/// after the change the timeline shows 「任务正在排队中（第 1 位）」.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

/// Fixture: run-1 is still active on the host; run-2 is queued behind it.
final class _QueuedRunFixture implements AgentRunsApi {
  final StreamController<AgentRunEvent> stream =
      StreamController<AgentRunEvent>.broadcast();

  @override
  Future<AgentRunState> getRun(String runId) async =>
      AgentRunState.fromJson(<String, Object?>{
        'runId': runId,
        'status': 'queued',
        'lastSeq': 3,
        'queuePosition': 1,
      });

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) =>
      stream.stream;

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {}

  @override
  Future<void> cancelRun(String runId) async {}

  @override
  Future<void> steer(String runId, String text) async {}
}

Future<void> _loadFonts() async {
  final cjkBytes = await File(_cjk).readAsBytes();
  final iconBytes = await File(_icons).readAsBytes();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  await _settle(tester);
  final render =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      expect((image.width, image.height), (390.0, 844.0));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  final file = File('$_directory/$_mode/$name');
  await tester.runAsync(() async {
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
  });
  debugPrint('capture $_mode/$name bytes=${png!.lengthInBytes}');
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

  testWidgets('captures the run timeline with a queued second run', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _QueuedRunFixture();
    addTearDown(api.stream.close);
    final controller = AgentRunController(
      api: api,
      clock: () => DateTime.utc(2026, 12, 12, 12),
    );
    addTearDown(controller.dispose);
    await controller.watch('run-2');

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(body: AgentRunTimeline(controller: controller)),
        ),
      ),
    );
    await _capture(tester, boundary, 'run-timeline-queued.png');
    expect(tester.takeException(), isNull);
  });
}
