import 'dart:convert';

import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/sticky/sticky_notes_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _ai = 'ai-1';

Map<String, Object?> _noteJson({
  String id = 'sticky-1',
  String text = '周五交报告',
  String? dueAt = '2026-12-05T02:00:00.000Z',
  int? utcOffsetMinutes = 480,
  int revision = 2,
  int boardRevision = 3,
  String? reminderDeliveredAt,
}) => {
  'id': id,
  'aiAccountId': _ai,
  'conversationId': 'owner-ai-direct',
  'kind': 'todo',
  'text': text,
  'quote': '周五要交报告',
  'sourceMessageIds': ['message-1'],
  'status': 'confirmed',
  'revision': revision,
  'boardRevision': boardRevision,
  'dueAt': dueAt,
  'utcOffsetMinutes': utcOffsetMinutes,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': null,
  'upgradedCommitmentId': null,
  'reminderDeliveredAt': reminderDeliveredAt,
};

class _MemoryStore implements ClientPersistence {
  Map<String, Object?>? value;
  @override
  Future<Map<String, Object?>?> read() async => value == null
      ? null
      : jsonDecode(jsonEncode(value)) as Map<String, Object?>;

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    value = jsonDecode(jsonEncode(snapshot)) as Map<String, Object?>;
  }
}

class _FakeGateway implements StickyGateway {
  bool online = true;
  bool failConflict = false;
  StickyBoardSnapshot board = StickyBoardSnapshot(
    items: [StickyNote.fromJson(_noteJson())],
    boardRevision: 3,
  );
  final List<(int, String)> clears = [];
  var nextBoard = 4;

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
    if (failConflict) {
      throw const HostRequestException(Failure(FailureCode.conflict, '冲突'));
    }
    clears.add((expectedBoardRevision, clientOperationId));
    final result = StickyClearResult(
      clearedCount: board.items.length,
      boardRevision: nextBoard++,
      applied: true,
    );
    board = StickyBoardSnapshot(items: const [], boardRevision: result.boardRevision);
    return result;
  }
}

class _FakeActions implements StickyActions {
  final List<(int, DateTime?, int?)> dueWrites = [];
  final List<(String, int)> upgrades = [];
  final List<(String, int)> ackCalls = [];
  StickyNote? dueReceipt;
  StickyNote? upgradeNote;
  List<StickyNote> reminderRows = const [];

  @override
  Future<StickyNote> setDue(
    String aiId,
    String noteId, {
    required int expectedRevision,
    DateTime? dueAt,
    int? utcOffsetMinutes,
  }) async {
    dueWrites.add((expectedRevision, dueAt, utcOffsetMinutes));
    return dueReceipt ??
        StickyNote.fromJson(
          _noteJson(
            revision: expectedRevision + 1,
            boardRevision: 4,
            dueAt: dueAt?.toUtc().toIso8601String(),
            utcOffsetMinutes: utcOffsetMinutes,
          ),
        );
  }

