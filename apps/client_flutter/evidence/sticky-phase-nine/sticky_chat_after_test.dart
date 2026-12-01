// CR-12 After：canonical owner↔own-AI 单聊顶部出现紧凑便利贴 banner，
// 正文与目标板合成的同一条便利贴一致。
//
// 运行于含未提交 CR-12 改动的候选工作树。与 Before 使用同一 CaptureRuntime
// 会话、消息、视口、浅色主题；仅在 After 子类中接入工单新增的 repository /
// action 解析，因此不是伪造的旧界面。

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sticky_capture_common.dart';

class _ChatGateway implements StickyGateway {
  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 50,
  }) async => StickyBoardSnapshot(
    items: [StickyNote.fromJson(captureNoteJson())],
    boardRevision: 3,
  );

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async =>
      const StickyClearResult(clearedCount: 1, boardRevision: 4, applied: true);
}

class _AfterChatRuntime extends CaptureRuntime {
  _AfterChatRuntime({required super.fixture, required this.stickyRepository});

  final OfflineStickyRepository stickyRepository;

  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == captureConversationId ? captureAiId : null;

  @override
  OfflineStickyRepository? stickyRepositoryFor(String aiAccountId) =>
      aiAccountId == captureAiId ? stickyRepository : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('capture After canonical owner-AI chat with sticky banner', (
    tester,
  ) async {
    const directory = String.fromEnvironment('CAPTURE_DIR');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (directory.isEmpty) return;
    await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
    useCaptureViewport(tester);

    final gateway = _ChatGateway();
    final repository = OfflineStickyRepository(
      storage: CaptureMemoryPersistence(),
      accountId: captureOwnerId,
      aiAccountId: captureAiId,
      api: () => gateway,
      isOnline: () => true,
    );
    final fixture = CaptureConnection(includeSticky: false);
    final runtime = _AfterChatRuntime(
      fixture: fixture,
      stickyRepository: repository,
    );
    final boundary = GlobalKey();
    addTearDown(runtime.dispose);
    try {
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: WhaleChatApp(model: runtime),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(captureConversationTitle).first);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('composer')), findsOneWidget);
      expect(find.text(captureConversationTitle), findsWidgets);
      expect(find.byKey(const Key('chat-sticky-banner')), findsOneWidget);
      expect(find.text(captureNoteText), findsOneWidget);
      expect(find.textContaining('共 1 条'), findsOneWidget);
      await captureBoundary(
        tester,
        boundary,
        directory,
        'after-chat-canonical-390x844-light.png',
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });
}
