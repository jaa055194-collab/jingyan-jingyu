// CR-12 After-only：真实 `StickyNotesScreen` 目标板状态捕获。
//
// 目标板是 CR-12 新增界面，基线不存在，因此本文件只产 After 截图；README
// 会明确写“新增界面无 Before”。所有便利贴正文、到期、冲突行均为合成数据。
//
// 运行于含未提交 CR-12 改动的候选工作树：
//   flutter test --no-pub evidence/sticky-phase-nine/sticky_board_after_test.dart \
//     --dart-define=CAPTURE_DIR=<绝对输出目录> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/sticky/sticky_notes_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'sticky_capture_common.dart';

const _reminderDue = '2026-12-01T00:00:00.000Z';

class _BoardGateway implements StickyGateway {
  bool online = true;
  bool conflictOnClear = false;
  StickyBoardSnapshot board = StickyBoardSnapshot(
    items: [
      StickyNote.fromJson(captureNoteJson()),
      StickyNote.fromJson(
        captureNoteJson(
          id: 'sticky-2',
          text: '周六一起整理房间',
          kind: 'promise',
          quote: null,
          dueAt: null,
          utcOffsetMinutes: null,
        ),
      ),
    ],
    boardRevision: 3,
  );

  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 50,
  }) async {
    if (!online) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    return board;
  }

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async {
    if (!online) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    if (conflictOnClear) {
      throw const HostRequestException(Failure(FailureCode.conflict, '冲突'));
    }
    final result = StickyClearResult(
      clearedCount: board.items.length,
      boardRevision: board.boardRevision + 1,
      applied: true,
    );
    board = StickyBoardSnapshot(
      items: const [],
      boardRevision: result.boardRevision,
    );
    return result;
  }
}

class _BoardActions implements StickyActions {
  List<StickyNote> reminderRows = const [];

  @override
  Future<StickyNote> setDue(
    String aiId,
    String noteId, {
    required int expectedRevision,
    DateTime? dueAt,
    int? utcOffsetMinutes,
  }) async => StickyNote.fromJson(
    captureNoteJson(
      revision: expectedRevision + 1,
      dueAt: dueAt?.toUtc().toIso8601String(),
      utcOffsetMinutes: utcOffsetMinutes,
    ),
  );

  @override
  Future<StickyUpgradeResult> upgrade(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async => throw StateError('capture does not upgrade');

  @override
  Future<List<StickyNote>> reminders(String aiId) async => reminderRows;

  @override
  Future<StickyNote> ackReminder(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async => throw StateError('capture does not acknowledge');
}

({OfflineStickyRepository repo, _BoardGateway gateway, _BoardActions actions})
_harness({bool online = true, StickyBoardSnapshot? board}) {
  final gateway = _BoardGateway();
  if (board != null) gateway.board = board;
  gateway.online = online;
  final storage = CaptureMemoryPersistence();
  final repo = OfflineStickyRepository(
    storage: storage,
    accountId: captureOwnerId,
    aiAccountId: captureAiId,
    api: () => gateway,
    isOnline: () => gateway.online,
    newOperationId: () => 'capture-clear-1',
  );
  return (repo: repo, gateway: gateway, actions: _BoardActions());
}

Future<void> _pump(
  WidgetTester tester,
  OfflineStickyRepository repo,
  _BoardActions actions, {
  ThemeMode themeMode = ThemeMode.light,
  double textScale = 1,
  bool reduceMotion = false,
  GlobalKey? boundary,
}) async {
  final screen = StickyNotesScreen(
    repository: repo,
    actions: actions,
    aiAccountId: captureAiId,
    aiDisplayName: captureAiName,
  );
  final app = MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAppTheme(Brightness.light),
    darkTheme: buildAppTheme(Brightness.dark),
    themeMode: themeMode,
    builder: (context, child) => MediaQuery(
      data: MediaQuery.of(context).copyWith(
        textScaler: TextScaler.linear(textScale),
        disableAnimations: reduceMotion,
      ),
      child: child!,
    ),
    home: screen,
  );
  await tester.pumpWidget(
    boundary == null ? app : RepaintBoundary(key: boundary, child: app),
  );
  await tester.pumpAndSettle();
}

Future<void> _jumpTop(WidgetTester tester) async {
  final scrollable = find
      .descendant(
        of: find.byType(StickyNotesScreen),
        matching: find.byType(Scrollable),
      )
      .first;
  final position = tester.state<ScrollableState>(scrollable).position;
  position.jumpTo(0);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const directory = String.fromEnvironment('CAPTURE_DIR');
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  Future<void> requireEnvironment(WidgetTester tester) async {
    if (directory.isEmpty) return;
    await loadCaptureFonts(cjkPath: cjk, iconPath: icons);
    useCaptureViewport(tester);
  }

  Future<bool> capture(
    WidgetTester tester,
    GlobalKey boundary,
    String name,
  ) async {
    if (directory.isEmpty) return false;
    await captureBoundary(tester, boundary, directory, name);
    return true;
  }

  testWidgets('content state', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness();
    final boundary = GlobalKey();
    await _pump(tester, h.repo, h.actions, boundary: boundary);
    expect(find.text('便利贴 · $captureAiName'), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-2')), findsOneWidget);
    expect(find.text(captureNoteText), findsOneWidget);
    expect(find.text('周六一起整理房间'), findsOneWidget);
    expect(find.byKey(const Key('sticky-edit-due-sticky-1')), findsOneWidget);
    expect(find.byKey(const Key('sticky-upgrade-sticky-1')), findsOneWidget);
    await capture(
      tester,
      boundary,
      'after-sticky-board-content-390x844-light.png',
    );
  });

  testWidgets('empty state', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness(
      board: const StickyBoardSnapshot(items: [], boardRevision: 0),
    );
    final boundary = GlobalKey();
    await _pump(tester, h.repo, h.actions, boundary: boundary);
    expect(find.byKey(const Key('sticky-empty')), findsOneWidget);
    expect(find.text('目标板还是空的'), findsOneWidget);
    await capture(
      tester,
      boundary,
      'after-sticky-board-empty-390x844-light.png',
    );
  });

