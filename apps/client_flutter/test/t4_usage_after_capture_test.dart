// R3/T4 「用量与对账」 AFTER capture (this branch).
//
// The BEFORE image of the same model-access usage card is rendered by
// `t4_usage_before_capture_test.dart` on the baseline revision. Both use the
// same viewport (390x844, DPR 1), light app theme, capture fonts, the same
// model-access fixture and the same scroll pinning of the 「预算与用量」
// header, so the entry pair shares a leading edge.
//
//   cd apps/client_flutter
//   flutter test --no-pub --update-goldens test/t4_usage_after_capture_test.dart \
//     --dart-define=T4_AFTER_CAPTURE=true \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<FLUTTER_ROOT>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/features/model_center/usage_reconciliation_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:client_flutter/net/usage_attempts_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _capture = bool.fromEnvironment('T4_AFTER_CAPTURE');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

Map<String, Object?> _hold({
  required String bucketKind,
  required String scope,
  required String unit,
  Object? currency,
  Object? initialBound,
  Object? remainingHold,
  Object? charged,
}) => {
  'bucketKind': bucketKind,
  'scope': scope,
  'unit': unit,
  'currency': currency,
  'initialBound': initialBound,
  'remainingHold': remainingHold,
  'charged': charged,
};

Map<String, Object?> _measure({
  required String metric,
  required String unit,
  Object? actual,
  Object? conversionVersion,
}) => {
  'metric': metric,
  'unit': unit,
  'actual': actual,
  'conversionVersion': conversionVersion,
};

Map<String, Object?> _attempt({
  required String publicId,
  required String startedAtUtc,
  required String capability,
  required String state,
  Object? reason,
  required String costStatus,
  required List<Map<String, Object?>> measures,
  required List<Map<String, Object?>> holds,
}) => {
  'publicId': publicId,
  'startedAtUtc': startedAtUtc,
  'budgetDay': '2026-12-19',
  'capability': capability,
  'budgetLayer': 'b2DeepChat',
  'origin': 'owner',
  'executor': 'host',
  'backend': 'cloud',
  'state': state,
  'reason': reason,
  'measures': measures,
  'holds': holds,
  'costStatus': costStatus,
  'revision': 3,
};

/// The TTS attempt that received its usage but is still waiting for the
/// provider bill: 120 characters settled, shared amount still reserved.
Map<String, Object?> get _ttsPending => _attempt(
  publicId: 'att-7f3a',
  startedAtUtc: '2026-12-19T12:00:00.000Z',
  capability: 'tts',
  state: 'pendingReview',
  reason: 'awaitingReceipt',
  costStatus: 'unknown',
  measures: [
    _measure(
      metric: 'characters',
      unit: 'character',
      actual: '120',
      conversionVersion: 'tts-char-v1',
    ),
  ],
  holds: [
    _hold(
      bucketKind: 'dailyTokens',
      scope: 'daily',
      unit: 'token',
      initialBound: '20000',
      remainingHold: '20000',
      charged: '0',
    ),
    _hold(
      bucketKind: 'capabilityUnit',
      scope: 'tts',
      unit: 'character',
      initialBound: '300',
      remainingHold: '180',
      charged: '120',
    ),
    _hold(
      bucketKind: 'parentTask',
      scope: 'run-7',
      unit: 'micro',
      currency: 'USD',
      initialBound: '300',
      remainingHold: '300',
      charged: '0',
    ),
  ],
);

/// A settled text attempt whose cost stays unknown (no price table this round).
Map<String, Object?> get _chatSettled => _attempt(
  publicId: 'att-2c91',
  startedAtUtc: '2026-12-19T09:30:00.000Z',
  capability: 'chat',
  state: 'settled',
  reason: null,
  costStatus: 'unknown',
  measures: [
    _measure(metric: 'inputTokens', unit: 'token', actual: '12400'),
    _measure(metric: 'outputTokens', unit: 'token', actual: '6000'),
  ],
  holds: [
    _hold(
      bucketKind: 'dailyTokens',
      scope: 'daily',
      unit: 'token',
      initialBound: null,
      remainingHold: '0',
      charged: '18400',
    ),
  ],
);

/// A legacy row with no provable bound: nothing here may be shown as zero.
Map<String, Object?> get _legacyUnbounded => _attempt(
  publicId: 'att-0e55',
  startedAtUtc: '2026-12-18T01:00:00.000Z',
  capability: 'chat',
  state: 'pendingReview',
  reason: 'legacyUnknownUnbounded',
  costStatus: 'unknown',
  measures: [_measure(metric: 'totalTokens', unit: 'token', actual: null)],
  holds: [
    _hold(
      bucketKind: 'dailyTokens',
      scope: 'daily',
      unit: 'token',
      initialBound: null,
      remainingHold: null,
      charged: null,
    ),
  ],
);

