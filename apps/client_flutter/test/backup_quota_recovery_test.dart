import 'package:client_flutter/features/lifecycle/backup_quota_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/lifecycle_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'support/import_package_fixtures.dart';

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

  @override
  Future<LifecycleExportBundle> exportBundle({
    bool retryAuthentication = true,
  }) async => LifecycleExportBundle.fromJson({
    'ownerAccountId': 'owner',
    'files': {'persona.json': '{}'},
    'manifest': {'formatVersion': 1, 'counts': <String, Object?>{}},
    'sha256sums': 'sums',
  });
}

void main() {
  FakeImportPackageTransport transportOf(ImportPackageZipFixture fixture) =>
      FakeImportPackageTransport(fixture);

  Future<void> pump(
    WidgetTester tester,
    FakeImportPackageTransport transport,
    FakeLocalPackagePicker picker,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: BackupQuotaScreen(
          api: _ReadApi(),
          importPackageTransport: transport,
          localPackagePicker: picker,
          listImportTargets: () async => fixtureImportTargets(),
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
    await tester.pumpAndSettle();
  }

  Future<void> chooseMapping(WidgetTester tester) async {
    await tapKey(tester, 'import-mapping-target-profile-src-ai-target-1');
    await tapKey(tester, 'import-mapping-create-profile-old');
  }

  testWidgets('full local recovery works without any in-memory export', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);

    // v1 import still requires an in-memory export; recovery does not.
    final v1Import = tester.widget<FilledButton>(
      find.byKey(const Key('import-lifecycle')),
    );
    expect(v1Import.onPressed, isNull);
    expect(find.byKey(const Key('import-local-package')), findsOneWidget);

    await tapKey(tester, 'import-local-package');
    expect(picker.calls, 1);
    expect(transport.registerCalls, 1);
    expect(transport.preflightCalls, 1);
    expect(find.byKey(const Key('import-preflight')), findsOneWidget);
    expect(find.byKey(const Key('import-mapping')), findsOneWidget);
    expect(find.text('来源：小鲸（ai-src）'), findsOneWidget);
    expect(find.text('来源：老鲸（ai-old）'), findsOneWidget);
    expect(find.byKey(const Key('import-declared-missing')), findsOneWidget);

    // Fail-closed: nothing frozen until every source is explicitly mapped.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-freeze-mapping')))
          .onPressed,
      isNull,
    );

    await chooseMapping(tester);
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-freeze-mapping')))
          .onPressed,
      isNotNull,
    );
    await tapKey(tester, 'import-freeze-mapping');
    expect(transport.mappingCalls, 1);
    expect(transport.mappingRequests.single, {
      'profile-src': {'targetAiProfileId': 'ai-target-1'},
      'profile-old': {'create': true},
    });

    await tapKey(tester, 'import-commit');
    expect(transport.commitCalls, 1);
    expect(find.byKey(const Key('import-result')), findsOneWidget);
    expect(find.textContaining('记忆来源缺失：1 · 删除水位命中：2'), findsOneWidget);
    expect(find.textContaining('冲突：1'), findsOneWidget);
    expect(find.textContaining('persona 1'), findsOneWidget);
    expect(find.textContaining('新建 AI：1 个'), findsOneWidget);
    expect(find.textContaining('回执已由宿主保存'), findsAtLeastNWidgets(1));
    // No file content or paths are rendered.
    expect(find.textContaining('喜欢咖啡'), findsNothing);
    expect(find.textContaining('attachments/att-1'), findsNothing);
    // The v1 _exported-dependent notice never appeared.
    expect(find.byKey(const Key('lifecycle-action-notice')), findsNothing);
  });

  testWidgets('mapping duplicate target is rejected client-side', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);
    await tapKey(tester, 'import-local-package');

    await tapKey(tester, 'import-mapping-target-profile-src-ai-target-1');
    await tapKey(tester, 'import-mapping-target-profile-old-ai-target-1');
    // Same target for both sources → freeze stays disabled, no request.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-freeze-mapping')))
          .onPressed,
      isNull,
    );
    expect(transport.mappingCalls, 0);
  });

  testWidgets('upload failure resumes the SAME batch without re-registering', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    transport.chunkErrorOn[1] = const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);

    await tapKey(tester, 'import-local-package');
    expect(transport.registerCalls, 1);
    expect(find.byKey(const Key('import-notice')), findsOneWidget);
    expect(find.byKey(const Key('import-retry')), findsOneWidget);
    expect(transport.mappingCalls, 0);

    // Clear the failure and retry: the picker is asked for the same local
    // package again, but registration never repeats.
    transport.chunkErrorOn.clear();
    await tapKey(tester, 'import-retry');
    expect(picker.calls, 2);
    expect(transport.registerCalls, 1);
    expect(transport.preflightCalls, 1);
    expect(find.byKey(const Key('import-mapping')), findsOneWidget);

    await chooseMapping(tester);
    await tapKey(tester, 'import-freeze-mapping');
    await tapKey(tester, 'import-commit');
    expect(find.byKey(const Key('import-result')), findsOneWidget);
    expect(transport.commitCalls, 1);
  });

  testWidgets('published retry returns the same receipt', (tester) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);
    await tapKey(tester, 'import-local-package');
    await chooseMapping(tester);
    await tapKey(tester, 'import-freeze-mapping');
    await tapKey(tester, 'import-commit');
    expect(find.byKey(const Key('import-result')), findsOneWidget);

    await tapKey(tester, 'import-receipt');
    expect(transport.commitCalls, 2);
    expect(transport.registerCalls, 1);
    expect(transport.lastCommittedBatchId, FakeImportPackageTransport.batchId);
    expect(find.byKey(const Key('import-result')), findsOneWidget);
    expect(find.textContaining('回执已由宿主保存'), findsAtLeastNWidgets(1));
  });

  testWidgets('v1-only host shows the exact legacy notice and stops', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture)
      ..registerError = const HostRequestException(
        Failure(FailureCode.notFound, '宿主请求失败 (404)'),
      );
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);

    await tapKey(tester, 'import-local-package');
    expect(find.text('当前宿主仅支持旧版账号包，请升级后导入'), findsOneWidget);
    expect(transport.uploadRequests, isEmpty);
    expect(find.byKey(const Key('import-mapping')), findsNothing);
    expect(transport.mappingCalls, 0);
    // The existing v1 import entry is untouched and still gated on _exported.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-lifecycle')))
          .onPressed,
      isNull,
    );
  });

  testWidgets('checksum mismatch stops locally; declared missing does not', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    final badPackage = buildImportPackageZipFixture(
      swapFileShaPath: 'persona.json',
    );
    final picker = FakeLocalPackagePicker(badPackage.zipBytes);
    await pump(tester, transport, picker);

    await tapKey(tester, 'import-local-package');
    expect(find.byKey(const Key('import-notice')), findsOneWidget);
    expect(find.textContaining('账号包文件校验失败'), findsOneWidget);
    expect(transport.registerCalls, 0);
    expect(transport.uploadRequests, isEmpty);
    // declaredMissing is metadata: the good package never triggers a blocker.
    expect(find.textContaining('声明缺件是阻断项'), findsNothing);
  });

  testWidgets('existing v1 export/import path is preserved', (tester) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture);
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);

    await tapKey(tester, 'export-lifecycle');
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-lifecycle')))
          .onPressed,
      isNotNull,
    );
    // Recovery entry is independent of _exported and still available.
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('import-local-package')))
          .onPressed,
      isNotNull,
    );
  });

  testWidgets('Q5: version-conflict freeze offers explicit copy confirmation', (
    tester,
  ) async {
    final fixture = buildImportPackageZipFixture();
    final transport = transportOf(fixture)..freezeCopyRequired = true;
    final picker = FakeLocalPackagePicker(fixture.zipBytes);
    await pump(tester, transport, picker);

    await tapKey(tester, 'import-local-package');
    await chooseMapping(tester);
    await tapKey(tester, 'import-freeze-mapping');
    // 409 confirmCreateCopyRequired: no new copy without confirmation, and
    // the explicit action button is offered.
    expect(transport.createdBatchIds, hasLength(1));
    expect(find.byKey(const Key('import-create-copy')), findsOneWidget);
    expect(find.textContaining('显式确认创建新副本'), findsOneWidget);

    await tapKey(tester, 'import-create-copy');
    // Re-register at the host's suggested version with confirmCreateCopy.
    expect(transport.registerRequests.length, 2);
    expect(transport.registerRequests.last.mappingVersion, 2);
    expect(transport.registerRequests.last.confirmCreateCopy, isTrue);
    expect(transport.createdBatchIds, hasLength(2));
    // The same flow continues on the new batch.
    expect(find.byKey(const Key('import-mapping')), findsOneWidget);
    expect(
      transport.uploadRequests.last.batchId,
      isNot(FakeImportPackageTransport.batchId),
    );

    await chooseMapping(tester);
    await tapKey(tester, 'import-freeze-mapping');
    await tapKey(tester, 'import-commit');
    expect(find.byKey(const Key('import-result')), findsOneWidget);
    expect(
      transport.lastCommittedBatchId,
      '${FakeImportPackageTransport.batchId}-copy-2',
    );
  });
}
