import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/features/world/world_status_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const _readOnlyKeys = <String>[
  'open-module-test',
  'open-world-status',
  'open-voice-workbench',
  'open-ai-config',
  'open-lifecycle-status',
];

Future<void> _pumpSettings(WidgetTester tester, {TestShellModel? model}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SettingsScreen(model: model ?? TestShellModel(), onBack: () {}),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openDeveloper(WidgetTester tester) async {
  final entry = find.byKey(const Key('open-developer-settings'));
  await tester.scrollUntilVisible(entry, 240);
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
  expect(find.byType(DeveloperSettingsScreen), findsOneWidget);
}

void main() {
  testWidgets('Settings stays short: developer entries live on one row', (
    tester,
  ) async {
    await _pumpSettings(tester);
    for (final key in _readOnlyKeys) {
      expect(
        find.byKey(Key(key)),
        findsNothing,
        reason: '$key moved to the developer page',
      );
    }
    final entry = find.byKey(const Key('open-developer-settings'));
    await tester.scrollUntilVisible(entry, 240);
    await tester.pumpAndSettle();
    expect(find.text('开发者工具'), findsOneWidget);
  });

  testWidgets('developer page groups read-only and write entries', (
    tester,
  ) async {
    await _pumpSettings(tester);
    await _openDeveloper(tester);

    expect(find.text('只读检查'), findsOneWidget);
    for (final key in _readOnlyKeys) {
      await tester.scrollUntilVisible(find.byKey(Key(key)), 200);
      await tester.pumpAndSettle();
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }

    await tester.scrollUntilVisible(find.text('修改配置'), 200);
    await tester.pumpAndSettle();
    expect(find.text('修改配置'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const Key('open-ai-config-write')),
      200,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('open-ai-config-write')), findsOneWidget);
  });

  for (final (key, screenType) in [
    ('open-lifecycle-status', BackupQuotaScreen),
    ('open-world-status', WorldStatusScreen),
  ]) {
    testWidgets('$key opens $screenType from the developer page', (
      tester,
    ) async {
      await _pumpSettings(tester);
      await _openDeveloper(tester);

      final entry = find.byKey(Key(key));
      await tester.scrollUntilVisible(entry, 200);
      await tester.pumpAndSettle();
      await tester.tap(entry);
      await tester.pumpAndSettle();
      expect(find.byType(screenType), findsOneWidget);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(DeveloperSettingsScreen), findsOneWidget);
      expect(find.byType(screenType), findsNothing);

      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsScreen), findsOneWidget);
    });
  }
}
