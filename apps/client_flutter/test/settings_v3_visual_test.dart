import 'package:client_flutter/features/settings/device_sessions_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/device_sessions_api.dart';
import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

Future<void> _pumpSettings(WidgetTester tester, {TestShellModel? model}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SettingsScreen(
          model: model ?? TestShellModel(),
          onBack: () {},
          onOpenProfile: () {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('settings uses open account and appearance rows, not v2 slabs', (
    tester,
  ) async {
    await _pumpSettings(tester);

    final titleContext = tester.element(find.text('设置'));
    final expectedStyle = Theme.of(titleContext).textTheme.headlineSmall
        ?.copyWith(color: JyPalette.of(titleContext).text1);
    expect(tester.widget<Text>(find.text('设置')).style, expectedStyle);
    for (final target in <Finder>[
      find.byKey(const Key('settings-account-card')),
      find.text('跟随系统'),
    ]) {
      expect(target, findsOneWidget);
      expect(
        find.ancestor(of: target, matching: find.byType(JySlab)),
        findsNothing,
      );
    }
    expect(find.text('外观即时生效；字号在松开后保存。'), findsOneWidget);
  });

  testWidgets('font size can return to its default without dragging', (
    tester,
  ) async {
    final model = TestShellModel()..fontScale = 1.35;
    await _pumpSettings(tester, model: model);

    expect(model.fontScale, 1.35);
    await tester.tap(find.byKey(const Key('font-scale-reset')));
    await tester.pumpAndSettle();

    expect(model.fontScale, 1.0);
  });

  testWidgets('device sessions use open rows and retain their revoke action', (
    tester,
  ) async {
    final device = DeviceSummary(
      id: 'device-a',
      deviceName: '工作手机',
      lastUsedAt: DateTime.utc(2026, 12, 3, 10),
      current: true,
    );
    await tester.pumpWidget(
      MaterialApp(
        home: DeviceSessionsScreen(
          listDevices: () async => DeviceSessionsRead.loaded([device]),
          revokeDevice: (_) async => throw UnimplementedError(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const Key('device-row-device-a'));
    expect(row, findsOneWidget);
    expect(tester.widget(row), isNot(isA<Card>()));
    expect(find.byKey(const Key('device-revoke-device-a')), findsOneWidget);

    await tester.tap(find.byKey(const Key('device-revoke-device-a')));
    await tester.pumpAndSettle();
    expect(
      tester.widget(find.byKey(const Key('device-confirm-panel'))),
      isA<JySlab>(),
    );
  });
}
