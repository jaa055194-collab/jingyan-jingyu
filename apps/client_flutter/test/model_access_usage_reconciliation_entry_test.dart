import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/features/model_center/usage_reconciliation_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:client_flutter/net/usage_attempts_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// R3/T4 entry: 设置 → 模型接入 → 该 AI 的今日用量卡 → 「用量与对账」.
///
/// The entry is read-only and stays visible even when the usage card above it
/// could not be read; it is guarded by the same session fence as the
/// model-access route and never opens a page that could only guess.
final class _Port implements ModelAccessPort {
  bool failUsage = false;

  @override
  Future<List<ModelProviderView>> loadProviders() async => [
    ModelProviderView(
      id: 'provider-a',
      name: 'Provider A',
      baseUrl: 'https://provider.example/v1',
      keyMask: '****1234',
      enabled: true,
      capabilities: const {ModelCapability.chat, ModelCapability.tts},
      kind: ModelProviderKind.cloud,
    ),
  ];

  @override
  Future<ProviderCatalog> loadProviderCatalog(String profileId) async =>
      ProviderCatalog(models: const ['model-a'], features: const {'stream'});

  @override
  Future<Map<ModelCapability, AccountDefaultBinding>>
  loadAccountDefaults() async => const {};

  @override
  Future<List<AiProfileTarget>> loadAiProfiles() async => const [
    AiProfileTarget(
      accountId: 'ai-a',
      displayName: '鲸 A',
      disabled: false,
      profileId: 'profile-a',
    ),
  ];

  @override
  Future<Map<ModelCapability, AiModelBinding>> loadBindings(
    String profileId,
  ) async => const {};

  @override
  Future<List<ChatFallback>> loadChatFallbacks(String profileId) async =>
      const [];

  @override
  Future<ModelUsageOverview> loadUsage(String profileId) async {
    if (failUsage) throw StateError('usage unreadable');
    return ModelUsageOverview(
      usageStatus: ModelAccessReadStatus.loaded,
      budgetStatus: ModelAccessReadStatus.loaded,
      budgetDay: '2026-12-19',
      offsetMinutes: 480,
      recordedTokens: BigInt.from(18400),
      byCapability: {ModelCapability.chat: BigInt.from(18400)},
      byLayer: {BudgetLayer.b2DeepChat: BigInt.from(18400)},
      unknownCapabilities: const {},
      dailyTokens: 100000,
      layerLimits: const {BudgetLayer.b2DeepChat: 60000},
      capabilityLimits: const {ModelCapability.chat: 60000},
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not used');
}

final class _Writer implements AiConfigWriter {
  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) async => throw StateError('the entry test never writes');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not used');
}

final class _Attempts implements UsageAttemptsApi {
  final calls = <UsageAttemptsQuery>[];

  @override
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  }) async {
    calls.add(query);
    return UsageAttemptsLoaded(
      UsageAttemptsPage.fromJson({
        'schemaVersion': usageAttemptsSchemaVersion,
        'asOfUtc': '2026-12-19T13:00:00.000Z',
        'budgetDay': '2026-12-19',
        'zoneRevision': 'zone-7',
        'summary': {
          'startDay': '2026-12-13',
          'endDay': '2026-12-19',
          'buckets': const <Object?>[],
        },
        'outstanding': {
          'pendingCount': 0,
          'oldestStartedAtUtc': null,
          'affectedCapabilities': const <Object?>[],
          'affectedBuckets': const <Object?>[],
          'outsideWindow': false,
        },
        'items': const <Object?>[],
        'nextCursor': null,
      }, expectedLimit: query.limit),
    );
  }
}

Future<void> _pump(
  WidgetTester tester, {
  required _Port port,
  UsageAttemptsApi? attempts,
  bool Function()? isSessionCurrent,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: ModelAccessScreen(
        api: port,
        budgetWriter: _Writer(),
        usageAttemptsApi: attempts,
        isSessionCurrent: isSessionCurrent,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openEntry(WidgetTester tester) async {
  final entry = find.byKey(const Key('usage-reconciliation-profile-a'));
  await tester.scrollUntilVisible(
    entry,
    200,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the usage card offers 用量与对账 and opens the read-only page', (
    tester,
  ) async {
    final attempts = _Attempts();
    var current = true;
    await _pump(
      tester,
      port: _Port(),
      attempts: attempts,
      isSessionCurrent: () => current,
    );

    final entry = find.byKey(const Key('usage-reconciliation-profile-a'));
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('用量与对账'), findsOneWidget);
    // The budget editor entry is untouched.
    expect(find.byKey(const Key('budget-edit-profile-a')), findsOneWidget);

    await tester.tap(entry);
    await tester.pumpAndSettle();

    expect(find.byType(UsageReconciliationScreen), findsOneWidget);
    final screen = tester.widget<UsageReconciliationScreen>(
      find.byType(UsageReconciliationScreen),
    );
    expect(screen.aiId, 'profile-a');
    expect(screen.aiLabel, '鲸 A');
    expect(screen.api, same(attempts));
    expect(screen.isSessionCurrent, isNotNull);
    expect(screen.isSessionCurrent!(), isTrue);
    // The opened page reads exactly once, for the AI the card belongs to.
    expect(attempts.calls, hasLength(1));
    expect(find.text('所选窗口内没有已记录的用量尝试'), findsOneWidget);
  });

  testWidgets('the entry stays visible when the usage card cannot be read', (
    tester,
  ) async {
    final port = _Port()..failUsage = true;
    await _pump(tester, port: port, attempts: _Attempts());
    expect(find.text('用量/预算暂不可读'), findsOneWidget);
    final entry = find.byKey(const Key('usage-reconciliation-profile-a'));
    await tester.scrollUntilVisible(
      entry,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(entry, findsOneWidget);
  });

  testWidgets('a caller without a reader only shows the honest notice', (
    tester,
  ) async {
    await _pump(tester, port: _Port());
    await _openEntry(tester);
    expect(find.byType(UsageReconciliationScreen), findsNothing);
    expect(find.text('连接宿主并解锁后才能查看用量与对账。'), findsOneWidget);
  });

  testWidgets('a session change after the tap does not open the page', (
    tester,
  ) async {
    await _pump(
      tester,
      port: _Port(),
      attempts: _Attempts(),
      isSessionCurrent: () => false,
    );
    await _openEntry(tester);
    expect(find.byType(UsageReconciliationScreen), findsNothing);
    expect(find.text('登录、解锁或账号状态已变更，请重新打开此页。'), findsOneWidget);
  });
}
