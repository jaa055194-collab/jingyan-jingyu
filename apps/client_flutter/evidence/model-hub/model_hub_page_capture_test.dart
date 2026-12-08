import 'package:client_flutter/features/model_hub/model_hub_screen.dart';
import 'package:client_flutter/net/ai_config_write_api.dart';
import 'package:client_flutter/net/model_diagnostics_api.dart';
import 'package:client_flutter/net/owner_ai_direct_api.dart';
import 'package:client_flutter/net/owner_ai_readiness_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'capture_support.dart';

/// After-only visual evidence for the independent FR-57 model-access page.
///
/// This driver imports ModelHubScreen, so it intentionally runs only on the
/// After revision. The Settings entry (which must also run on Before) lives in
/// model_hub_entry_capture_test.dart.
class _CaptureWriter implements AiConfigWriter {
  _CaptureWriter(this.host);

  final CaptureHost host;
  final calls = <String>[];

  @override
  Future<ProviderConfigView> createProvider({
    required String name,
    required String baseUrl,
    required String apiKey,
    required Set<String> capabilities,
    bool enabled = true,
  }) => throw UnimplementedError('capture uses saved providers only');

  @override
  Future<ProviderConfigView> updateProvider(
    String providerId, {
    String? name,
    String? baseUrl,
    String? apiKey,
    Set<String>? capabilities,
    bool? enabled,
  }) => throw UnimplementedError('capture uses saved providers only');

  @override
  Future<void> initializePersona(
    String aiProfileId, {
    required Map<String, String> p0,
    required Map<String, String> p1,
    required Map<String, String> p2,
  }) => throw UnimplementedError('capture does not write personas');

  @override
  Future<void> editPersona(
    String aiProfileId, {
    required int expectedVersion,
    required String reason,
    required Map<String, String?> p0,
    required Map<String, String?> p1,
    required Map<String, String?> p2,
  }) => throw UnimplementedError('capture does not write personas');

  @override
  Future<void> setChatBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatBinding');
    host.setBinding('chat', providerId, model);
  }

  @override
  Future<void> setChatFastBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setChatFastBinding');
    host.setBinding('chatFast', providerId, model);
  }

  @override
  Future<void> setImageBinding(
    String aiProfileId, {
    required String providerId,
    required String model,
  }) async {
    calls.add('setImageBinding');
    host.setBinding('imageGen', providerId, model);
  }

  @override
  Future<void> configureBudget(
    String aiProfileId, {
    required int dailyTokens,
    required Map<String, int> layerLimits,
    required Map<String, int> capabilityLimits,
    required int offsetMinutes,
  }) => throw UnimplementedError('capture does not write budgets');
}

