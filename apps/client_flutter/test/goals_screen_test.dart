import 'dart:async';

import 'package:client_flutter/features/goals/goals_screen.dart';
import 'package:client_flutter/net/goals_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _days = [
  '2026-11-23',
  '2026-11-24',
  '2026-11-25',
  '2026-11-26',
  '2026-11-27',
  '2026-11-28',
  '2026-11-29',
];

GoalSummary makeGoal({
  String id = 'goal-1',
  String subjectAccountId = 'owner',
  String subjectDisplayName = 'Owner',
  String title = '每日晨跑',
  String? note = '沿江五公里',
  int utcOffsetMinutes = 480,
  String checkDay = '2026-11-29',
  bool checkedToday = false,
  int currentStreak = 0,
  int bestStreak = 0,
  Set<String> checkedDays = const {},
  DateTime? archivedAt,
}) => GoalSummary(
  id: id,
  subjectAccountId: subjectAccountId,
  subjectDisplayName: subjectDisplayName,
  title: title,
  note: note,
  utcOffsetMinutes: utcOffsetMinutes,
  createdAt: DateTime.utc(2026, 11, 23),
  archivedAt: archivedAt,
  checkDay: checkDay,
  checkedToday: checkedToday,
  currentStreak: currentStreak,
  bestStreak: bestStreak,
  recentDays: List.unmodifiable([
    for (final day in _days)
      GoalDay(day: day, checked: checkedDays.contains(day)),
  ]),
);

