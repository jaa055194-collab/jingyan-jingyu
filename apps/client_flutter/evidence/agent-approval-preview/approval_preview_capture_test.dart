import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_approval_card.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Real-widget capture of the Agent approval card for the C1 write-payload
/// preview. The harness imports only APIs that exist at the base head, so the
/// byte-identical file produces the Before capture on the clean base and the
/// After capture once the client parses and renders the preview.
///
/// Run from apps/client_flutter:
///
/// ```powershell
/// flutter test --no-pub evidence/agent-approval-preview/approval_preview_capture_test.dart `
///   --dart-define=CAPTURE_MODE=before `
///   --dart-define=CAPTURE_DIR=evidence/agent-approval-preview `
///   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
///   --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
/// ```
///
/// The fixture is one host-shaped `approval_requested` event per shot: the
/// body-free `argumentsSummary` the host already sends plus the new optional
/// `preview` / `previewTruncated` fields a C1 host adds. The base client
/// ignores the unknown fields, so both runs render the same event through the
/// same real parser, controller and card.
///
/// Scenario: one write approval per shot, 390x844, DPR 1, light theme, card
/// mounted at the top of a scrollable column exactly like the chat surface.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

/// The body-free summary the host already projects for these tools.
const _sendSummary = '{"conversationId":"conv-1","text":"[provided]"}';
const _scheduleSummary =
    '{"conversationId":"conv-1","text":"[provided]","deliverAt":"2026-12-12T11:00:00.000Z"}';

/// A short preview as a C1 host would send it.
const _shortPreview = '今晚七点一起吃饭吧，我订了靠窗的位置。';

/// A preview the host already sliced to its 280-rune cap.
final _cappedPreview = String.fromCharCodes([
  for (var index = 0; index < 280; index++) _seed[index % _seed.length],
]);
final _seed = '明天上午十点提醒我给妈妈打电话，顺便把体检报告带上。'.runes.toList();

final class _CaptureRunApi implements AgentRunsApi {
  final stream = StreamController<AgentRunEvent>.broadcast();

  @override
  Future<AgentRunState> getRun(String runId) async =>
      AgentRunState(runId: runId, status: AgentRunStatus.running, lastSeq: 0);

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

  testWidgets('captures the write approval card with and without truncation', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    Future<void> shot(
      String name, {
      required String toolName,
      required String summary,
      required String preview,
      required bool truncated,
    }) async {
      final api = _CaptureRunApi();
      final controller = AgentRunController(
        api: api,
        clock: () => DateTime.utc(2026, 12, 11, 10, 1),
      );
      addTearDown(controller.dispose);
      addTearDown(api.stream.close);
      await controller.watch('run-1');
      api.stream.add(
        AgentRunEvent.fromJson({
          'seq': 1,
          'type': 'approval_requested',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:04Z',
          'approvalId': 'approval-1',
          'callId': 'call-1',
          'toolName': toolName,
          'tier': 'write',
          'argumentsSummary': summary,
          'expiresAt': '2026-12-11T10:02:00Z',
          'preview': preview,
          'previewTruncated': truncated,
        }),
      );
      await tester.pump();
      await tester.pump();
      expect(controller.approvals, hasLength(1));

      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: AgentApprovalCard(
                  request: controller.approvals.single,
                  now: DateTime.utc(2026, 12, 11, 10, 1),
                  onDecision: (_) {},
                  onDenyAndStop: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await _capture(tester, boundary, name);
    }

    await shot(
      'approval-preview-send.png',
      toolName: 'send_message',
      summary: _sendSummary,
      preview: _shortPreview,
      truncated: false,
    );
    await shot(
      'approval-preview-truncated.png',
      toolName: 'create_scheduled_message',
      summary: _scheduleSummary,
      preview: _cappedPreview,
      truncated: true,
    );
    expect(tester.takeException(), isNull);
  });
}
