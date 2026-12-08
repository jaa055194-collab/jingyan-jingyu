import 'dart:io';

import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Writer implements AiConfigWriter {
  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) async => throw UnimplementedError();

  @override
  Future<ProviderConfigView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<String>? capabilities,
    bool? enabled,
  }) async => throw UnimplementedError();

  @override
  Future<void> initializePersona(
    String aiProfileId, {
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
  }) async {}

  @override
  Future<void> editPersona(
    String aiProfileId, {
    required int expectedVersion,
    required String reason,
    required Map<String, String?> p0,
    required Map<String, String?> p1,
    required Map<String, String?> p2,
  }) async {}

  @override
  Future<void> setChatBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {}

  @override
  Future<void> setChatFastBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {}

  @override
  Future<void> setImageBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {}

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) async {}
}

ProviderConfigView _provider(String id, String name) => ProviderConfigView(
  id: id,
  name: name,
  baseUrl: 'https://provider.example/v1',
  keyMask: '****abcd',
  enabled: true,
  capabilities: const ['chat'],
);

void main() {
  setUpAll(() async {
    const fonts = [
      ('Ahem', String.fromEnvironment('CAPTURE_CJK_FONT')),
      ('MaterialIcons', String.fromEnvironment('CAPTURE_ICON_FONT')),
    ];
    for (final (family, path) in fonts) {
      final bytes = File(path).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
  });

  testWidgets('saved providers are selectable and test the catalog', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        home: RepaintBoundary(
          key: const Key('chat-provider-capture'),
          child: AiConfigEditor(
            writer: _Writer(),
            resolveProfileId: (_) async => 'profile',
            ownedAiAccountIds: const ['ai-1'],
            readProviders: () async => DiagnosticsRead.loaded([
              _provider('prov-a', 'A'),
              _provider('prov-b', 'DeepSeek'),
            ]),
            readCatalog: (providerId) async =>
                DiagnosticsRead.loaded(ModelCatalog(['deepseek-chat'])),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Future<void> show(Key key) async {
      await tester.scrollUntilVisible(
        find.byKey(key),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
    }

    await show(const Key('binding-provider-select'));
    await tester.tap(find.byKey(const Key('binding-provider-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('DeepSeek · prov-b').last);
    await tester.pumpAndSettle();
    await show(const Key('binding-catalog-status'));
    await expectLater(
      find.byKey(const Key('chat-provider-capture')),
      matchesGoldenFile('provider-selection-after-390x844-light.png'),
    );
  });
}
