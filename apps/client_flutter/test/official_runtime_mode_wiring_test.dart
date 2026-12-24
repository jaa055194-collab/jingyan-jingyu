// R3/G7 PR1 runtime/shell effective-owner wiring tests.
//
// Pure unit tests (no platform channels, no network, no real widgets):
//  * OfficialRuntimeModeStore resolves host-bound vs local-only and keeps a
//    stable synthetic `local_<hex>` owner;
//  * ShellViewModel defaults keep every legacy double host-bound and byte-
//    identical; a local-only model exposes the synthetic owner;
//  * OfficialAgentController accepts the synthetic local owner only in
//    local-only mode (host-bound without an account stays disabled, with the
//    exact pre-G7 copy);
//  * OfficialLocalAgentService resolves a local archive binding for the
//    synthetic owner in local-only mode, refuses a host owner there, and keeps
//    the host-bound selection path working.
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_local_material.dart';
import 'package:client_flutter/features/official_agent/official_local_provider.dart';
import 'package:client_flutter/features/official_agent/official_runtime_mode.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_entry.dart';
import 'package:client_flutter/features/official_agent/official_web_models.dart';
import 'package:jingyu_core/r3_contracts.dart';
import 'package:flutter_test/flutter_test.dart';

import 'official_web_screen_test.dart' show FakeOfficialRuntime, fakeRuntimeStatus;
import 'ui_test.dart' show TestShellModel;

class _WiringModel extends TestShellModel {
  _WiringModel({String? account, this.localOnly = false, this.localOwner}) {
    connectedAccountId = account;
  }

  final bool localOnly;
  final String? localOwner;
  List<ShellOwnedAi> aiAccounts = const <ShellOwnedAi>[];

  @override
  List<ShellOwnedAi> get ownAiAccounts => aiAccounts;

  @override
  OfficialRuntimeMode get officialRuntimeMode =>
      localOnly ? OfficialRuntimeMode.localOnly : OfficialRuntimeMode.hostBound;

  @override
  bool get officialLocalOnly => localOnly;

  @override
  String? get officialOwnerAccountId =>
      localOnly ? localOwner : connectedAccountId;
}

OfficialUiExpectation _expectationFor(OfficialAgentBindingInput input) {
  final status = input.runtimeStatus;
  return OfficialUiExpectation(
    accountId: input.accountId,
    aiId: 'profile-local',
    aiName: '本机 AI',
    authGeneration: 1,
    runtimeGeneration: status != null && status.account == input.accountId
        ? status.activeGeneration
        : null,
  );
}

