import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/diary_screen.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/model_access_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

/// Synthetic diary fixture connection: the diary list reads as empty and the
/// generation write is refused with the host's real modelUnavailable failure.
final class _CaptureDiaryConnection extends HostConnection {
  _CaptureDiaryConnection()
    : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'GET') return {'items': <Object?>[]};
    throw const HostRequestException(
      Failure(FailureCode.modelUnavailable, 'B0 模型不可用'),
    );
  }
}

/// Read-only model access fixture with an unconfigured budget overview.
final class _CaptureAccess implements ModelAccessPort {
  static const _mediaCapabilities = {
    ModelCapability.chat,
    ModelCapability.chatFast,
    ModelCapability.vision,
    ModelCapability.imageGen,
    ModelCapability.tts,
    ModelCapability.asr,
    ModelCapability.embedding,
  };

  final _provider = ModelProviderView(
    id: 'provider-media',
    name: 'Synthetic Media Provider',
    baseUrl: 'https://media.example.test/v1',
    keyMask: '****0000',
    enabled: true,
    capabilities: _mediaCapabilities,
    kind: ModelProviderKind.cloud,
  );

  static const _models = {
    ModelCapability.chat: 'chat-model',
    ModelCapability.chatFast: 'fast-model',
    ModelCapability.vision: 'vision-model',
    ModelCapability.imageGen: 'image-model',
    ModelCapability.tts: 'speech-model',
    ModelCapability.asr: 'transcribe-model',
    ModelCapability.embedding: 'embed-model',
  };

  @override
  Future<List<ModelProviderView>> loadProviders() async => [_provider];

  @override
  Future<ProviderCatalog> loadProviderCatalog(String providerId) async =>
      ProviderCatalog(
        models: _models.values.toList(),
        features: const {'stream', 'vision'},
      );

  @override
  Future<Map<ModelCapability, AccountDefaultBinding>>
  loadAccountDefaults() async => {
    for (final entry in _models.entries)
      entry.key: AccountDefaultBinding(
        capability: entry.key,
        providerId: _provider.id,
        model: entry.value,
      ),
  };

  @override
  Future<List<AiProfileTarget>> loadAiProfiles() async => const [
    AiProfileTarget(
      accountId: 'ai-demo',
      displayName: '示例 AI',
      disabled: false,
      profileId: 'profile-demo',
    ),
  ];

  @override
  Future<Map<ModelCapability, AiModelBinding>> loadBindings(
    String profileId,
  ) async => {
    for (final entry in _models.entries)
      entry.key: AiModelBinding(
        profileId: profileId,
        capability: entry.key,
        providerId: _provider.id,
        model: entry.value,
      ),
  };

  @override
  Future<List<ChatFallback>> loadChatFallbacks(String profileId) async =>
      const [];

  @override
  Future<ModelUsageOverview> loadUsage(String profileId) async =>
      ModelUsageOverview(
        usageStatus: ModelAccessReadStatus.loaded,
        budgetStatus: ModelAccessReadStatus.unconfigured,
        budgetDay: '2026-12-10',
        offsetMinutes: 480,
        recordedTokens: BigInt.zero,
        byCapability: {
          for (final capability in _models.keys) capability: BigInt.zero,
        },
        byLayer: const {},
        unknownCapabilities: const {},
        dailyTokens: null,
        layerLimits: const {},
        capabilityLimits: const {},
      );

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Capture fixture is read-only: $invocation');
}

/// Non-saving writer stub: its presence enables the 配置预算 action, but no
/// capture scenario ever triggers a write.
final class _CaptureWriter implements AiConfigWriter {
  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('Capture writer is inert: $invocation');
}

Future<void> _loadFonts() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (font.existsSync()) {
    final bytes = font.readAsBytesSync();
    for (final family in ['Ahem', 'Roboto']) {
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  }
  final icons = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (icons.existsSync()) {
    await (FontLoader(
          'MaterialIcons',
        )..addFont(Future.value(ByteData.sublistView(icons.readAsBytesSync()))))
        .load();
  }
}

void main() {
  const capture = bool.fromEnvironment('API_INTEGRATION_CAPTURE');
  const phase = String.fromEnvironment(
    'API_INTEGRATION_PHASE',
    defaultValue: 'after',
  );

  testWidgets('diary modelUnavailable notice $phase 412x915 light', (
    tester,
  ) async {
    await _loadFonts();
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const imageKey = Key('diary-capture');
    await tester.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: DiaryScreen(
            api: CompanionApi(_CaptureDiaryConnection()),
            aiAccountId: 'ai-demo',
            aiDisplayName: '示例 AI',
            onOpenModelAccess: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('diary-generate')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('diary-notice')), findsOneWidget);
    expect(find.textContaining('B0 预算层'), findsOneWidget);
    expect(find.textContaining('不会用模板伪造'), findsOneWidget);
    expect(find.byKey(const Key('diary-open-model-access')), findsOneWidget);
    expect(find.text('去配置模型与预算'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('$phase-diary-notice-412x915-light.png'),
    );
  }, skip: !capture || phase != 'after');

  testWidgets('model budget action $phase 412x915 light', (tester) async {
    await _loadFonts();
    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    const imageKey = Key('model-budget-capture');
    await tester.pumpWidget(
      RepaintBoundary(
        key: imageKey,
        child: MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: ModelAccessScreen(
            api: _CaptureAccess(),
            budgetWriter: _CaptureWriter(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final usageCard = find.byKey(const Key('usage-summary-profile-demo'));
    await tester.ensureVisible(usageCard);
    await tester.pumpAndSettle();
    expect(find.textContaining('预算未配置'), findsOneWidget);
    expect(find.byKey(const Key('budget-edit-profile-demo')), findsOneWidget);
    expect(find.text('配置预算'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('$phase-model-budget-412x915-light.png'),
    );
  }, skip: !capture || phase != 'after');
}
