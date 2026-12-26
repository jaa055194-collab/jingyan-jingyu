import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_run_history_screen.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// After-retirement capture (read-only history + banner) for G8.
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

final class _HistoryApi implements AgentRunHistoryApi {
  @override
  Future<AgentRunState> getRun(String runId) async =>
      AgentRunState(runId: runId, status: AgentRunStatus.completed, lastSeq: 0);

  @override
  Future<List<AgentRunSummary>> listRuns({int limit = 20, String? aiId}) async => [
    AgentRunSummary(
      runId: 'run-old-2',
      aiId: 'ai-1',
      conversationId: 'conv-1',
      status: AgentRunStatus.completed,
      policyRevision: 3,
      toolsExecuted: 2,
      createdAt: DateTime.utc(2026, 12, 20, 9, 30),
      updatedAt: DateTime.utc(2026, 12, 20, 9, 31),
      completedAt: DateTime.utc(2026, 12, 20, 9, 31),
      finalMessageId: 'message-old-2',
    ),
    AgentRunSummary(
      runId: 'run-old-1',
      aiId: 'ai-1',
      conversationId: 'conv-1',
      status: AgentRunStatus.failed,
      policyRevision: 2,
      toolsExecuted: 0,
      createdAt: DateTime.utc(2026, 12, 19, 21, 5),
      updatedAt: DateTime.utc(2026, 12, 19, 21, 6),
      completedAt: DateTime.utc(2026, 12, 19, 21, 6),
      errorCode: 'host_restart',
    ),
  ];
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

  testWidgets('captures retired Agent run history screen', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: AgentRunHistoryScreen(api: _HistoryApi(), aiId: 'ai-1'),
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
    final file = File('$_directory/$_mode/history-390x844-light.png');
    await tester.runAsync(() async {
      file.parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
    });
    debugPrint('capture $_mode/history-390x844-light.png bytes=${png!.lengthInBytes}');
    expect(find.text('Agent 运行历史'), findsOneWidget);
    expect(find.byKey(const Key('agent-retirement-banner')), findsOneWidget);
    expect(find.byKey(const Key('agent-run-history-row-run-old-2')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