  testWidgets('offline cache with pending clear', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness();
    final boundary = GlobalKey();
    await _pump(tester, h.repo, h.actions, boundary: boundary);
    h.gateway.online = false;
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('companion-offline-banner')), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-clear-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();
    await _jumpTop(tester);
    expect(find.byKey(const Key('sticky-pending-clear')), findsOneWidget);
    expect(find.textContaining('清空待同步'), findsWidgets);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    await capture(
      tester,
      boundary,
      'after-sticky-board-offline-pending-clear-390x844-light.png',
    );
  });

  testWidgets('clear conflict pulls latest host board', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness();
    final boundary = GlobalKey();
    await _pump(tester, h.repo, h.actions, boundary: boundary);
    h.gateway.online = false;
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();

    h.gateway.online = true;
    h.gateway.conflictOnClear = true;
    h.gateway.board = StickyBoardSnapshot(
      items: [
        StickyNote.fromJson(
          captureNoteJson(
            id: 'other-device',
            text: '另一台设备新增',
            kind: 'idea',
            quote: null,
            dueAt: null,
            utcOffsetMinutes: null,
            revision: 1,
            boardRevision: 9,
          ),
        ),
      ],
      boardRevision: 9,
    );
    // Memory-only repository I/O: await it inside the widget-test fake-async
    // zone. Wrapping it in runAsync would leave the repository's serial tail
    // completing in another zone and the refresh spinner would never settle.
    await h.repo.flush();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    await _jumpTop(tester);
    expect(find.byKey(const Key('sticky-conflict')), findsOneWidget);
    expect(find.textContaining('冲突'), findsWidgets);
    expect(find.byKey(const Key('sticky-note-other-device')), findsOneWidget);
    expect(find.text('宿主已清空便利贴。'), findsNothing);
    await capture(
      tester,
      boundary,
      'after-sticky-board-conflict-390x844-light.png',
    );
  });

  testWidgets('due reminder page site', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final note = StickyNote.fromJson(captureNoteJson(dueAt: _reminderDue));
    final h = _harness(
      board: StickyBoardSnapshot(items: [note], boardRevision: 3),
    );
    h.actions.reminderRows = [note];
    final boundary = GlobalKey();
    await _pump(tester, h.repo, h.actions, boundary: boundary);
    expect(find.byKey(const Key('sticky-reminder-sticky-1')), findsOneWidget);
    expect(find.textContaining('到期：'), findsWidgets);
    await capture(
      tester,
      boundary,
      'after-sticky-board-due-reminder-390x844-light.png',
    );
  });

  testWidgets('dark theme content', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness();
    final boundary = GlobalKey();
    await _pump(
      tester,
      h.repo,
      h.actions,
      themeMode: ThemeMode.dark,
      boundary: boundary,
    );
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    await capture(
      tester,
      boundary,
      'after-sticky-board-content-390x844-dark.png',
    );
  });

  testWidgets('large text and reduced motion', (tester) async {
    if (directory.isEmpty) return;
    await requireEnvironment(tester);
    final h = _harness();
    final boundary = GlobalKey();
    await _pump(
      tester,
      h.repo,
      h.actions,
      textScale: 1.3,
      reduceMotion: true,
      boundary: boundary,
    );
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await capture(
      tester,
      boundary,
      'after-sticky-board-large-text-reduced-motion-390x844-light.png',
    );
  });
}