  @override
  Future<StickyUpgradeResult> upgrade(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async {
    upgrades.add((noteId, expectedRevision));
    final note = upgradeNote;
    if (note == null) throw StateError('missing upgrade fixture');
    return StickyUpgradeResult(
      note: note,
      commitment: Commitment.fromJson({
        'id': 'commitment-1',
        'status': 'candidate',
        'title': note.text,
        'detail': null,
        'quote': note.quote,
        'startsAt': note.dueAt!.toUtc().toIso8601String(),
        'endsAt': null,
        'utcOffsetMinutes': note.utcOffsetMinutes!,
        'evidenceLevel': 'user_stated',
        'source': 'sticky_note',
        'confidence': 100,
        'decidedAt': null,
        'completedAt': null,
        'candidateExpiresAt': '2026-12-06T02:00:00.000Z',
        'createdAt': '2026-11-29T02:00:00.000Z',
        'reminders': <Object?>[],
      }),
      boardRevision: note.boardRevision,
    );
  }

  @override
  Future<List<StickyNote>> reminders(String aiId) async => reminderRows;

  @override
  Future<StickyNote> ackReminder(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async {
    ackCalls.add((noteId, expectedRevision));
    return StickyNote.fromJson(
      _noteJson(
        id: noteId,
        revision: expectedRevision + 1,
        reminderDeliveredAt: '2026-12-05T02:01:00.000Z',
      ),
    );
  }
}

({
  OfflineStickyRepository repo,
  _MemoryStore store,
  _FakeGateway gateway,
  _FakeActions actions,
})
_harness({bool online = true}) {
  final store = _MemoryStore();
  final gateway = _FakeGateway()..online = online;
  final repo = OfflineStickyRepository(
    storage: store,
    accountId: 'owner',
    aiAccountId: _ai,
    api: () => gateway,
    isOnline: () => gateway.online,
    newOperationId: () => 'op-test',
  );
  return (
    repo: repo,
    store: store,
    gateway: gateway,
    actions: _FakeActions(),
  );
}

void main() {
  Future<void> pump(
    WidgetTester tester,
    OfflineStickyRepository repo,
    _FakeActions actions,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: StickyNotesScreen(
          repository: repo,
          actions: actions,
          aiAccountId: _ai,
          aiDisplayName: '小鲸',
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('board renders confirmed notes, due and type labels', (tester) async {
    final h = _harness();
    await pump(tester, h.repo, h.actions);
    expect(find.text('便利贴 · 小鲸'), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    expect(find.text('周五交报告'), findsOneWidget);
    expect(find.textContaining('待办'), findsWidgets);
    expect(find.textContaining('2026-12-05'), findsOneWidget);
    expect(find.byKey(const Key('sticky-edit-due-sticky-1')), findsOneWidget);
    expect(find.byKey(const Key('sticky-upgrade-sticky-1')), findsOneWidget);
  });

  testWidgets('100 confirmed notes are counted in full and clear keeps board CAS', (
  tester,
) async {
    final h = _harness();
    h.gateway.board = StickyBoardSnapshot(
      items: [
        for (var i = 0; i < 100; i++)
          StickyNote.fromJson(
            _noteJson(id: 'sticky-$i', text: '第 $i 条'),
          ),
      ],
      boardRevision: 3,
    );
    await pump(tester, h.repo, h.actions);
    expect(find.textContaining('已确认 100 条'), findsOneWidget);
    expect(find.textContaining('目标板版本 3'), findsOneWidget);
    expect((await h.repo.load()).items, hasLength(100));

    await tester.scrollUntilVisible(
      find.byKey(const Key('sticky-clear-all')),
      3000,
      scrollable: find.byType(Scrollable).first,
      maxScrolls: 100,
    );
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();
    expect(h.gateway.clears.single.$1, 3);
    expect(find.byKey(const Key('sticky-empty')), findsOneWidget);
  });

  testWidgets('edit due sends explicit revision and offset or clears both', (tester) async {
    final h = _harness();
    await pump(tester, h.repo, h.actions);
    await tester.tap(find.byKey(const Key('sticky-edit-due-sticky-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-edit-due-dialog')), findsOneWidget);
    final field = find.byKey(const Key('sticky-due-input'));
    await tester.enterText(field, '2026-12-06 18:30');
    await tester.tap(find.byKey(const Key('sticky-due-save')));
    await tester.pumpAndSettle();
    expect(h.actions.dueWrites, hasLength(1));
    expect(h.actions.dueWrites.single.$1, 2);
    expect(h.actions.dueWrites.single.$2, isNotNull);
    expect(
      h.actions.dueWrites.single.$3,
      DateTime.now().timeZoneOffset.inMinutes,
    );

    // The successful host receipt must also update the encrypted board, so an
    // immediate offline relaunch cannot show the old due/revision.
    h.gateway.online = false;
    final offlineRepo = OfflineStickyRepository(
      storage: h.store,
      accountId: 'owner',
      aiAccountId: _ai,
      api: () => h.gateway,
      isOnline: () => h.gateway.online,
    );
    final cached = await offlineRepo.load();
    expect(cached.boardRevision, 4);
    expect(cached.items.single.revision, 3);
    expect(cached.items.single.dueAt?.toLocal().day, 6);
    h.gateway.online = true;

    await tester.tap(find.byKey(const Key('sticky-edit-due-sticky-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-due-clear')));
    await tester.pumpAndSettle();
    expect(h.actions.dueWrites, hasLength(2));
    expect(h.actions.dueWrites.last.$2, isNull);
    expect(h.actions.dueWrites.last.$3, isNull);
  });

  testWidgets('upgrade only creates an FR-53 candidate with a required inbox confirmation', (
    tester,
  ) async {
    final h = _harness();
    h.actions.upgradeNote = StickyNote.fromJson(
      _noteJson(
        revision: 3,
        boardRevision: 3,
        reminderDeliveredAt: null,
      ).map(
        (key, value) => key == 'status'
            ? MapEntry(key, 'upgraded')
            : key == 'upgradedCommitmentId'
            ? MapEntry(key, 'commitment-1')
            : MapEntry(key, value),
      ),
    );
    await pump(tester, h.repo, h.actions);
    await tester.tap(find.byKey(const Key('sticky-upgrade-sticky-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-upgrade-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const Key('sticky-upgrade-confirm')));
    await tester.pumpAndSettle();
    expect(h.actions.upgrades, [('sticky-1', 2)]);
    expect(find.textContaining('仍要到收件箱确认'), findsOneWidget);
  });

  testWidgets('clear all confirms then empties the board; no body in dialog scope proven by key', (
    tester,
  ) async {
    final h = _harness();
    await pump(tester, h.repo, h.actions);
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-clear-confirm')), findsOneWidget);
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();
    expect(h.gateway.clears, hasLength(1));
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsNothing);
    expect(find.byKey(const Key('sticky-empty')), findsOneWidget);
  });

  testWidgets('offline board is read-only with an honest pending-clear banner', (tester) async {
    final h = _harness(online: true);
    await pump(tester, h.repo, h.actions);
    h.gateway.online = false;
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('companion-offline-banner')), findsOneWidget);
    expect(find.byKey(const Key('sticky-clear-all')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('sticky-edit-due-sticky-1')))
          .onPressed,
      isNull,
    );
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();
    expect(h.gateway.clears, isEmpty);
    expect(find.byKey(const Key('sticky-pending-clear')), findsOneWidget);
    expect(find.textContaining('清空待同步'), findsWidgets);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
  });

  testWidgets('clear conflict pulls the host board and never claims it cleared', (
  tester,
) async {
    final h = _harness();
    await pump(tester, h.repo, h.actions);
    h.gateway.online = false;
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-all')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('sticky-clear-confirm-yes')));
    await tester.pumpAndSettle();
    expect(h.repo.pendingClearCount, 1);

    h.gateway.online = true;
    h.gateway.failConflict = true;
    h.gateway.board = StickyBoardSnapshot(
      items: [
        StickyNote.fromJson(
          _noteJson(id: 'other-device', text: '另一台设备新增', boardRevision: 9),
        ),
      ],
      boardRevision: 9,
    );
    await h.repo.flush();
    await tester.tap(find.byKey(const Key('sticky-refresh')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-conflict')), findsOneWidget);
    expect(find.textContaining('冲突'), findsWidgets);
    expect(find.byKey(const Key('sticky-note-other-device')), findsOneWidget);
    expect(find.text('宿主已清空便利贴。'), findsNothing);
  });

  testWidgets('due reminder is only a page site and acknowledges explicitly', (
  tester,
) async {
    final h = _harness();
    h.actions.reminderRows = [StickyNote.fromJson(_noteJson())];
    await pump(tester, h.repo, h.actions);
    expect(find.byKey(const Key('sticky-reminder-sticky-1')), findsOneWidget);
    expect(find.textContaining('到期：'), findsWidgets);
    await tester.tap(find.byKey(const Key('sticky-reminder-ack-sticky-1')));
    await tester.pumpAndSettle();
    expect(h.actions.ackCalls, [('sticky-1', 2)]);
    expect(find.byKey(const Key('sticky-reminder-sticky-1')), findsNothing);
  });

  testWidgets('lock dismisses the root target-board route and unlock cannot revive it', (
  tester,
) async {
    final h = _harness();
    final changes = ValueNotifier<int>(0);
    final locked = ValueNotifier<bool>(false);
    addTearDown(changes.dispose);
    addTearDown(locked.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: CompanionHomeScreen(
          loadOwnedAi: () async => const [
            OwnedAiAccount(
              accountId: _ai,
              displayName: '小鲸',
              disabled: false,
            ),
          ],
          stickyRepositoryFor: (_) => h.repo,
          stickyActionsFor: (_) => h.actions,
          stickySessionActive: (_) => !locked.value,
          sessionContext: () => 1,
          sessionChanges: changes,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('open-sticky-notes')));
    await tester.tap(find.byKey(const Key('open-sticky-notes')));
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsOneWidget);
    expect(find.byKey(const Key('sticky-counts')), findsOneWidget);
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('sticky-edit-due-sticky-1')))
          .onPressed,
      isNotNull,
    );

    locked.value = true;
    changes.value++;
    changes.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byKey(const Key('sticky-counts')), findsNothing);
    expect(find.byKey(const Key('sticky-clear-all')), findsNothing);

    locked.value = false;
    changes.value++;
    changes.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byKey(const Key('sticky-counts')), findsNothing);
  });

  testWidgets('session invalidation closes and clears the board', (tester) async {
    final h = _harness();
    final changes = ValueNotifier<int>(0);
    await tester.pumpWidget(
      MaterialApp(
        home: StickyNotesScreen(
          repository: h.repo,
          actions: h.actions,
          aiAccountId: _ai,
          sessionContext: () => changes.value,
          sessionChanges: changes,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    changes.value = 1;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sticky-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsNothing);
    expect(find.text('周五交报告'), findsNothing);
  });
}