void main() {
  const String localOwner = 'local_testdevice';

  group('OfficialRuntimeModeStore resolution (wiring assumptions)', () {
    test('no account / no host config resolves local-only and keeps owner', () async {
      final persistence = InMemoryOfficialRuntimeModePersistence();
      final store = await OfficialRuntimeModeStore.load(
        persistence,
        nowMs: () => 1000,
        newLocalOwnerId: () => localOwner,
      );
      final state = await store.resolve(
        signedInAccountId: null,
        hostConfigured: false,
        hostId: null,
      );
      expect(state.mode, OfficialRuntimeMode.localOnly);
      expect(state.reason, OfficialRuntimeModeReason.noAccount);
      expect(state.localOwnerAccountId, localOwner);
      expect(store.isLocalOnly, isTrue);
      expect(store.localOwnerAccountId, localOwner);

      // The synthetic owner survives a restart (same persisted section).
      final reloaded = await OfficialRuntimeModeStore.load(
        persistence,
        nowMs: () => 2000,
        newLocalOwnerId: () => 'local_other',
      );
      expect(reloaded.localOwnerAccountId, localOwner);
      expect(reloaded.isLocalOnly, isTrue);
      final again = await reloaded.resolve(
        signedInAccountId: null,
        hostConfigured: false,
        hostId: null,
      );
      expect(again.localOwnerAccountId, localOwner);
    });

    test('signed-in account without host config stays local-only (noHostConfig)', () async {
      final store = await OfficialRuntimeModeStore.load(
        InMemoryOfficialRuntimeModePersistence(),
        newLocalOwnerId: () => localOwner,
      );
      final state = await store.resolve(
        signedInAccountId: 'acct-1',
        hostConfigured: false,
        hostId: null,
      );
      expect(state.mode, OfficialRuntimeMode.localOnly);
      expect(state.reason, OfficialRuntimeModeReason.noHostConfig);
      expect(state.localOwnerAccountId, localOwner);
      expect(store.hostOwnerAccountId, isNull);
    });

    test('account + host config resolves host-bound with a new binding generation', () async {
      final store = await OfficialRuntimeModeStore.load(
        InMemoryOfficialRuntimeModePersistence(),
        nowMs: () => 1000,
        newLocalOwnerId: () => localOwner,
      );
      final state = await store.resolve(
        signedInAccountId: 'acct-1',
        hostConfigured: true,
        hostId: 'https://host.example',
      );
      expect(state.mode, OfficialRuntimeMode.hostBound);
      expect(state.reason, isNull);
      expect(state.localOwnerAccountId, isNull);
      expect(state.hostBinding?.ownerAccountId, 'acct-1');
      expect(state.hostBinding?.hostId, 'https://host.example');
      expect(state.hostBinding?.generation, 1);
    });

    test('userLocalOnly is sticky until bindHost; clearHostBinding returns to local-only', () async {
      final store = await OfficialRuntimeModeStore.load(
        InMemoryOfficialRuntimeModePersistence(),
        nowMs: () => 1000,
        newLocalOwnerId: () => localOwner,
      );
      await store.resolve(
        signedInAccountId: 'acct-1',
        hostConfigured: true,
        hostId: 'https://host.example',
      );
      final chosen = await store.chooseLocalOnly(nowMs: 2000);
      expect(chosen.reason, OfficialRuntimeModeReason.userLocalOnly);
      expect(chosen.localOwnerAccountId, localOwner);

      // A signed-in account + host config never overrides the user preference.
      final stillLocal = await store.resolve(
        signedInAccountId: 'acct-1',
        hostConfigured: true,
        hostId: 'https://host.example',
      );
      expect(stillLocal.mode, OfficialRuntimeMode.localOnly);
      expect(stillLocal.reason, OfficialRuntimeModeReason.userLocalOnly);

      final bound = await store.bindHost(
        ownerAccountId: 'acct-1',
        hostId: 'https://host.example',
        nowMs: 3000,
      );
      expect(bound.mode, OfficialRuntimeMode.hostBound);
      expect(bound.hostBinding?.generation, 2);

      final cleared = await store.clearHostBinding(
        reason: OfficialRuntimeModeReason.noAccount,
        nowMs: 4000,
      );
      expect(cleared.mode, OfficialRuntimeMode.localOnly);
      expect(cleared.reason, OfficialRuntimeModeReason.noAccount);
      expect(cleared.localOwnerAccountId, localOwner);
      expect(cleared.hostBinding, isNull);
    });
  });

  group('ShellViewModel effective-owner defaults', () {
    test('legacy doubles stay host-bound with the signed-in account', () {
      final model = TestShellModel()..connectedAccountId = 'acct-1';
      expect(model.officialRuntimeMode, OfficialRuntimeMode.hostBound);
      expect(model.officialLocalOnly, isFalse);
      expect(model.officialOwnerAccountId, 'acct-1');
    });

    test('signed-out legacy double stays host-bound (no synthetic owner)', () {
      final model = TestShellModel()..connectedAccountId = null;
      expect(model.officialRuntimeMode, OfficialRuntimeMode.hostBound);
      expect(model.officialLocalOnly, isFalse);
      expect(model.officialOwnerAccountId, isNull);
    });
  });

  group('OfficialAgentController local-only wiring', () {
    test('local-only accepts the synthetic owner; host-bound gate is unchanged', () async {
      // Local-only: no signed-in account, synthetic owner active.
      final local = _WiringModel(
        account: null,
        localOnly: true,
        localOwner: localOwner,
      );
      final localRuntime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(phase: 'off', account: localOwner, generation: 2),
        );
      final localEntry = OfficialAgentController(
        model: local,
        runtime: localRuntime,
        bindingProvider: _expectationFor,
      );
      addTearDown(localEntry.dispose);
      await localEntry.initialize();

      expect(localEntry.canToggle, isTrue);
      expect(localEntry.statusText, '未开启');
      expect(localEntry.enabled, isFalse);
      expect(localEntry.currentExpectation?.accountId, localOwner);

      // The enable request carries the synthetic owner to the native runtime
      // port; a receipt that is not enabled never auto-opens the page.
      localRuntime.customSetEnabled =
          (FakeOfficialRuntime runtime, bool desired, String account,
                  OfficialCloseMode closeMode) async =>
              ServiceReceipt(generation: 3, enabled: false);
      await localEntry.setEnabled(true);
      expect(localRuntime.setEnabledCalls, hasLength(1));
      expect(localRuntime.setEnabledCalls.single.desired, isTrue);
      expect(localRuntime.setEnabledCalls.single.account, localOwner);
      expect(localEntry.enabled, isFalse);

      // Host-bound without an account: exact pre-G7 gate and copy.
      final hostless = _WiringModel(account: null);
      final hostlessRuntime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(phase: 'off', account: null, generation: 0),
        );
      final hostlessEntry = OfficialAgentController(
        model: hostless,
        runtime: hostlessRuntime,
        bindingProvider: _expectationFor,
      );
      addTearDown(hostlessEntry.dispose);
      await hostlessEntry.initialize();
      expect(hostlessEntry.canToggle, isFalse);
      expect(hostlessEntry.statusText, '登录账号后可使用本机 Agent');
      expect(hostlessEntry.currentExpectation, isNull);
      await hostlessEntry.setEnabled(true);
      expect(hostlessRuntime.setEnabledCalls, isEmpty);
      expect(hostlessEntry.errorMessage, '请先登录账号后再开启本机 Agent。');
    });

    test('local-only running status resolves the expectation with runtime generation', () async {
      final local = _WiringModel(
        account: null,
        localOnly: true,
        localOwner: localOwner,
      );
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(
            phase: 'running',
            account: localOwner,
            generation: 7,
            activeGeneration: 7,
          ),
        );
      final entry = OfficialAgentController(
        model: local,
        runtime: runtime,
        bindingProvider: _expectationFor,
      );
      addTearDown(entry.dispose);
      await entry.initialize();

      expect(entry.running, isTrue);
      expect(entry.enabled, isTrue);
      expect(entry.openLabel, '打开官方界面');
      final expectation = entry.currentExpectation;
      expect(expectation, isNotNull);
      expect(expectation!.accountId, localOwner);
      expect(expectation.runtimeGeneration, 7);
    });

    test('signed-in host-bound entry still uses the signed-in account', () async {
      final model = _WiringModel(account: 'acct-1')
        ..aiAccounts = const <ShellOwnedAi>[
          ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ];
      final runtime = FakeOfficialRuntime()
        ..emit(
          fakeRuntimeStatus(phase: 'off', account: 'acct-1', generation: 1),
        );
      final entry = OfficialAgentController(
        model: model,
        runtime: runtime,
        bindingProvider: _expectationFor,
      );
      addTearDown(entry.dispose);
      await entry.initialize();

      expect(entry.canToggle, isTrue);
      expect(entry.currentExpectation?.accountId, 'acct-1');
    });
  });

  group('OfficialLocalAgentService effective-owner wiring', () {
    test('local-only resolves the local archive for the synthetic owner only', () async {
      final model = _WiringModel(
        account: null,
        localOnly: true,
        localOwner: localOwner,
      );
      final service = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
      );
      addTearDown(service.dispose);
      await service.initialize();
      final profile = await service.upsertLocalProfile(
        ownerAccountId: localOwner,
        aiAccountId: 'ai-local-1',
        aiDisplayName: '本机 AI',
        persona: LocalPersonaSnapshot.fromText(version: 1, text: '本机人格'),
      );
      expect(profile, isNotNull);
      expect(service.connectedOwnerAccountId, localOwner);

      final status = fakeRuntimeStatus(
        phase: 'running',
        account: localOwner,
        generation: 4,
      );
      final expectation = service.resolve(
        OfficialAgentBindingInput(
          model: model,
          accountId: localOwner,
          runtimeStatus: status,
          sessionId: null,
        ),
      );
      expect(expectation, isNotNull);
      expect(expectation!.accountId, localOwner);
      expect(expectation.aiId, profile!.aiProfileId);
      expect(expectation.runtimeGeneration, 4);

      // A host account can never resolve against a local-only model.
      expect(
        service.resolve(
          OfficialAgentBindingInput(
            model: model,
            accountId: 'acct-1',
            runtimeStatus: status,
            sessionId: null,
          ),
        ),
        isNull,
      );
    });

    test('host-bound resolution still requires and uses the host own-AI list', () async {
      final model = _WiringModel(account: 'acct-1')
        ..aiAccounts = const <ShellOwnedAi>[
          ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
        ];
      final service = OfficialLocalAgentService(
        model: model,
        persistence: InMemoryLocalAgentMaterialPersistence(),
      );
      addTearDown(service.dispose);
      await service.initialize();
      final profile = await service.upsertLocalProfile(
        ownerAccountId: 'acct-1',
        aiAccountId: 'ai-1',
        aiDisplayName: '小鲸',
        persona: LocalPersonaSnapshot.fromText(version: 1, text: '小鲸人格'),
      );
      expect(profile, isNotNull);
      expect(service.connectedOwnerAccountId, 'acct-1');

      final status = fakeRuntimeStatus(
        phase: 'running',
        account: 'acct-1',
        generation: 2,
      );
      final expectation = service.resolve(
        OfficialAgentBindingInput(
          model: model,
          accountId: 'acct-1',
          runtimeStatus: status,
          sessionId: null,
        ),
      );
      expect(expectation, isNotNull);
      expect(expectation!.accountId, 'acct-1');
      expect(expectation.aiId, profile!.aiProfileId);
      expect(expectation.runtimeGeneration, 2);

      // A different host owner cannot resolve.
      expect(
        service.resolve(
          OfficialAgentBindingInput(
            model: model,
            accountId: 'acct-2',
            runtimeStatus: status,
            sessionId: null,
          ),
        ),
        isNull,
      );
    });
  });
}
