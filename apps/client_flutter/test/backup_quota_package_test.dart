import 'dart:async';

import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/features/lifecycle/export_package_flow.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/export_package_fixtures.dart';

class _ReadApi extends LifecycleApi {
  _ReadApi() : super(HostConnection(Uri.parse('http://127.0.0.1:1'), 'token'));

  @override
  Future<LifecycleQuotaStatus> readQuota({
    bool retryAuthentication = true,
  }) async => LifecycleQuotaStatus.fromJson(fixtureQuotaJson());

  @override
  Future<LifecycleDepartureSurvey> readDepartureSurvey({
    bool retryAuthentication = true,
  }) async => LifecycleDepartureSurvey.fromJson(fixtureSurveyJson());

  @override
  Future<LifecycleCleanupPreview> readCleanupPreview({
    bool retryAuthentication = true,
  }) async => LifecycleCleanupPreview.fromJson(fixtureCleanupJson());
}

String _bytes(int value) {
  const kib = 1024, mib = 1024 * 1024, gib = 1024 * 1024 * 1024;
  if (value >= gib) return '${(value / gib).toStringAsFixed(1)} GiB';
  if (value >= mib) return '${(value / mib).toStringAsFixed(1)} MiB';
  if (value >= kib) return '${(value / kib).toStringAsFixed(1)} KiB';
  return '$value B';
}

void main() {
  Future<void> pump(
    WidgetTester tester,
    FakeExportPackageTransport transport,
    FakeBackupPackageStore store, {
    int maxExportPackageBytes = ExportPackageFlow.defaultMaxPackageBytes,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          api: _ReadApi(),
          exportPackageTransport: transport,
          backupPackages: store,
          maxExportPackageBytes: maxExportPackageBytes,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(WidgetTester tester, String key) async {
    final finder = find.byKey(Key(key));
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
  }

  testWidgets('preflight renders included/excluded/unsupported and model warning', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    final transport = FakeExportPackageTransport(fixture);
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store);

    await tapKey(tester, 'preflight-account-package');
    await tester.pumpAndSettle();

    expect(transport.preflightCalls, 1);
    expect(store.calls, 0);
    expect(find.byKey(const Key('package-scope')), findsOneWidget);
    expect(
      find.textContaining('包含域：聊天、人格、记忆、附件、VRM 模型资产'),
      findsOneWidget,
    );
    expect(find.textContaining('空域：无'), findsOneWidget);
    expect(
      find.textContaining('未导出域：AI 配置（不含密钥）'),
      findsOneWidget,
    );
    expect(
      find.textContaining('不支持域：账号设置、设备本地模型'),
      findsOneWidget,
    );
    expect(find.textContaining('不是完整账号备份'), findsOneWidget);
    expect(
      find.textContaining('缺失 VRM 模型资产：预检不判断模型字节缺件'),
      findsOneWidget,
    );
    // Only summary metadata is rendered.
    expect(find.textContaining('喜欢咖啡'), findsNothing);
    expect(find.textContaining('unknown-file-contents'), findsNothing);
    expect(find.byKey(const Key('package-notice')), findsNothing);
  });

  testWidgets('both package actions are disabled while an export is in flight', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    final transport = FakeExportPackageTransport(fixture);
    final gate = Completer<void>();
    transport.createGate = gate;
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store);

    await tapKey(tester, 'export-account-package');
    await tester.pump();
    await tester.pump();
    expect(transport.createCalls, 1);
    // The create response is still pending: both actions must be disabled.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('export-account-package')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<FilledButton>(
            find.byKey(const Key('preflight-account-package')),
          )
          .onPressed,
      isNull,
    );
    expect(find.byKey(const Key('package-progress')), findsOneWidget);
    expect(find.textContaining('正在创建导出包'), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('package-progress')), findsNothing);
    expect(find.textContaining('已保存账号包'), findsOneWidget);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('export-account-package')))
          .onPressed,
      isNotNull,
    );
    expect(store.calls, 1);
  });

  testWidgets('a stale 409 shows the required failure banner and saves nothing', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    final transport = FakeExportPackageTransport(fixture)
      ..conflictOnDownload = 0;
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store);

    await tapKey(tester, 'export-account-package');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('package-notice')), findsOneWidget);
    expect(find.text(exportPackageStaleMessage), findsOneWidget);
    expect(find.byKey(const Key('package-progress')), findsNothing);
    expect(find.textContaining('已保存账号包'), findsNothing);
    expect(transport.downloadCalls, 1);
    expect(store.calls, 0);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('export-account-package')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('a 404 shows the recreate notice and stays a failure', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    final transport = FakeExportPackageTransport(fixture)
      ..notFoundOnDownload = 0;
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store);

    await tapKey(tester, 'export-account-package');
    await tester.pumpAndSettle();

    expect(find.text(exportPackageNotFoundMessage), findsOneWidget);
    expect(find.textContaining('已保存账号包'), findsNothing);
    expect(store.calls, 0);
  });

  testWidgets('success shows the saved name/size and the missing model warning', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 64,
      binarySize: 200,
      modelSize: 64,
    );
    final transport = FakeExportPackageTransport(fixture);
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store);

    await tapKey(tester, 'export-account-package');
    await tester.pumpAndSettle();

    expect(store.calls, 1);
    expect(store.lastName, 'jingyu-account-package-2026-12-24.zip');
    final zipBytes = store.lastBytes!;
    expect(find.byKey(const Key('package-notice')), findsOneWidget);
    expect(
      find.textContaining('已保存账号包：jingyu-account-package-2026-12-24.zip'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        '（${_bytes(zipBytes.length)}，共 ${fixture.files.length + 2} 个文件）',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('已取消保存'), findsNothing);

    await tester.ensureVisible(find.byKey(const Key('package-missing-models')));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('缺失 VRM 模型资产：旧模型（恢复时回默认形象）'),
      findsOneWidget,
    );
    expect(find.textContaining('不是完整账号备份'), findsOneWidget);
  });

  testWidgets('over-budget export is refused with an explicit notice and no save', (
    tester,
  ) async {
    final fixture = buildExportPackageFixture(
      chunkSizeBytes: 16,
      binarySize: 40,
      modelSize: 40,
    );
    final transport = FakeExportPackageTransport(fixture);
    final store = FakeBackupPackageStore();
    await pump(tester, transport, store, maxExportPackageBytes: 10);

    await tapKey(tester, 'export-account-package');
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('package-notice')), findsOneWidget);
    expect(find.textContaining('超过本机导出上限'), findsOneWidget);
    expect(find.textContaining('不会截断'), findsOneWidget);
    expect(find.textContaining('已保存账号包'), findsNothing);
    expect(transport.downloadCalls, 0);
    expect(store.calls, 0);
  });
}
