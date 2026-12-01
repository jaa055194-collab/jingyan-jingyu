// CR-12 After：记忆与陪伴首页新增「便利贴」入口 + 收件箱新增 sticky_candidate。
//
// 运行于含未提交 CR-12 改动的候选工作树：
//   flutter test --no-pub evidence/sticky-phase-nine/sticky_entry_inbox_after_test.dart \
//     --dart-define=CAPTURE_DIR=<绝对输出目录> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
//
// 与 Before 驱动使用同一 CaptureConnection/CaptureRuntime/合成账号与收件箱
// 前三条数据；唯一新增为本工单的入口和第四张 sticky_candidate 卡。

import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/companion/proposal_inbox_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'sticky_capture_common.dart';

class _EntryGateway implements StickyGateway {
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

class _AfterCaptureRuntime extends CaptureRuntime {
  _AfterCaptureRuntime({
    required super.fixture,
    required this.stickyRepository,
  });

  final OfflineStickyRepository stickyRepository;

  @override
  OfflineStickyRepository? stickyRepositoryFor(String aiAccountId) =>
      aiAccountId == captureAiId ? stickyRepository : null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'capture After companion home with sticky entry and inbox candidate',
    (tester) async {
      const directory = String.fromEnvironment('CAPTURE_DIR');
      const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
      const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
      if (directory.isEmpty) return;
      await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
      useCaptureViewport(tester);

      final gateway = _EntryGateway();
      final repository = OfflineStickyRepository(
        storage: CaptureMemoryPersistence(),
        accountId: captureOwnerId,
        aiAccountId: captureAiId,
        api: () => gateway,
        isOnline: () => true,
      );
      final fixture = CaptureConnection(includeSticky: true);
      final runtime = _AfterCaptureRuntime(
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

        await tester.tap(find.byTooltip('设置'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsScreen), findsOneWidget);
        await scrollToEnd(tester, find.byType(SettingsScreen));
        await tester.tap(find.byKey(const Key('open-companion')));
        await tester.pumpAndSettle();

        expect(find.byType(CompanionHomeScreen), findsOneWidget);
        expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
        final homePosition = await scrollToTop(
          tester,
          find.byType(CompanionHomeScreen),
        );
        expect(homePosition.pixels, 0, reason: 'After home top anchor');
        final stickyEntry = find.byKey(const Key('open-sticky-notes'));
        expect(stickyEntry, findsOneWidget);
        final entryRect = tester.getRect(stickyEntry);
        expect(entryRect.top, greaterThanOrEqualTo(0));
        expect(
          entryRect.bottom,
          lessThanOrEqualTo(844),
          reason: 'sticky entry must be visible at the same top anchor',
        );
        expect(find.text('便利贴'), findsWidgets);
        expect(find.text('记忆与陪伴'), findsWidgets);
        await captureBoundary(
          tester,
          boundary,
          directory,
          'after-companion-home-390x844-light.png',
        );

        await tester.ensureVisible(
          find.byKey(const Key('open-proposal-inbox')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('open-proposal-inbox')));
        await tester.pumpAndSettle();
        expect(find.byType(ProposalInboxScreen), findsOneWidget);
        expect(
          find.byKey(const Key('inbox-item-sticky_candidate:sticky-1')),
          findsOneWidget,
        );
        expect(find.textContaining('便利贴候选'), findsOneWidget);
        expect(find.textContaining('她提议生成便利贴'), findsOneWidget);
        expect(
          find.byKey(const Key('inbox-item-about_me:proposal-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('inbox-item-diary_share:offer-1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('inbox-item-commitment_candidate:commitment-2')),
          findsOneWidget,
        );
        await captureBoundary(
          tester,
          boundary,
          directory,
          'after-inbox-390x844-light.png',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
}