Map<String, Object?> _page({
  required List<Map<String, Object?>> buckets,
  required int pendingCount,
  required String? oldestStartedAtUtc,
  required List<Map<String, Object?>> items,
  bool outsideWindow = false,
}) => {
  'schemaVersion': usageAttemptsSchemaVersion,
  'asOfUtc': '2026-12-19T13:00:00.000Z',
  'budgetDay': '2026-12-19',
  'zoneRevision': 'zone-7',
  'summary': {
    'startDay': '2026-12-13',
    'endDay': '2026-12-19',
    'buckets': buckets,
  },
  'outstanding': {
    'pendingCount': pendingCount,
    'oldestStartedAtUtc': oldestStartedAtUtc,
    'affectedCapabilities': pendingCount == 0 ? const <Object?>[] : ['tts'],
    'affectedBuckets': pendingCount == 0
        ? const <Object?>[]
        : [
            {'bucketKind': 'capabilityTokens', 'scope': 'tts'},
          ],
    'outsideWindow': outsideWindow,
  },
  'items': items,
  'nextCursor': null,
};

final _daily = {
  'bucketKind': 'dailyTokens',
  'scope': 'daily',
  'unit': 'token',
  'currency': null,
  'limit': '100000',
  'settled': '70000',
  'held': '20000',
  'available': '10000',
  'boundState': 'known',
};
final _ttsUnit = {
  'bucketKind': 'capabilityUnit',
  'scope': 'tts',
  'unit': 'character',
  'currency': null,
  'limit': null,
  'settled': '120',
  'held': '180',
  'available': null,
  'boundState': 'known',
};
final _parentMoney = {
  'bucketKind': 'parentTask',
  'scope': 'run-7',
  'unit': 'micro',
  'currency': 'USD',
  'limit': '300',
  'settled': '0',
  'held': '300',
  'available': '0',
  'boundState': 'known',
};

/// Read-only fake: the port has no write method at all.
final class _Api implements UsageAttemptsApi {
  _Api(this.reply);

  final UsageAttemptsPage Function() reply;

  @override
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  }) async => UsageAttemptsLoaded(reply());
}

final class _FailingApi implements UsageAttemptsApi {
  @override
  Future<UsageAttemptsRead> readPage({
    required String aiId,
    required UsageAttemptsQuery query,
  }) async => throw StateError('host unavailable');
}

/// Same model-access fixture as the BEFORE capture.
final class _Port implements ModelAccessPort {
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
  Future<ProviderCatalog> loadProviderCatalog(String providerId) async =>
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
  Future<ModelUsageOverview> loadUsage(String profileId) async =>
      ModelUsageOverview(
        usageStatus: ModelAccessReadStatus.loaded,
        budgetStatus: ModelAccessReadStatus.loaded,
        budgetDay: '2026-12-19',
        offsetMinutes: 480,
        recordedTokens: BigInt.from(18400),
        byCapability: {ModelCapability.chat: BigInt.from(18400)},
        byLayer: {BudgetLayer.b2DeepChat: BigInt.from(18400)},
        unknownCapabilities: const {ModelCapability.tts},
        dailyTokens: 100000,
        layerLimits: const {BudgetLayer.b2DeepChat: 60000},
        capabilityLimits: const {ModelCapability.chat: 60000},
      );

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
  }) async => throw StateError('evidence capture does not write');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} is not used');
}

Future<void> _loadFonts() async {
  final cjkBytes = await File(_cjk).readAsBytes();
  final iconBytes = await File(_icons).readAsBytes();
  for (final family in ['Ahem', 'Roboto', 'CaptureCJK']) {
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(cjkBytes)))).load();
  }
  await (FontLoader(
    'MaterialIcons',
  )..addFont(Future.value(ByteData.sublistView(iconBytes)))).load();
}

ThemeData _theme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    textTheme: base.textTheme.apply(fontFamily: 'CaptureCJK'),
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(
        fontFamily: 'CaptureCJK',
      ),
    ),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 40)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }
  await tester.pumpAndSettle();
}

void _viewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _golden(WidgetTester tester, Key boundary, String name) async {
  expect(tester.takeException(), isNull);
  await expectLater(
    find.byKey(boundary),
    matchesGoldenFile('../evidence/r3/batch2/T4/after/$name.png'),
  );
}

