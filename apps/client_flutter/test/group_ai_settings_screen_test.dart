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

Future<void> pumpGroupAiPage(
  WidgetTester tester, {
  bool canEdit = true,
  GroupAiSettingsLoader? loadSettings,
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
        conversationId: 'group-1',
        canEdit: canEdit,
        loadSettings: loadSettings,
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
    expect(fieldText(tester, 'group-ai-max-per-round'), '3');
    expect(fieldText(tester, 'group-ai-interjection-gap'), '900');
    expect(find.textContaining('45 秒'), findsOneWidget);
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
            maxPerRound: 2,
            autonomousInterjection: true,
            interjectionGapSeconds: 300,
            hosting: true,
          ),
        );
      },
    );

    await tester.enterText(find.byKey(const Key('group-ai-daily-cap')), '20');
    await tester.enterText(
      find.byKey(const Key('group-ai-max-per-round')),
      '2',
    );
    await tester.enterText(
      find.byKey(const Key('group-ai-interjection-gap')),
      '300',
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-hosting')));
    expect(
      tester
          .widget<SwitchListTile>(find.byKey(const Key('group-ai-autonomous')))
          .value,
      isTrue,
    );
    await tapVisible(tester, find.byKey(const Key('group-ai-save')));

    expect(saves, 1);
    expect(savedBaseline?.sameAs(initial), isTrue);
    expect(savedDraft?.dailyCap, 20);
    expect(savedDraft?.maxPerRound, 2);
    expect(savedDraft?.interjectionGapSeconds, 300);
    expect(savedDraft?.hosting, isTrue);
    expect(find.byKey(const Key('group-ai-save-success')), findsOneWidget);
    expect(fieldText(tester, 'group-ai-daily-cap'), '20');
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
}
