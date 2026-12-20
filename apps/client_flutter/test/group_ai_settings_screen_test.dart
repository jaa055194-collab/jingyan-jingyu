import 'package:client_flutter/features/group_tools/group_ai_settings_screen.dart';
import 'package:client_flutter/net/group_ai_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

GroupAiSettings groupAiSettings({
  int dailyCap = 10,
  int maxPerRound = 1,
  int minIntervalSeconds = 30,
  bool autonomousInterjection = false,
  int interjectionGapSeconds = 600,
  bool hosting = false,
}) => GroupAiSettings(
  dailyCap: dailyCap,
  maxPerRound: maxPerRound,
  minIntervalSeconds: minIntervalSeconds,
  autonomousInterjection: autonomousInterjection,
  interjectionGapSeconds: interjectionGapSeconds,
  hosting: hosting,
);

GroupAiStats groupAiStats({
  int dailyCap = 10,
  int usedToday = 2,
  String budgetDay = '2026-11-13',
  List<GroupAiMemberStats> perAi = const [
    GroupAiMemberStats(
      accountId: 'ai-1',
      usedToday: 1,
      muted: false,
      effectiveIntervalSeconds: 30,
      nextAllowedAt: null,
    ),
  ],
  GroupAiCostStats cost = const GroupAiCostVisible(
    modelCalls: 0,
    settled: 0,
    pendingReview: 0,
    noCharge: 0,
    costKnown: true,
  ),
}) => GroupAiStats(
  dailyCap: dailyCap,
  usedToday: usedToday,
  remainingToday: dailyCap - usedToday > 0 ? dailyCap - usedToday : 0,
  budgetDay: budgetDay,
  perAi: perAi,
  cost: cost,
);

