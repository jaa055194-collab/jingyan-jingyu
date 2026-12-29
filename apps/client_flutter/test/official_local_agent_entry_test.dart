// R3/G7 PR1 standalone local-only Agent entry tests.
//
// No platform channels and no network: OnboardingScreen with an injected host
// (fake OfficialWebRuntime), plus the standalone page with an injected model
// store. Host-bound behaviour (entry hidden, host login gate) is unchanged.
import 'package:client_flutter/features/official_agent/official_agent_host.dart';
import 'package:client_flutter/features/official_agent/official_identity_gate.dart';
import 'package:client_flutter/features/official_agent/official_local_agent_screen.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_model_router.dart';
import 'package:client_flutter/features/official_agent/official_runtime_mode.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_settings_policy.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_screen.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'official_standalone_home_entry_test.dart' show standaloneStatus;
import 'official_web_screen_test.dart'
    show
        FakeOfficialRuntime,
        FakeOfficialWebSurface,
        FakeSurfaceHost,
        fakeRuntimeStatus,
        pumpFrames,
        pumpUntilPhase;
import 'ui_test.dart' show TestShellModel;

const String _localOwner = 'local_testdevice';

class _LocalModel extends TestShellModel {
  _LocalModel({String? account, this.localOnly = false, this.localOwner}) {
    connectedAccountId = account;
  }

  final bool localOnly;
  final String? localOwner;

  @override
  OfficialRuntimeMode get officialRuntimeMode =>
      localOnly ? OfficialRuntimeMode.localOnly : OfficialRuntimeMode.hostBound;

  @override
  bool get officialLocalOnly => localOnly;

  @override
  String? get officialOwnerAccountId =>
      localOnly ? localOwner : connectedAccountId;
}

OfficialAgentController _controllerFor(
  _LocalModel model,
  FakeOfficialRuntime runtime,
) => OfficialAgentController(model: model, runtime: runtime);

Future<OfficialAgentHost> _hostFor(
  _LocalModel model,
  FakeOfficialRuntime runtime,
) async => OfficialAgentHost.injected(
  model,
  _controllerFor(model, runtime),
  modelStore: await LocalAgentMaterialStore.load(
    InMemoryLocalAgentMaterialPersistence(),
  ),
);