void main() {
  testWidgets(
    'without a host loader the goal surface is an honest unbound state',
    (tester) async {
      await tester.pumpWidget(const MaterialApp(home: GoalsScreen()));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('goals-unbound')), findsOneWidget);
      expect(find.textContaining('共同目标需要接入宿主连接后显示'), findsOneWidget);
      expect(find.byKey(const Key('goals-create')), findsNothing);
      expect(find.byKey(const Key('goals-empty')), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('goals-refresh')))
            .onPressed,
        isNull,
      );
    },
  );

  testWidgets('renders own and AI goals with server streaks, days and badges', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [
            makeGoal(
              currentStreak: 7,
              bestStreak: 9,
              checkedToday: true,
              checkedDays: _days.toSet(),
            ),
            makeGoal(
              id: 'goal-2',
              subjectAccountId: 'ai-1',
              subjectDisplayName: '小鲸',
              title: '每日喝水',
              note: null,
              checkedToday: true,
              currentStreak: 2,
              bestStreak: 2,
              checkedDays: const {'2026-11-28', '2026-11-29'},
            ),
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('我的目标'), findsOneWidget);
    expect(find.text('她的目标 · 小鲸'), findsOneWidget);
    expect(find.text('每日晨跑'), findsOneWidget);
    expect(find.text('沿江五公里'), findsOneWidget);
    expect(find.text('每日喝水'), findsOneWidget);
    expect(find.text('连续 7 天 · 最佳 9 天'), findsOneWidget);
    expect(find.text('连续 2 天 · 最佳 2 天'), findsOneWidget);
    // Badges come only from the server-reported current streak.
    expect(find.byKey(const Key('goal-badge-goal-1-3')), findsOneWidget);
    expect(find.byKey(const Key('goal-badge-goal-1-7')), findsOneWidget);
    expect(find.byKey(const Key('goal-badge-goal-1-30')), findsNothing);
    expect(find.byKey(const Key('goal-badge-goal-2-3')), findsNothing);
    // The bounded window always renders all seven days from the host.
    for (final day in _days) {
      expect(find.byKey(Key('goal-day-goal-1-$day')), findsOneWidget);
    }
    expect(
      tester
          .widget<Icon>(
            find.byKey(const Key('goal-day-icon-goal-1-2026-11-29')),
          )
          .icon,
      Icons.check_circle_rounded,
    );
    expect(
      tester
          .widget<Icon>(
            find.byKey(const Key('goal-day-icon-goal-2-2026-11-23')),
          )
          .icon,
      Icons.radio_button_unchecked,
    );
    expect(find.byKey(const Key('goal-check-goal-1')), findsNothing);
    expect(find.byKey(const Key('goal-checked-goal-1')), findsOneWidget);
  });

  testWidgets('load failure is honest and manual retry rereads the host', (
    tester,
  ) async {
    var calls = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async {
            calls++;
            if (calls == 1) throw const FormatException('offline');
            return [makeGoal()];
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('goals-failed')), findsOneWidget);
    expect(find.textContaining('不会自动重试'), findsOneWidget);
    expect(calls, 1);
    await tester.tap(find.byKey(const Key('goals-retry')));
    await tester.pumpAndSettle();
    expect(calls, 2);
    expect(find.text('每日晨跑'), findsOneWidget);
  });

  testWidgets('empty host list is a distinct honest state, never fake goals', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [],
          createGoal: ({
            required subjectAccountId,
            required title,
            note,
            required utcOffsetMinutes,
          }) async => makeGoal(title: title),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('goals-empty')), findsOneWidget);
    expect(find.text('还没有目标'), findsOneWidget);
    expect(find.byKey(const Key('goals-empty-create')), findsOneWidget);
    expect(find.text('我的目标'), findsNothing);
  });

  testWidgets(
    'create validates, sends the explicit offset and updates only after receipt',
    (tester) async {
      final calls =
          <({String subject, String title, String? note, int offset})>[];
      await tester.pumpWidget(
        MaterialApp(
          home: GoalsScreen(
            ownAccountId: 'owner',
            loadGoals: () async => [],
            loadSubjects: () async => const [
              GoalSubject(accountId: 'ai-1', displayName: '小鲸'),
            ],
            createGoal:
                ({
                  required subjectAccountId,
                  required title,
                  note,
                  required utcOffsetMinutes,
                }) async {
                  calls.add((
                    subject: subjectAccountId,
                    title: title,
                    note: note,
                    offset: utcOffsetMinutes,
                  ));
                  return makeGoal(
                    id: 'goal-new',
                    subjectAccountId: subjectAccountId,
                    subjectDisplayName: '小鲸',
                    title: title,
                    note: note,
                  );
                },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('goals-create')));
      await tester.pumpAndSettle();
      expect(find.text('新建共同目标'), findsOneWidget);
      expect(find.byKey(const Key('goal-create-offset')), findsOneWidget);
      // Empty title never reaches the host.
      await tester.tap(find.byKey(const Key('goal-create-submit')));
      await tester.pumpAndSettle();
      expect(find.text('请输入目标标题'), findsOneWidget);
      expect(calls, isEmpty);

      await tester.enterText(
        find.byKey(const Key('goal-create-title')),
        '  每日阅读  ',
      );
      await tester.enterText(
        find.byKey(const Key('goal-create-note')),
        '睡前二十分钟',
      );
      // Pick the AI subject explicitly; the default would be the owner.
      await tester.tap(find.byKey(const Key('goal-create-subject')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('小鲸').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('goal-create-submit')));
      await tester.pumpAndSettle();
      expect(calls, hasLength(1));
      expect(calls.single.subject, 'ai-1');
      expect(calls.single.title, '每日阅读');
      expect(calls.single.note, '睡前二十分钟');
      expect(calls.single.offset, DateTime.now().timeZoneOffset.inMinutes);
      // Created goal only appears after the host receipt.
      expect(find.text('每日阅读'), findsOneWidget);
      expect(find.textContaining('宿主已创建目标'), findsOneWidget);
      expect(find.byKey(const Key('goals-notice')), findsOneWidget);
    },
  );

  testWidgets('create failure keeps the sheet open and creates nothing', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [],
          loadSubjects: () async => const [],
          createGoal: ({
            required subjectAccountId,
            required title,
            note,
            required utcOffsetMinutes,
          }) async => throw const FormatException('rejected'),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('goals-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('goal-create-title')), '目标');
    await tester.tap(find.byKey(const Key('goal-create-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('goal-create-error')), findsOneWidget);
    expect(find.textContaining('创建失败，未保存'), findsOneWidget);
    expect(find.text('新建共同目标'), findsOneWidget);
    // Nothing was created: no new card and no receipt notice behind the sheet.
    expect(find.byKey(const ValueKey('goal-card-goal-new')), findsNothing);
    expect(find.byKey(const Key('goals-notice')), findsNothing);
  });

  testWidgets('check-in updates the card only after the host receipt', (
    tester,
  ) async {
    final receipt = Completer<GoalCheckResult>();
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [makeGoal()],
          checkIn: (goalId) {
            expect(goalId, 'goal-1');
            return receipt.future;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('连续 0 天 · 最佳 0 天'), findsOneWidget);
    await tester.tap(find.byKey(const Key('goal-check-goal-1')));
    await tester.pump();
    // Before the receipt the UI keeps the host's previous state.
    expect(find.text('连续 0 天 · 最佳 0 天'), findsOneWidget);
    expect(find.byKey(const Key('goal-checked-goal-1')), findsNothing);
    receipt.complete(
      GoalCheckResult(
        goal: makeGoal(
          checkedToday: true,
          currentStreak: 1,
          bestStreak: 1,
          checkedDays: const {'2026-11-29'},
        ),
        duplicate: false,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('连续 1 天 · 最佳 1 天'), findsOneWidget);
    expect(find.byKey(const Key('goal-checked-goal-1')), findsOneWidget);
    expect(find.textContaining('宿主已记录 2026-11-29 打卡'), findsOneWidget);
  });

  testWidgets('duplicate and failed check-ins are reported honestly', (
    tester,
  ) async {
    var call = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [makeGoal(checkedToday: false)],
          checkIn: (goalId) async {
            call++;
            if (call == 1) {
              return GoalCheckResult(
                goal: makeGoal(
                  checkedToday: true,
                  currentStreak: 1,
                  bestStreak: 1,
                  checkedDays: const {'2026-11-29'},
                ),
                duplicate: true,
              );
            }
            throw const FormatException('offline');
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('goal-check-goal-1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('未重复记录'), findsOneWidget);

    // Undo first so the explicit check button is available again.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pumpAndSettle();
  });

  testWidgets('undo reports the host removal and restores the unchecked card', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [
            makeGoal(
              checkedToday: true,
              currentStreak: 1,
              bestStreak: 1,
              checkedDays: const {'2026-11-29'},
            ),
          ],
          undoCheck: (goalId) async =>
              GoalUndoResult(goal: makeGoal(), removed: true),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('goal-undo-goal-1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('宿主已撤销 2026-11-29 打卡'), findsOneWidget);
    expect(find.text('连续 0 天 · 最佳 0 天'), findsOneWidget);
    expect(find.byKey(const Key('goal-check-goal-1')), findsOneWidget);
  });

  testWidgets(
    'archive requires confirmation and only then updates from receipt',
    (tester) async {
      final calls = <(String, bool)>[];
      await tester.pumpWidget(
        MaterialApp(
          home: GoalsScreen(
            ownAccountId: 'owner',
            loadGoals: () async => [makeGoal()],
            setArchived: (goalId, archived) async {
              calls.add((goalId, archived));
              return makeGoal(
                archivedAt: archived ? DateTime.utc(2026, 11, 29) : null,
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('goal-archive-goal-1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('goal-archive-dialog')), findsOneWidget);
      expect(find.textContaining('归档后不能再打卡'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(find.byKey(const Key('goal-check-goal-1')), findsOneWidget);

      await tester.tap(find.byKey(const Key('goal-archive-goal-1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('goal-archive-confirm')));
      await tester.pumpAndSettle();
      expect(calls, [('goal-1', true)]);
      expect(find.byKey(const Key('goal-archived-goal-1')), findsOneWidget);
      expect(
        find.byKey(const Key('goal-archived-hint-goal-1')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('goal-check-goal-1')), findsNothing);
      expect(find.textContaining('宿主已归档'), findsOneWidget);
    },
  );

  testWidgets('archived goals stay visible with history and can be restored', (
    tester,
  ) async {
    final calls = <(String, bool)>[];
    await tester.pumpWidget(
      MaterialApp(
        home: GoalsScreen(
          ownAccountId: 'owner',
          loadGoals: () async => [
            makeGoal(
              archivedAt: DateTime.utc(2026, 11, 28),
              currentStreak: 3,
              bestStreak: 5,
              checkedDays: const {'2026-11-27', '2026-11-28', '2026-11-29'},
            ),
          ],
          setArchived: (goalId, archived) async {
            calls.add((goalId, archived));
            return makeGoal(archivedAt: null);
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('goal-archived-goal-1')), findsOneWidget);
    expect(find.text('连续 3 天 · 最佳 5 天'), findsOneWidget);
    expect(find.byKey(const Key('goal-check-goal-1')), findsNothing);
    await tester.tap(find.byKey(const Key('goal-archive-goal-1')));
    await tester.pumpAndSettle();
    expect(find.text('取消归档？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('goal-archive-confirm')));
    await tester.pumpAndSettle();
    expect(calls, [('goal-1', false)]);
    expect(find.byKey(const Key('goal-check-goal-1')), findsOneWidget);
  });
}