Future<void> _pumpPage(WidgetTester tester, Key boundary, Widget home) async {
  _viewport(tester);
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _theme(),
        home: home,
      ),
    ),
  );
  await _settle(tester);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!_capture || _cjk.isEmpty || _icons.isEmpty || !File(_cjk).existsSync()) {
    test(
      'T4 after capture requires T4_AFTER_CAPTURE and font dart-defines',
      () {},
      skip: 'evidence capture only',
    );
    return;
  }

  setUpAll(_loadFonts);

  testWidgets('after: model access usage card with the entry', (tester) async {
    const boundary = Key('t4-after-model-access');
    await _pumpPage(
      tester,
      boundary,
      ModelAccessScreen(
        api: _Port(),
        budgetWriter: _Writer(),
        usageAttemptsApi: _Api(
          () => UsageAttemptsPage.fromJson(
            _page(
              buckets: [_daily, _ttsUnit, _parentMoney],
              pendingCount: 1,
              oldestStartedAtUtc: '2026-12-19T12:00:00.000Z',
              items: [_ttsPending, _chatSettled],
            ),
            expectedLimit: 20,
          ),
        ),
        isSessionCurrent: () => true,
      ),
    );
    final header = find.text('预算与用量');
    expect(header, findsOneWidget);
    await tester.scrollUntilVisible(
      header,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(
      tester.element(header),
      alignment: 0.0,
      duration: Duration.zero,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('usage-reconciliation-profile-a')), findsOneWidget);
    await _golden(tester, boundary, 'model-access-usage-card');
  });

  testWidgets('after: reconciliation page states', (tester) async {
    const boundary = Key('t4-after-reconciliation');
    await _pumpPage(
      tester,
      boundary,
      UsageReconciliationScreen(
        api: _Api(
          () => UsageAttemptsPage.fromJson(
            _page(
              buckets: [_daily, _ttsUnit, _parentMoney],
              pendingCount: 1,
              oldestStartedAtUtc: '2026-12-19T12:00:00.000Z',
              items: [_ttsPending, _chatSettled],
            ),
            expectedLimit: 20,
          ),
        ),
        aiId: 'profile-a',
        aiLabel: '鲸 A',
      ),
    );
    await _golden(tester, boundary, 'reconciliation-default');

    // The per-attempt rows are reached by scrolling, so they get their own
    // raster.
    await tester.scrollUntilVisible(
      find.byKey(const Key('usage-reconciliation-item-att-7f3a')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await _golden(tester, boundary, 'reconciliation-items');
  });

  testWidgets('after: pending attempts with reasons and unknown amounts', (
    tester,
  ) async {
    const boundary = Key('t4-after-pending');
    await _pumpPage(
      tester,
      boundary,
      UsageReconciliationScreen(
        api: _Api(
          () => UsageAttemptsPage.fromJson(
            _page(
              buckets: [
                {
                  'bucketKind': 'dailyTokens',
                  'scope': 'daily',
                  'unit': 'token',
                  'currency': null,
                  'limit': '100000',
                  'settled': '70000',
                  'held': null,
                  'available': null,
                  'boundState': 'unknown',
                },
              ],
              pendingCount: 3,
              oldestStartedAtUtc: '2026-12-18T01:00:00.000Z',
              items: [_legacyUnbounded, _ttsPending],
              outsideWindow: true,
            ),
            expectedLimit: 20,
          ),
        ),
        aiId: 'profile-a',
        aiLabel: '鲸 A',
      ),
    );
    expect(find.text('上界未知，已暂停此额度'), findsOneWidget);
    await _golden(tester, boundary, 'reconciliation-pending');

    await tester.scrollUntilVisible(
      find.byKey(const Key('usage-reconciliation-item-att-0e55')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await _golden(tester, boundary, 'reconciliation-pending-items');
  });

  testWidgets('after: an empty window is reported as empty', (tester) async {
    const boundary = Key('t4-after-empty');
    await _pumpPage(
      tester,
      boundary,
      UsageReconciliationScreen(
        api: _Api(
          () => UsageAttemptsPage.fromJson(
            _page(
              buckets: const <Map<String, Object?>>[],
              pendingCount: 0,
              oldestStartedAtUtc: null,
              items: const <Map<String, Object?>>[],
            ),
            expectedLimit: 20,
          ),
        ),
        aiId: 'profile-a',
        aiLabel: '鲸 A',
      ),
    );
    await _golden(tester, boundary, 'reconciliation-empty');
  });

  testWidgets('after: a failed read shows the failure alone', (tester) async {
    const boundary = Key('t4-after-error');
    await _pumpPage(
      tester,
      boundary,
      const UsageReconciliationScreen(
        api: null,
        aiId: 'profile-a',
        aiLabel: '鲸 A',
      ),
    );
    await _golden(tester, boundary, 'reconciliation-no-connection');

    const failing = Key('t4-after-host-error');
    await _pumpPage(
      tester,
      failing,
      UsageReconciliationScreen(
        api: _FailingApi(),
        aiId: 'profile-a',
        aiLabel: '鲸 A',
      ),
    );
    await _golden(tester, failing, 'reconciliation-error');
  });
}