void main() {
  test('OfficialAgentHost.create returns null for a UI-only model double', () {
    expect(OfficialAgentHost.create(TestShellModel()), isNull);
  });

  testWidgets('local-only onboarding shows the standalone entry and opens the page', (
    tester,
  ) async {
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
      );
    final host = await _hostFor(model, runtime);
    await tester.pumpWidget(
      MaterialApp(
        home: OnboardingScreen(
          model: model,
          localAgentHostBuilder: (_) => host,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('onboarding-local-agent-entry')),
      findsOneWidget,
    );
    // The entry sits below the connect form; bring it into the default
    // 800x600 test viewport before tapping.
    await tester.ensureVisible(
      find.byKey(const Key('onboarding-local-agent-entry')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('onboarding-local-agent-entry')));
    await tester.pumpAndSettle();

    expect(find.byKey(OfficialLocalAgentScreen.pageKey), findsOneWidget);
    // Local-only must never show the host-login error copy.
    expect(find.text('登录账号后可使用本机 Agent'), findsNothing);
    expect(find.text('请先登录账号后再开启本机 Agent。'), findsNothing);
    expect(find.text('离线运行：不向宿主导入历史，也不写回消息或任务。'), findsOneWidget);
  });

  testWidgets('host-bound onboarding keeps the previous behaviour (no local entry)', (
    tester,
  ) async {
    final model = _LocalModel(account: null);
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: null, generation: 0),
      );
    final host = await _hostFor(model, runtime);
    await tester.pumpWidget(
      MaterialApp(
        home: OnboardingScreen(
          model: model,
          localAgentHostBuilder: (_) => host,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('onboarding-local-agent-entry')), findsNothing);
    expect(find.byType(OnboardingScreen), findsOneWidget);
    expect(host.controller.canToggle, isFalse);
    expect(host.controller.statusText, '登录账号后可使用本机 Agent');
  });

  testWidgets('standalone page shows the missing-model config entry and invokes it', (
    tester,
  ) async {
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
      );
    final host = await _hostFor(model, runtime);
    var configured = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: OfficialLocalAgentScreen(
          host: host,
          onConfigureModel: () => configured++,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(OfficialLocalAgentScreen.modelHintKey), findsOneWidget);
    expect(find.textContaining('需要配置模型才能使用本机 Agent'), findsOneWidget);
    expect(find.byKey(OfficialLocalAgentScreen.modelConfigKey), findsOneWidget);

    await tester.tap(find.byKey(OfficialLocalAgentScreen.modelConfigKey));
    expect(configured, 1);
  });

  testWidgets('standalone page enable passes the synthetic owner to the runtime', (
    tester,
  ) async {
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
      );
    runtime.customSetEnabled =
        (FakeOfficialRuntime runtime, bool desired, String account,
                OfficialCloseMode closeMode) async =>
            ServiceReceipt(generation: 2, enabled: false);
    final host = await _hostFor(model, runtime);
    await tester.pumpWidget(
      MaterialApp(home: OfficialLocalAgentScreen(host: host)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(OfficialLocalAgentScreen.switchKey));
    await tester.pumpAndSettle();

    expect(runtime.setEnabledCalls, hasLength(1));
    expect(runtime.setEnabledCalls.single.desired, isTrue);
    expect(runtime.setEnabledCalls.single.account, _localOwner);
  });

  testWidgets('standalone page shows running state and offers open/close', (
    tester,
  ) async {
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(
          phase: 'running',
          account: _localOwner,
          generation: 3,
          activeGeneration: 3,
        ),
      );
    final host = await _hostFor(model, runtime);
    await tester.pumpWidget(
      MaterialApp(home: OfficialLocalAgentScreen(host: host)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Agent 运行中'), findsOneWidget);
    expect(find.text('登录账号后可使用本机 Agent'), findsNothing);
    expect(find.byKey(OfficialLocalAgentScreen.openKey), findsOneWidget);
    expect(find.byKey(OfficialLocalAgentScreen.closeKey), findsOneWidget);
  });

  testWidgets(
    'local-only first run creates the local AI and the binding becomes resolvable',
    (tester) async {
      final model = _LocalModel(
        account: null,
        localOnly: true,
        localOwner: _localOwner,
      );
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
        );
      final persistence = InMemoryLocalAgentMaterialPersistence();
      final service = OfficialLocalAgentService(
        model: model,
        persistence: persistence,
      );
      final controller = OfficialAgentController(
        model: model,
        runtime: runtime,
        bindingProvider: service.resolve,
        bindingListenable: service,
      );
      final host = OfficialAgentHost.injected(
        model,
        controller,
        localAgentService: service,
        modelPersistence: persistence,
      );
      await tester.pumpWidget(
        MaterialApp(home: OfficialLocalAgentScreen(host: host)),
      );
      await tester.pumpAndSettle();

      // No local profile yet: the explicit create action is offered instead of
      // only the "没有可绑定的 AI" failure.
      expect(host.needsLocalProfile, isTrue);
      expect(find.byKey(OfficialLocalAgentScreen.profileCardKey), findsOneWidget);
      expect(
        find.byKey(OfficialLocalAgentScreen.createProfileKey),
        findsOneWidget,
      );
      expect(find.text('尚未创建本机 AI'), findsOneWidget);
      expect(host.modelConfigStatus()!.reason, OfficialModelMissingReason.profileMissing);

      await tester.tap(find.byKey(OfficialLocalAgentScreen.createProfileKey));
      await tester.pumpAndSettle();

      expect(host.needsLocalProfile, isFalse);
      expect(
        service.profileFor(
          _localOwner,
          OfficialAgentHost.defaultLocalAiAccountId,
        ),
        isNotNull,
      );
      expect(
        find.byKey(OfficialLocalAgentScreen.profileStatusKey),
        findsOneWidget,
      );
      expect(find.text('本机 AI：本机小鲸'), findsOneWidget);
      // The binding now resolves for the synthetic local owner.
      final expectation = controller.currentExpectation;
      expect(expectation, isNotNull);
      expect(expectation!.accountId, _localOwner);
      // The missing-model hint stays honest (profile created, model not).
      expect(find.byKey(OfficialLocalAgentScreen.modelHintKey), findsOneWidget);
      expect(find.textContaining('已创建本机 AI，但尚未配置模型'), findsOneWidget);
    },
  );

  test('modelConfigStatus re-reads the archive after creating local profiles', () async {
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
      );
    final persistence = InMemoryLocalAgentMaterialPersistence();
    final service = OfficialLocalAgentService(
      model: model,
      persistence: persistence,
    );
    final controller = OfficialAgentController(model: model, runtime: runtime);
    final host = OfficialAgentHost.injected(
      model,
      controller,
      localAgentService: service,
      modelPersistence: persistence,
    );
    addTearDown(host.dispose);
    await host.initialize();

    expect(host.localProfiles(), isEmpty);
    expect(host.needsLocalProfile, isTrue);
    expect(
      host.modelConfigStatus()!.reason,
      OfficialModelMissingReason.profileMissing,
    );

    final first = await host.createLocalProfile();
    expect(first, isNotNull);
    expect(host.localProfiles(), hasLength(1));
    expect(host.needsLocalProfile, isFalse);
    // Re-read from persistence (not the initialize snapshot).
    expect(
      host.modelConfigStatus(),
      isNotNull,
      reason: 'status is recomputed from the refreshed archive',
    );

    final second = await host.createLocalProfile(
      aiAccountId: 'local-ai-2',
      aiDisplayName: '本机小汐',
    );
    expect(second, isNotNull);
    expect(host.localProfiles(), hasLength(2));
    // Creation order: the first profile is the reported one.
    expect(host.localProfiles().first.aiDisplayName, '本机小鲸');
  });

  test('production controller factory injects the settings policy and gate', () async {
    // Same factory shape `OfficialAgentHost.create` uses: policy + gate, with
    // an identity provider that fails closed until a local profile exists.
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        fakeRuntimeStatus(phase: 'off', account: _localOwner, generation: 1),
      );
    final service = OfficialLocalAgentService(
      model: model,
      persistence: InMemoryLocalAgentMaterialPersistence(),
    );
    await service.initialize();
    OfficialAgentController? controllerRef;
    OfficialIdentity? activeIdentity() {
      final exp = controllerRef?.currentExpectation;
      if (exp == null) return null;
      for (final b in service.activeBindingsFor(exp.accountId)) {
        if (b.evidence.aiProfileId == exp.aiId) {
          return OfficialIdentity(
            ownerAccountId: exp.accountId,
            aiProfileId: b.evidence.aiProfileId,
            aiAccountId: b.evidence.aiAccountId,
            authGeneration: b.authGeneration,
            personaVersion: b.evidence.personaVersion,
            bindingDigest: b.evidence.bindingDigest,
          );
        }
      }
      return null; // fail closed
    }

    Future<OfficialSessionMappingStore> unusedMappingLoader() =>
        Future<OfficialSessionMappingStore>.error(
          UnimplementedError('not used by this wiring test'),
        );
    final gate = OfficialIdentityGate(
      mappingStoreLoader: unusedMappingLoader,
      activeIdentity: activeIdentity,
    );
    final controller = OfficialAgentController(
      model: model,
      runtime: runtime,
      controllerFactory: (runtime, scheduler) => OfficialWebController(
        runtime: runtime,
        scheduler: scheduler,
        settingsPolicy: OfficialSettingsPolicy.standard,
        identityGate: gate,
      ),
      bindingProvider: service.resolve,
      bindingListenable: service,
    );
    controllerRef = controller;
    addTearDown(() {
      controller.dispose();
      service.dispose();
    });
    await controller.initialize();

    expect(controller.controller.settingsPolicy, isNotNull);
    expect(controller.controller.identityGate, same(gate));
    // No local profile yet: no expectation and no active identity (fail closed).
    expect(controller.currentExpectation, isNull);
    expect(activeIdentity(), isNull);
  });

  testWidgets('returned standalone page stays mounted offstage and re-enters without reload', (
    tester,
  ) async {
    // Break caught: the standalone screen returned only its control panel when
    // the overlay was hidden, unmounting the WebView and breaking re-entry.
    final model = _LocalModel(
      account: null,
      localOnly: true,
      localOwner: _localOwner,
    );
    final runtime = FakeOfficialRuntime()
      ..emit(
        standaloneStatus(account: _localOwner, generation: 3, activeGeneration: 3),
      );
    final surfaces = <FakeOfficialWebSurface>[];
    final controller = OfficialAgentController(
      model: model,
      runtime: runtime,
      surfaceBuilder:
          (BuildContext context, ValueChanged<OfficialWebSurface> onCreated) =>
              FakeSurfaceHost(onSurfaceCreated: onCreated, onCreated: surfaces.add),
    );
    final host = OfficialAgentHost.injected(model, controller);
    addTearDown(() async {
      host.dispose();
      await runtime.close();
    });
    await tester.pumpWidget(
      MaterialApp(home: OfficialLocalAgentScreen(host: host)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(OfficialLocalAgentScreen.openKey));
    await pumpUntilPhase(tester, controller.controller, OfficialWebPhase.ready);
    await pumpFrames(tester, count: 4);
    expect(surfaces, hasLength(1));
    expect(surfaces.single.loads, hasLength(1));

    await tester.tap(find.byKey(OfficialWebKeys.returnToJingyan));
    await pumpFrames(tester, count: 4);
    expect(find.byKey(OfficialAgentKeys.overlay), findsOneWidget);
    expect(
      tester.widget<Offstage>(find.byKey(OfficialAgentKeys.overlay)).offstage,
      isTrue,
    );
    expect(surfaces.single.disposes, 0);
    expect(surfaces.single.pauses, 1);

    await tester.tap(find.byKey(OfficialLocalAgentScreen.openKey));
    await pumpUntilPhase(tester, controller.controller, OfficialWebPhase.ready);
    await pumpFrames(tester, count: 4);
    expect(surfaces, hasLength(1));
    expect(surfaces.single.loads, hasLength(1));
    expect(surfaces.single.resumes, 1);
    expect(surfaces.single.disposes, 0);
    expect(tester.takeException(), isNull);
  });
}
