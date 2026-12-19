// R3/T4 「用量与对账」 BEFORE capture: baseline main@94b61f00 only.
//
// Baseline-safe: it imports only APIs that exist on the baseline revision, so
// the Before golden can be rendered before any production edit. It reproduces
// the same viewport (390x844, DPR 1), light app theme, capture fonts and model
// access fixture the AFTER capture uses, and pins the 「预算与用量」 section
// header to the top of the scroll viewport so both frames share a leading edge.
// On the baseline the usage card has no 「用量与对账」 entry.
//
// It refuses to run outside the baseline revision, so it can never overwrite the
// committed before image from a later branch.
//
//   cd apps/client_flutter
//   flutter test --no-pub --update-goldens test/t4_usage_before_capture_test.dart \
//     --dart-define=T4_BEFORE_CAPTURE=true \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
//     --dart-define=CAPTURE_ICON_FONT=<FLUTTER_ROOT>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _capture = bool.fromEnvironment('T4_BEFORE_CAPTURE');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');
const _baselineShortSha = '94b61f0';

Future<bool> _onBaselineRevision() async {
  try {
    final result = await Process.run('git', <String>[
      'rev-parse',
      '--short',
      'HEAD',
    ], workingDirectory: Directory.current.path);
    return result.stdout.toString().trim().startsWith(_baselineShortSha);
  } catch (_) {
    return false;
  }
}

/// One owned AI with a configured daily budget and one recorded chat day, so
/// the usage card renders the same honest content in both stages.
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

void main() async {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!_capture || _cjk.isEmpty || _icons.isEmpty || !File(_cjk).existsSync()) {
    test(
      'T4 before capture requires T4_BEFORE_CAPTURE and font dart-defines',
      () {},
      skip: 'evidence capture only',
    );
    return;
  }
  // Real process I/O must stay outside the widget test's fake-async zone.
  final onBaseline = await _onBaselineRevision();

  setUpAll(_loadFonts);

  testWidgets('before: model access usage card without the entry', (
    tester,
  ) async {
    expect(onBaseline, isTrue, reason: 'baseline revision only');
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const boundary = Key('t4-before-model-access');
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _theme(),
          home: ModelAccessScreen(api: _Port(), budgetWriter: _Writer()),
        ),
      ),
    );
    await _settle(tester);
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
    expect(find.byKey(const Key('usage-summary-profile-a')), findsOneWidget);
    expect(find.text('用量与对账'), findsNothing);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile(
        '../evidence/r3/batch2/T4/before/model-access-usage-card.png',
      ),
    );
    expect(tester.takeException(), isNull);
  });
}
