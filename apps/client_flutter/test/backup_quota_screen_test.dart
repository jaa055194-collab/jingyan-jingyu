import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

LifecycleQuotaStatus _quota() => LifecycleQuotaStatus.fromJson({
  'usedBytes': 5 * 1024 * 1024,
  'quotaBytes': 20 * 1024 * 1024 * 1024,
  'diskFreeBytes': 100 * 1024 * 1024 * 1024,
  'diskTotalBytes': 200 * 1024 * 1024 * 1024,
});

LifecycleDepartureSurvey _survey() => LifecycleDepartureSurvey.fromJson({
  'objectCounts': {'conversations': 2, 'messages': 3},
  'momentsToAnonymize': 1,
  'totalObjects': 5,
});

void main() {
  testWidgets('renders quota and lifecycle object counts read-only', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          loadQuota: () async => _quota(),
          loadSurvey: () async => _survey(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('配额与生命周期状态'), findsOneWidget);
    expect(find.textContaining('已用：5.0 MiB'), findsOneWidget);
    expect(find.textContaining('配额：20.0 GiB'), findsOneWidget);
    expect(find.textContaining('conversations：2'), findsOneWidget);
    expect(find.textContaining('对象合计：5'), findsOneWidget);
    // No free-form input; explicit actions exist but stay disabled without api.
    expect(find.byType(TextField), findsNothing);
    expect(find.byKey(const Key('export-lifecycle')), findsOneWidget);
    expect(find.byKey(const Key('import-lifecycle')), findsOneWidget);
    // Cleanup is now a read-only preview fed by an api; no disabled button.
    expect(find.byKey(const Key('cleanup-lifecycle')), findsNothing);
    expect(find.textContaining('不代表可用'), findsWidgets);
  });

  testWidgets('unknown state when loader fails, without leaking details', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          loadQuota: () async =>
              throw const FormatException('secret-detail-xyz'),
          loadSurvey: () async => _survey(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('lifecycle-unknown')), findsOneWidget);
    expect(find.textContaining('secret-detail-xyz'), findsNothing);
    expect(find.textContaining('状态未知'), findsOneWidget);
    expect(find.textContaining('宿主响应无法验证'), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsNothing);
  });

  testWidgets('transport failure reports an outage, not malformed data', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          loadQuota: () async => throw const HostRequestException(
            Failure(FailureCode.unavailable, 'secret-transport'),
          ),
          loadSurvey: () async => _survey(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('lifecycle-unknown')), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsOneWidget);
    expect(find.textContaining('宿主响应无法验证'), findsNothing);
    expect(find.textContaining('secret-transport'), findsNothing);
  });

  testWidgets('unknown state when no host connection loader is available', (
    tester,
  ) async {
    await tester.pumpWidget(const MaterialApp(home: BackupQuotaScreen()));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('lifecycle-unknown')), findsOneWidget);
    expect(find.textContaining('未连接宿主'), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsNothing);
    expect(find.textContaining('不会自动重试'), findsOneWidget);
  });

  testWidgets('developer page entry opens the read-only lifecycle screen', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DeveloperSettingsScreen(model: TestShellModel()),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final entry = find.byKey(const Key('open-lifecycle-status'));
    await tester.scrollUntilVisible(entry, 300);
    await tester.pumpAndSettle();
    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.text('配额与生命周期状态'), findsOneWidget);
    // Test model is not the runtime, so no connection: honest unknown.
    expect(find.byKey(const Key('lifecycle-unknown')), findsOneWidget);
  });

  test('settings wiring passes LifecycleApi when a host connection exists', () {
    final runtime = ClientRuntime();
    runtime.connection = HostConnection(
      Uri.parse('http://127.0.0.1:1'),
      'token',
    );
    expect(SettingsScreen.lifecycleScreenFor(runtime).api, isNotNull);
    // Without a runtime connection the actions stay honestly disabled.
    expect(SettingsScreen.lifecycleScreenFor(TestShellModel()).api, isNull);
  });

  testWidgets('renders R3/A4 real usage, reserved bytes, warnings and alert', (
    tester,
  ) async {
    final quota = LifecycleQuotaStatus.fromJson({
      'usedBytes': 900 * 1024 * 1024,
      'quotaBytes': 1024 * 1024 * 1024,
      'reservedBytes': 16 * 1024 * 1024,
      'diskFreeBytes': 9,
      'diskTotalBytes': 100,
      'quotaWarning': true,
      'diskWarning': true,
      'alerts': [
        {
          'id': 1,
          'threshold': 'warning_80',
          'usedBytes': 900 * 1024 * 1024,
          'reservedBytes': 16 * 1024 * 1024,
          'quotaBytes': 1024 * 1024 * 1024,
          'createdAt': '2026-12-20T10:00:00.000000Z',
        },
      ],
    });
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          loadQuota: () async => quota,
          loadSurvey: () async => _survey(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('已用：900.0 MiB'), findsOneWidget);
    expect(find.textContaining('配额：1.0 GiB'), findsOneWidget);
    expect(find.textContaining('在途预占：16.0 MiB'), findsOneWidget);
    expect(find.textContaining('最近阈值告警：已达 80%'), findsOneWidget);
    expect(find.byKey(const Key('quota-warning')), findsOneWidget);
    expect(find.byKey(const Key('disk-warning')), findsOneWidget);
    expect(find.textContaining('已达到 80% 聊天配额'), findsOneWidget);
    expect(find.textContaining('磁盘剩余低于 10%'), findsOneWidget);
  });
}