Future<void> pumpGroupAiPage(
  WidgetTester tester, {
  bool canEdit = true,
  GroupAiSettingsLoader? loadSettings,
  GroupAiStatsLoader? loadStats,
  GroupAiSettingsSaver? saveSettings,
  Future<bool> Function(String accountId)? readMuted,
  Future<GroupAiMutationResult> Function(
    String accountId, {
    required bool muted,
  })?
  setMuted,
  bool Function()? sessionCurrent,
  Listenable? sessionChanges,
}) async {
  tester.view.physicalSize = const Size(420, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: GroupAiSettingsScreen(
        key: UniqueKey(),
        conversationId: 'group-1',
        canEdit: canEdit,
        loadSettings: loadSettings,
        loadStats: loadStats,
        saveSettings: saveSettings,
        readMuted: readMuted,
        setMuted: setMuted,
        sessionCurrent: sessionCurrent,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

String? fieldText(WidgetTester tester, String key) =>
    tester.widget<TextFormField>(find.byKey(Key(key))).controller?.text;

Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('member sees every host setting but cannot edit them', (
    tester,
  ) async {
    await pumpGroupAiPage(
      tester,
      canEdit: false,
      loadSettings: () async => GroupAiSettingsLoaded(
        groupAiSettings(
          dailyCap: 12,
          maxPerRound: 3,
          minIntervalSeconds: 45,
          interjectionGapSeconds: 900,
        ),
      ),
    );

    expect(find.text('群 AI 配置'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-readonly')), findsOneWidget);
    expect(find.textContaining('仅群主可修改'), findsOneWidget);
    expect(fieldText(tester, 'group-ai-daily-cap'), '12');
    // R3/M4: the form reflects the effective gate value (per-round cap fixed
    // at 1) and notes the legacy host readback that was normalized.
    expect(fieldText(tester, 'group-ai-max-per-round'), '1');
    expect(
      tester
          .widget<TextFormField>(
            find.byKey(const Key('group-ai-max-per-round')),
          )
          .enabled,
      isFalse,
    );
    expect(find.byKey(const Key('group-ai-legacy-normalized')), findsOneWidget);
    expect(find.textContaining('每轮每 AI 3 次'), findsOneWidget);
    expect(fieldText(tester, 'group-ai-interjection-gap'), '900');
    expect(find.textContaining('45 秒'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-status')), findsNothing,
        reason: 'no status loader means no status section');
    expect(
      tester
          .widget<TextFormField>(find.byKey(const Key('group-ai-daily-cap')))
          .enabled,
      isFalse,
    );
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('group-ai-hosting')))
          .onChanged,
      isNull,
    );
    expect(find.byKey(const Key('group-ai-save')), findsNothing);
  });

  testWidgets('owner edits the shared settings and shows the host readback', (
    tester,
  ) async {
    final initial = groupAiSettings();
    GroupAiSettings? savedBaseline;
    GroupAiSettingsDraft? savedDraft;
    var saves = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(initial),
      saveSettings: ({required baseline, required draft}) async {
        saves++;
        savedBaseline = baseline;
        savedDraft = draft;
        return GroupAiSettingsSaved(
          groupAiSettings(
            dailyCap: 20,
            maxPerRound: 1,
            autonomousInterjection: true,
            interjectionGapSeconds: 700,
            hosting: true,
          ),
        );
      },
    );

    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '20');
    // R3/M4: a gap below 600 seconds is refused locally before any host call.
    await tester.enterText(
      find.byKey(const Key('group-ai-interjection-gap')),
      '300',
    );
    await tester.enterText(
      find.byKey(const Key('group-ai-max-per-round')),
      '3',
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-hosting')));
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('group-ai-autonomous')))
          .value,
      isTrue,
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    expect(saves, 0, reason: 'gap 300 is below the R3/M4 minimum of 600s');
    expect(find.textContaining('自主插话间隔至少为 600'), findsOneWidget);
    // The per-round field is disabled, so the attempted text never applied.
    expect(fieldText(tester, 'group-ai-max-per-round'), '1');

    await tester.enterText(
      find.byKey(const Key('group-ai-interjection-gap')),
      '700',
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));

    expect(saves, 1);
    expect(savedBaseline?.sameAs(initial), isTrue);
    expect(savedDraft?.dailyCap, 20);
    expect(savedDraft?.maxPerRound, 1);
    expect(savedDraft?.interjectionGapSeconds, 700);
    expect(savedDraft?.hosting, isTrue);
    expect(find.byKey(const Key('group-ai-save-success')), findsOneWidget);
    expect(fieldText(tester, 'group-ai-daily-cap'), '20');
    expect(fieldText(tester, 'group-ai-interjection-gap'), '700');
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('group-ai-autonomous')))
          .value,
      isTrue,
    );
  });

  testWidgets('a read failure offers retry and a successful retry renders', (
    tester,
  ) async {
    var reads = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async {
        reads++;
        if (reads == 1) {
          return const GroupAiReadFailure(GroupAiProblem.unavailable);
        }
        return GroupAiSettingsLoaded(groupAiSettings(dailyCap: 7));
      },
    );

    expect(find.byKey(const Key('group-ai-retry')), findsOneWidget);
    expect(find.textContaining('无法读取'), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-ai-retry')));
    await tester.pumpAndSettle();
    expect(reads, 2);
    expect(fieldText(tester, 'group-ai-daily-cap'), '7');
    expect(find.byKey(const Key('group-ai-retry')), findsNothing);
  });

  testWidgets('a save conflict tells the user to reload and reload resets', (
    tester,
  ) async {
    final initial = groupAiSettings(dailyCap: 10);
    var reads = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async {
        reads++;
        return GroupAiSettingsLoaded(initial);
      },
      saveSettings: ({required baseline, required draft}) async =>
          const GroupAiSaveFailure(GroupAiProblem.conflict),
    );

    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '99');
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    expect(find.byKey(const Key('group-ai-conflict')), findsOneWidget);
    expect(find.textContaining('重新读取'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('group-ai-save')))
          .onPressed,
      isNull,
    );

    await tapVisible(tester, find.byKey(const Key('group-ai-conflict-reload')));
    expect(reads, 2);
    expect(find.byKey(const Key('group-ai-conflict')), findsNothing);
    expect(fieldText(tester, 'group-ai-daily-cap'), '10');
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('group-ai-save')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('invalid input is refused before the host is called', (
    tester,
  ) async {
    var saves = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      saveSettings: ({required baseline, required draft}) async {
        saves++;
        return GroupAiSettingsSaved(groupAiSettings());
      },
    );

    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '');
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    expect(saves, 0);
    expect(find.textContaining('每日上限'), findsWidgets);
  });

  testWidgets('an unconfigured group lets the owner start a first config', (
    tester,
  ) async {
    GroupAiSettings? savedBaseline = groupAiSettings();
    await pumpGroupAiPage(
      tester,
      loadSettings: () async =>
          const GroupAiReadFailure(GroupAiProblem.notFound),
      saveSettings: ({required baseline, required draft}) async {
        savedBaseline = baseline;
        return GroupAiSettingsSaved(groupAiSettings(dailyCap: 5));
      },
    );

    expect(find.byKey(const Key('group-ai-first-config')), findsOneWidget);
    await tester.tap(find.byKey(const Key('group-ai-first-config')));
    await tester.pumpAndSettle();
    expect(find.textContaining('宿主尚未保存'), findsOneWidget);
    expect(fieldText(tester, 'group-ai-max-per-round'), '1');
    expect(fieldText(tester, 'group-ai-interjection-gap'), '600');
    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '5');
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    expect(savedBaseline, isNull);
    expect(find.byKey(const Key('group-ai-save-success')), findsOneWidget);
  });

  testWidgets('owner reads and sets one explicit AI mute with host readback', (
    tester,
  ) async {
    final writes = <String>[];
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      saveSettings: ({required baseline, required draft}) async =>
          GroupAiSettingsSaved(groupAiSettings()),
      readMuted: (accountId) async {
        expect(accountId, 'ai-a');
        return true;
      },
      setMuted: (accountId, {required muted}) async {
        writes.add('$accountId:${muted ? 'mute' : 'unmute'}');
        return const GroupAiMutationAccepted();
      },
    );
    await tester.enterText(
      find.byKey(const Key('group-ai-mute-account-id')),
      'ai-a',
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-mute-read')));
    expect(find.text('宿主状态：已静音'), findsOneWidget);
    await tapVisible(tester, find.byKey(const Key('group-ai-mute-clear')));
    expect(writes, ['ai-a:unmute']);
    expect(find.text('宿主已接受：取消静音'), findsOneWidget);
  });

  testWidgets('host status renders counters, per-AI state and ledger cost', (
    tester,
  ) async {
    final future = DateTime.utc(2099, 1, 2, 3, 4, 5);
    await pumpGroupAiPage(
      tester,
      loadSettings: () async =>
          GroupAiSettingsLoaded(groupAiSettings(dailyCap: 12)),
      loadStats: () async => GroupAiStatsLoaded(
        groupAiStats(
          dailyCap: 12,
          usedToday: 5,
          budgetDay: '2026-11-13',
          perAi: [
            GroupAiMemberStats(
              accountId: 'ai-1',
              usedToday: 2,
              muted: true,
              effectiveIntervalSeconds: 45,
              nextAllowedAt: future,
            ),
            const GroupAiMemberStats(
              accountId: 'ai-2',
              usedToday: 3,
              muted: false,
              effectiveIntervalSeconds: 30,
              nextAllowedAt: null,
            ),
          ],
          cost: const GroupAiCostVisible(
            modelCalls: 5,
            settled: 3,
            pendingReview: 1,
            noCharge: 1,
            costKnown: false,
          ),
        ),
      ),
    );

    expect(find.byKey(const Key('group-ai-status')), findsOneWidget);
    expect(find.text('今日成功发言：5 条 / 每日上限 12 条'), findsOneWidget);
    expect(find.text('今日剩余名额：7 条'), findsOneWidget);
    expect(find.text('统计日（宿主预算日）：2026-11-13'), findsOneWidget);
    // Per-AI rows in the host's order with effective interval/mute/next time.
    expect(find.byKey(const Key('group-ai-member-ai-1')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-member-ai-2')), findsOneWidget);
    expect(find.text('今日成功 2 条 · 有效间隔 45 秒'), findsOneWidget);
    expect(find.text('今日成功 3 条 · 有效间隔 30 秒'), findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('group-ai-member-state-ai-1')))
          .data,
      '已静音',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('group-ai-member-state-ai-2')))
          .data,
      '未静音',
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('group-ai-member-next-ai-1')))
          .data,
      groupAiNextAllowedLabel(future),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const Key('group-ai-member-next-ai-2')))
          .data,
      '下次允许发言：暂无（尚无成功发言）',
    );
    // Ledger cost: attempts include reserved/pending rows; unknown is not 0.
    expect(find.text('模型调用尝试：5 次'), findsOneWidget);
    expect(find.text('已结算：3 次 · 待核对：1 次 · 不扣费：1 次'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-unknown')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-rule-only')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost-hidden')), findsNothing);
    expect(find.byKey(const Key('group-ai-status-error')), findsNothing);
  });

  testWidgets('rule-only cost renders without model charges', (tester) async {
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      loadStats: () async => GroupAiStatsLoaded(
        groupAiStats(
          cost: const GroupAiCostVisible(
            modelCalls: 0,
            settled: 0,
            pendingReview: 0,
            noCharge: 0,
            costKnown: true,
          ),
        ),
      ),
    );
    expect(find.text('规则回复不调用模型，无模型费用'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-model-calls')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost-settled')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost-unknown')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost-hidden')), findsNothing);
  });

  testWidgets('a non-ledger caller sees only the cost visibility notice', (
    tester,
  ) async {
    await pumpGroupAiPage(
      tester,
      canEdit: false,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      loadStats: () async => GroupAiStatsLoaded(
        groupAiStats(cost: const GroupAiCostHidden()),
      ),
    );
    expect(find.byKey(const Key('group-ai-status')), findsOneWidget);
    expect(find.text('费用明细仅模型账本主体可见'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost-model-calls')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost-settled')), findsNothing);
    expect(find.textContaining('已结算：'), findsNothing);
    // Success counters stay visible to ordinary members.
    expect(find.byKey(const Key('group-ai-stats-used')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-save')), findsNothing);
  });

  testWidgets(
    'an old host without ai-stats shows 宿主不支持 while settings still work',
    (tester) async {
      var saves = 0;
      await pumpGroupAiPage(
        tester,
        loadSettings: () async =>
            GroupAiSettingsLoaded(groupAiSettings(dailyCap: 8)),
        loadStats: () async => const GroupAiStatsFailure(
          GroupAiProblem.notFound,
        ),
        saveSettings: ({required baseline, required draft}) async {
          saves++;
          return GroupAiSettingsSaved(groupAiSettings(dailyCap: 9));
        },
      );
      expect(find.byKey(const Key('group-ai-stats-unsupported')), findsOneWidget);
      expect(find.text('宿主不支持群 AI 状态查询'), findsOneWidget);
      expect(find.byKey(const Key('group-ai-stats-used')), findsNothing,
          reason: 'never invent numbers for an unsupported host');
      expect(find.byKey(const Key('group-ai-cost')), findsNothing);
      expect(fieldText(tester, 'group-ai-daily-cap'), '8');

      await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '9');
      await tapVisible(tester, find.byKey(const Key('group-ai-save')));
      expect(saves, 1);
      expect(find.byKey(const Key('group-ai-save-success')), findsOneWidget);
      // Saving re-reads status; the old host still 404s and the notice stays.
      expect(find.byKey(const Key('group-ai-stats-unsupported')), findsOneWidget);
    },
  );

  testWidgets('status errors are honest, retryable and clear stale numbers', (
    tester,
  ) async {
    var statsReads = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      loadStats: () async {
        statsReads++;
        if (statsReads == 1) {
          return const GroupAiStatsFailure(GroupAiProblem.malformed);
        }
        if (statsReads == 2) {
          return const GroupAiStatsFailure(GroupAiProblem.unavailable);
        }
        if (statsReads == 4) {
          return const GroupAiStatsFailure(GroupAiProblem.unavailable);
        }
        return GroupAiStatsLoaded(
          groupAiStats(dailyCap: 10, usedToday: 4),
        );
      },
    );
    expect(find.byKey(const Key('group-ai-status-error')), findsOneWidget);
    expect(find.textContaining('无法识别'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost')), findsNothing);
    // Settings still loaded and editable despite the status failure.
    expect(fieldText(tester, 'group-ai-daily-cap'), '10');

    await tapVisible(tester, find.byKey(const Key('group-ai-status-retry')));
    expect(find.textContaining('暂时无法读取群 AI 状态'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);

    await tapVisible(tester, find.byKey(const Key('group-ai-status-retry')));
    expect(statsReads, 3);
    expect(find.byKey(const Key('group-ai-status-error')), findsNothing);
    expect(find.text('今日成功发言：4 条 / 每日上限 10 条'), findsOneWidget);
    expect(find.byKey(const Key('group-ai-cost')), findsOneWidget);

    // A later refresh that fails clears the previous numbers instead of leaving
    // them on screen next to an error.
    await tester.tap(find.byKey(const Key('group-ai-refresh')));
    await tester.pumpAndSettle();
    expect(statsReads, 4);
    expect(find.byKey(const Key('group-ai-status-error')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);
    expect(find.byKey(const Key('group-ai-cost')), findsNothing);
  });

  testWidgets('legacy loose settings show normalized effective values', (
    tester,
  ) async {
    GroupAiSettingsDraft? saved;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async => GroupAiSettingsLoaded(
        groupAiSettings(
          dailyCap: 6,
          maxPerRound: 4,
          minIntervalSeconds: 10,
          interjectionGapSeconds: 120,
        ),
      ),
      saveSettings: ({required baseline, required draft}) async {
        saved = draft;
        return GroupAiSettingsSaved(groupAiSettings(dailyCap: 6));
      },
    );
    expect(find.byKey(const Key('group-ai-legacy-normalized')), findsOneWidget);
    expect(find.textContaining('每轮每 AI 4 次'), findsOneWidget);
    expect(find.textContaining('自主插话间隔 120 秒'), findsOneWidget);
    expect(fieldText(tester, 'group-ai-max-per-round'), '1');
    expect(fieldText(tester, 'group-ai-interjection-gap'), '600');
    expect(find.textContaining('有效间隔：30 秒'), findsOneWidget);
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    expect(saved?.maxPerRound, 1);
    expect(saved?.interjectionGapSeconds, 600);
  });

  testWidgets('a successful save re-reads the host status', (tester) async {
    var statsReads = 0;
    await pumpGroupAiPage(
      tester,
      loadSettings: () async =>
          GroupAiSettingsLoaded(groupAiSettings(dailyCap: 10)),
      loadStats: () async {
        statsReads++;
        return GroupAiStatsLoaded(
          groupAiStats(
            dailyCap: statsReads == 1 ? 10 : 20,
            usedToday: 5,
          ),
        );
      },
      saveSettings: ({required baseline, required draft}) async =>
          GroupAiSettingsSaved(groupAiSettings(dailyCap: draft.dailyCap)),
    );
    expect(find.text('今日成功发言：5 条 / 每日上限 10 条'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '20');
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));
    await tester.pumpAndSettle();

    expect(statsReads, 2);
    expect(find.text('今日成功发言：5 条 / 每日上限 20 条'), findsOneWidget);
    expect(find.text('今日剩余名额：15 条'), findsOneWidget);
  });

  testWidgets('session invalidation hides the status snapshot too', (
    tester,
  ) async {
    var valid = true;
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    await pumpGroupAiPage(
      tester,
      sessionCurrent: () => valid,
      sessionChanges: changes,
      loadSettings: () async => GroupAiSettingsLoaded(groupAiSettings()),
      loadStats: () async => GroupAiStatsLoaded(groupAiStats(usedToday: 4)),
    );
    expect(find.byKey(const Key('group-ai-stats-used')), findsOneWidget);

    valid = false;
    changes.value++;
    await tester.pump();
    expect(
      find.byKey(const Key('group-ai-session-invalidated')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('group-ai-status')), findsNothing);
    expect(find.byKey(const Key('group-ai-stats-used')), findsNothing);
  });

  test('next allowed labels are explicit about absent, past and future', () {
    final now = DateTime.utc(2026, 12, 21, 1);
    expect(
      groupAiNextAllowedLabel(null, now: now),
      '下次允许发言：暂无（尚无成功发言）',
    );
    expect(
      groupAiNextAllowedLabel(DateTime.utc(2026, 12, 21, 0, 59, 59), now: now),
      '下次允许发言：间隔已满足，当前可发言',
    );
    final at = DateTime.utc(2026, 12, 21, 2, 3, 4);
    expect(
      groupAiNextAllowedLabel(at, now: now),
      '下次允许发言：${formatGroupAiNextAllowedAt(at)}',
    );
    expect(
      formatGroupAiNextAllowedAt(at),
      matches(RegExp(r'^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$')),
    );
  });
}
