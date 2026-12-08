import 'dart:io';

import 'package:client_flutter/features/ai_config/ai_config_editor.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const phase = String.fromEnvironment('CAPTURE_PHASE', defaultValue: 'before');

class _Writer implements AiConfigWriter {
  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) async {
    return ProviderConfigView(
      id: 'prov-current-host',
      name: name,
      baseUrl: baseUrl,
      keyMask: '****abcd',
      enabled: true,
      capabilities: capabilities.toList(),
    );
  }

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

  testWidgets('provider catalog test uses the existing manual provider field', (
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

    await show(const Key('provider-name'));
    await tester.enterText(find.byKey(const Key('provider-name')), 'DeepSeek');
    await tester.enterText(
      find.byKey(const Key('provider-base-url')),
      'https://provider.example/v1',
    );
    await tester.enterText(
      find.byKey(const Key('provider-api-key')),
      'synthetic-key',
    );
    await show(const Key('provider-create'));
    await tester.tap(find.byKey(const Key('provider-create')));
    await tester.pumpAndSettle();
    await show(const Key('binding-provider'));
    await tester.enterText(
      find.byKey(const Key('binding-provider')),
      'prov-current-host',
    );
    await tester.enterText(
      find.byKey(const Key('binding-model')),
      'deepseek-chat',
    );
    await show(const Key('binding-catalog-read'));
    await tester.tap(find.byKey(const Key('binding-catalog-read')));
    await tester.pumpAndSettle();
    await show(const Key('binding-catalog-status'));
    await expectLater(
      find.byKey(const Key('chat-provider-capture')),
      matchesGoldenFile('provider-selection-$phase-390x844-light.png'),
    );
  });
}
