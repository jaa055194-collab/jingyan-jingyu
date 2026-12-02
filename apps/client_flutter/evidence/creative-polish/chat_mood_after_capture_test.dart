// CR-04 After：canonical owner↔own-AI 单聊的头部下方出现「今日天气」常驻条，
// 点开是「情绪天气」面板；天气读数全部来自宿主回执（这里的 fake transport 只
// 返回与宿主完全同形的 JSON，由生产 MoodApi 严格解析）。
//
// 运行于含本工单改动的 wt/mood 工作树，与 Before 使用同一 Capture fixture
// （合成账号/会话/消息、390x844 DPR1 浅色、生产 ChatPane）。After-only 的
// moodApiFor/stickyAiForConversation 接线只出现在本文件，不污染 Before。
//
// 运行（apps/client_flutter 下）：
// flutter test --no-pub --reporter expanded evidence/creative-polish/chat_mood_after_capture_test.dart `
//   --dart-define=CAPTURE_DIR=<绝对 evidence/creative-polish 目录> `
//   --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//   --dart-define=CAPTURE_ICON_FONT=<Flutter SDK>\bin\cache\artifacts\material_fonts\MaterialIcons-Regular.otf

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/mood_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;
import 'mood_capture_common.dart';

const _todayPath = '/api/v1/ai-profiles/$captureAiAccountId/mood/today';
const _settingsPath = '/api/v1/ai-profiles/$captureAiAccountId/mood/settings';

/// Receipt-shaped fixture transport: exact host JSON only, no socket, no retry.
class _CaptureMoodConnection extends HostConnection {
  _CaptureMoodConnection()
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path == _todayPath && method == 'GET') {
      return captureMoodTodayJson();
    }
    if (path == _settingsPath && method == 'GET') {
      return captureMoodSettingsJson(allowInferred: true);
    }
    throw StateError('unexpected $method $path');
  }
}

class _AfterMoodModel extends TestShellModel {
  _AfterMoodModel(this.connection);

  final _CaptureMoodConnection connection;
  Object? sessionContext = 'capture-session';

  @override
  Object? get ownAiSessionContext => sessionContext;

  @override
  List<ShellOwnedAi> get ownAiAccounts => const <ShellOwnedAi>[
    ShellOwnedAi(
      accountId: captureAiAccountId,
      displayName: captureAiDisplayName,
      disabled: false,
    ),
  ];

  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == captureConversationId ? captureAiAccountId : null;

  @override
  MoodApi? moodApiFor(String aiAccountId) =>
      aiAccountId == captureAiAccountId && authenticated && online && !locked
      ? MoodApi(connection)
      : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture After: mood weather strip and its settings sheet', (
    tester,
  ) async {
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (directory.isEmpty) return;
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
    useCaptureViewport(tester);

    final model = _AfterMoodModel(_CaptureMoodConnection());
    configureMoodCaptureModel(model);
    final boundary = GlobalKey();
    try {
      await tester.pumpWidget(
        buildMoodCaptureApp(boundary: boundary, model: model),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsOneWidget);
      final strip = find.byKey(const Key('chat-mood-strip'));
      expect(strip, findsOneWidget);
      expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'chat-mood-after-390x844-light.png',
      );

      await tester.tap(strip);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat-mood-sheet')), findsOneWidget);
      expect(find.text('情绪天气'), findsOneWidget);
      expect(find.text('今天你的天气'), findsOneWidget);
      expect(find.textContaining('只保存宿主设置'), findsOneWidget);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'chat-mood-after-sheet-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