Future<GlobalKey> _pumpHub(
  WidgetTester tester, {
  required CaptureHost host,
  required _CaptureWriter writer,
  ModelHubTab initialTab = ModelHubTab.overview,
  Future<DiagnosticsRead<List<ProviderConfigView>>> Function()? readProviders,
}) async {
  final shell = CaptureShell();
  addTearDown(shell.dispose);
  final boundary = GlobalKey();
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: MaterialApp(
        theme: ThemeData.light(useMaterial3: true),
        debugShowCheckedModeBanner: false,
        home: ModelHubScreen(
          session: (model: shell, isCurrent: () => !shell.locked),
          ownedAiAccountIds: const [captureAiAccountId],
          writer: writer,
          resolveIdentity: (account) => OwnerAiDirectApi(host)
              .registerOrResolve(
                account,
                expectedOwnerAccountId: captureOwnerId,
                retryAuthentication: false,
              ),
          readBindings: OwnerAiReadinessApi(host).readBindings,
          readProviders:
              readProviders ??
              () async => DiagnosticsRead.loaded(captureProviders),
          initialTab: initialTab,
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return boundary;
}

Future<void> _capture(
  WidgetTester tester,
  GlobalKey boundary,
  String name,
) async {
  await tester.pumpAndSettle();
  expect(tester.takeException(), isNull);
  await expectLater(find.byKey(boundary), matchesGoldenFile(name));
}

void main() {
  setUpAll(loadCaptureFonts);

  Future<void> configureView(WidgetTester tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  testWidgets('overview with provider cards and binding summary', (
    tester,
  ) async {
    expect(captureStage, 'after');
    await configureView(tester);
    final host = CaptureHost();
    addTearDown(host.close);
    final writer = _CaptureWriter(host);
    final boundary = await _pumpHub(tester, host: host, writer: writer);

    expect(find.text('鲸云对话'), findsOneWidget);
    expect(find.text('jingyu-chat-pro'), findsOneWidget);
    await _capture(tester, boundary, 'model-hub-overview-after.png');

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey<String>('model-hub-provider-provider-image')),
      300,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.text('鲸云生图'), findsOneWidget);
    await _capture(tester, boundary, 'model-hub-overview-providers-after.png');
  });

  testWidgets('chatFast save receipt', (tester) async {
    expect(captureStage, 'after');
    await configureView(tester);
    final host = CaptureHost();
    addTearDown(host.close);
    final writer = _CaptureWriter(host);
    final boundary = await _pumpHub(
      tester,
      host: host,
      writer: writer,
      initialTab: ModelHubTab.text,
    );

    await tester.tap(find.byKey(const Key('text-capability-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('chatFast').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('text-binding-provider-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('鲸云极速 · provider-fast').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('text-binding-model')),
      'jingyu-fast-mini-2',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('text-binding-save')));
    await tester.pumpAndSettle();

    expect(writer.calls, ['setChatFastBinding']);
    expect(find.textContaining('chatFast 绑定已保存；已重新读取'), findsOneWidget);
    await _capture(tester, boundary, 'model-hub-text-chatfast-saved-after.png');
  });

  testWidgets('imageGen save receipt', (tester) async {
    expect(captureStage, 'after');
    await configureView(tester);
    final host = CaptureHost();
    addTearDown(host.close);
    final writer = _CaptureWriter(host);
    final boundary = await _pumpHub(
      tester,
      host: host,
      writer: writer,
      initialTab: ModelHubTab.imageGen,
    );

    await tester.tap(find.byKey(const Key('image-binding-provider-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('鲸云生图 · provider-image').last);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('image-binding-model')),
      'jingyu-image-v2-pro',
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('image-binding-save')));
    await tester.pumpAndSettle();

    expect(writer.calls, ['setImageBinding']);
    expect(find.textContaining('imageGen 绑定已保存；已重新读取'), findsOneWidget);
    await _capture(tester, boundary, 'model-hub-image-saved-after.png');
  });

  testWidgets('provider read failure and explicit retry', (tester) async {
    expect(captureStage, 'after');
    await configureView(tester);
    final host = CaptureHost();
    addTearDown(host.close);
    final writer = _CaptureWriter(host);
    var attempts = 0;
    final boundary = await _pumpHub(
      tester,
      host: host,
      writer: writer,
      readProviders: () async {
        attempts++;
        if (attempts == 1) {
          return const DiagnosticsRead<List<ProviderConfigView>>.unavailable();
        }
        return DiagnosticsRead.loaded(captureProviders);
      },
    );

    expect(find.text('提供商列表未能读取，请稍后重试。'), findsOneWidget);
    await tester.ensureVisible(
      find.byKey(const Key('model-hub-provider-status')),
    );
    await tester.pumpAndSettle();
    await _capture(tester, boundary, 'model-hub-read-error-after.png');

    await tester.tap(find.byKey(const Key('model-hub-providers-refresh')));
    await tester.pumpAndSettle();
    expect(attempts, 2);
    expect(find.text('鲸云对话'), findsOneWidget);
    await _capture(tester, boundary, 'model-hub-read-recovered-after.png');
  });
}
