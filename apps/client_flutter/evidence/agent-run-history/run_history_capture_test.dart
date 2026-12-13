import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_detail_screen.dart';
import 'package:client_flutter/features/agent/agent_run_history_screen.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Real-widget capture of the P4-h1 Agent run history surfaces.
///
/// This harness is **after-only**: it passes the new optional history API to
/// the switch center and mounts the new screens, so it does not compile on the
/// untouched baseline. `switch_center_capture_test.dart` in this directory is
/// the baseline-safe twin that produced `before/switch-center.png`.
///
/// Every scenario uses the same viewport, DPR, light theme and capture fonts;
/// the API boundary is a deterministic fake, not a live host.
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub evidence/agent-run-history/run_history_capture_test.dart `
///     --dart-define=CAPTURE_MODE=after `
///     --dart-define=CAPTURE_DIR=evidence/agent-run-history `
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
///     --dart-define=CAPTURE_ICON_FONT=build/unit_test_assets/fonts/MaterialIcons-Regular.otf
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

final class _CapturePolicyApi implements AgentPolicyApi {
  _CapturePolicyApi(this.snapshot);

  final AgentPolicySnapshot snapshot;

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async => snapshot;

  @override
  Future<AgentPolicySnapshot> putPolicy(
    String aiId,
    AgentPolicy policy,
  ) async => snapshot;
}

/// Read-only history boundary plus the single-run projection the existing
/// timeline consumes. No host, network or model is involved.
final class _CaptureHistoryApi implements AgentRunHistoryApi {
  final stream = StreamController<AgentRunEvent>.broadcast();
  List<AgentRunSummary> rows = const <AgentRunSummary>[];
  Object? error;
  AgentRunState state = AgentRunState(
    runId: 'run-3',
    status: AgentRunStatus.running,
    lastSeq: 0,
  );

  @override
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  }) async {
    final failure = error;
    if (failure != null) throw failure;
    return rows;
  }

  @override
  Future<AgentRunState> getRun(String runId) async => state;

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

AgentRunSummary _row({
  required String runId,
  required AgentRunStatus status,
  required int minute,
  int toolsExecuted = 2,
  String? errorCode,
  String? finalMessageId,
}) => AgentRunSummary.fromJson({
  'runId': runId,
  'aiId': 'ai-1',
  'conversationId': 'direct-1',
  'status': status.wire,
  'policyRevision': 3,
  'toolsExecuted': toolsExecuted,
  'createdAt': '2026-12-13T09:${minute.toString().padLeft(2, '0')}:00Z',
  'updatedAt': '2026-12-13T09:${minute.toString().padLeft(2, '0')}:30Z',
  'completedAt': status.isTerminal
      ? '2026-12-13T09:${minute.toString().padLeft(2, '0')}:40Z'
      : null,
  'errorCode': ?errorCode,
  'finalMessageId': ?finalMessageId,
});

AgentRunEvent _event(
  int seq,
  String type, {
  Map<String, Object?> extra = const {},
}) => AgentRunEvent.fromJson({
  'seq': seq,
  'type': type,
  'runId': 'run-3',
  'at': '2026-12-13T09:41:00Z',
  ...extra,
});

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

  testWidgets('captures the history entry, list, states and detail', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _CaptureHistoryApi();
    final policy = _CapturePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 1,
        policy: AgentPolicy.initial(),
      ),
    );
    final runs = [
      _row(
        runId: 'run-3',
        status: AgentRunStatus.running,
        minute: 41,
        toolsExecuted: 1,
      ),
      _row(
        runId: 'run-2',
        status: AgentRunStatus.failed,
        minute: 28,
        toolsExecuted: 3,
        errorCode: 'host_restart',
      ),
      _row(
        runId: 'run-1',
        status: AgentRunStatus.completed,
        minute: 12,
        toolsExecuted: 2,
        finalMessageId: 'msg-1',
      ),
    ];

    Future<GlobalKey> show(Widget home) async {
      final boundary = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _theme(),
            home: home,
          ),
        ),
      );
      await _settle(tester);
      return boundary;
    }

    // Same scenario as before/switch-center.png, plus the connected history
    // API the settings route passes in the real client.
    var boundary = await show(
      AgentSwitchCenterScreen(
        api: policy,
        historyApi: api,
        profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
      ),
    );
    await _capture(tester, boundary, 'switch-center.png');

    api.rows = runs;
    boundary = await show(AgentRunHistoryScreen(api: api, aiId: 'ai-1'));
    await _capture(tester, boundary, 'history-list.png');

    api.rows = const <AgentRunSummary>[];
    boundary = await show(AgentRunHistoryScreen(api: api, aiId: 'ai-1'));
    await _capture(tester, boundary, 'history-empty.png');

    api
      ..rows = runs
      ..error = StateError('host unavailable');
    boundary = await show(AgentRunHistoryScreen(api: api, aiId: 'ai-1'));
    await _capture(tester, boundary, 'history-error.png');
    api.error = null;

    api.state = AgentRunState(
      runId: 'run-2',
      status: AgentRunStatus.failed,
      lastSeq: 12,
    );
    boundary = await show(AgentRunDetailScreen(run: runs[1], api: api));
    await _capture(tester, boundary, 'history-detail-failed.png');

    api.state = AgentRunState(
      runId: 'run-3',
      status: AgentRunStatus.running,
      lastSeq: 0,
    );
    boundary = await show(AgentRunDetailScreen(run: runs[0], api: api));
    api.stream
      ..add(_event(1, 'run_started'))
      ..add(_event(2, 'text_delta', extra: const {'text': '我先看一下今天的安排。'}))
      ..add(
        _event(
          3,
          'tool_requested',
          extra: const {
            'toolCallId': 'call-1',
            'toolName': 'file.write',
            'tier': 'write',
            'argumentsSummary': 'path=schedule.txt',
          },
        ),
      )
      ..add(
        _event(
          4,
          'approval_requested',
          extra: const {
            'approvalId': 'approval-1',
            'toolCallId': 'call-1',
            'toolName': 'file.write',
            'tier': 'write',
            'argumentsSummary': 'path=schedule.txt',
            'reason': '保存今天安排',
            'expiresAt': '2099-01-01T00:00:00Z',
          },
        ),
      );
    await _settle(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('agent-run-timeline')),
      320,
      scrollable: find.byType(Scrollable).first,
    );
    await _capture(tester, boundary, 'history-detail-running.png');

    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
