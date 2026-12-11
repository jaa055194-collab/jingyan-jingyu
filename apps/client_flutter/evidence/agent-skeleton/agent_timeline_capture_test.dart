import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_controller.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

/// After-state capture for the complete-Agent run timeline.
///
/// The fake API only supplies the documented run/event wire contract; the
/// rendering path is the real controller and real `ChatPane` timeline.
/// Without CAPTURE_* defines this file skips ordinary `flutter test` runs.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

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

final class _CaptureModel extends TestShellModel {
  _CaptureModel() {
    ready = true;
    onboarded = true;
    chatEntered = true;
    busy = false;
    locked = false;
    online = true;
    error = null;
    splashVideoSeen = true;
    selectedConversationId = 'direct-ai';
    conversations = const [ShellConversation(id: 'direct-ai', title: '小鲸')];
    messages = const [
      ShellMessage(id: 'user-1', text: '帮我整理今天的安排', outgoing: true),
      ShellMessage(id: 'ai-1', text: '好的，我先看一下你的日历。'),
    ];
    connectedAccountId = 'alice';
  }

  @override
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
  ];
  @override
  Object? get ownAiSessionContext => 'capture-session';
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
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
    ),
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

  testWidgets('captures the populated Agent run timeline', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final api = _CaptureRunApi();
    addTearDown(api.stream.close);
    final controller = AgentRunController(
      api: api,
      clock: () => DateTime.utc(2026, 12, 11, 10, 1),
    );
    addTearDown(controller.dispose);
    await controller.watch('run-1');
    api.stream
      ..add(
        AgentRunEvent.fromJson({
          'seq': 1,
          'type': 'run_started',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:00Z',
          'aiId': 'ai-1',
          'conversationId': 'direct-ai',
          'sourceMessageId': 'message-1',
          'policyRevision': 1,
        }),
      )
      ..add(
        AgentRunEvent.fromJson({
          'seq': 2,
          'type': 'text_delta',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:01Z',
          'delta': '我在整理',
        }),
      )
      ..add(
        AgentRunEvent.fromJson({
          'seq': 3,
          'type': 'tool_requested',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:02Z',
          'callId': 'call-1',
          'toolName': 'write',
          'tier': 'write',
          'argumentsSummary': 'path=schedule.txt',
        }),
      )
      ..add(
        AgentRunEvent.fromJson({
          'seq': 4,
          'type': 'tool_running',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:03Z',
          'callId': 'call-1',
          'toolName': 'write',
          'tier': 'write',
        }),
      )
      ..add(
        AgentRunEvent.fromJson({
          'seq': 5,
          'type': 'approval_requested',
          'runId': 'run-1',
          'at': '2026-12-11T10:00:04Z',
          'approvalId': 'approval-1',
          'callId': 'call-1',
          'toolName': 'write',
          'tier': 'write',
          'argumentsSummary': 'path=schedule.txt',
          'expiresAt': '2026-12-11T10:02:00Z',
        }),
      );
    await tester.pump();
    await tester.pump();

    final model = _CaptureModel();
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: Scaffold(
            body: ChatPane(
              model: model,
              agentRun: controller,
              agentModeEnabled: (_) => true,
            ),
          ),
        ),
      ),
    );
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
    final file = File('$_directory/$_mode/chat-agent-on.png');
    await tester.runAsync(() async {
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    });
    debugPrint('capture $_mode/chat-agent-on.png bytes=${png!.lengthInBytes}');
    expect(controller.entries, isNotEmpty);
    expect(controller.approvals.single.tier, AgentToolTier.write);
    expect(tester.takeException(), isNull);
  });
}
