/// R3/G7 PR1: shared construction of the official-agent host.
///
/// The shell (`shell_app`) and the standalone local-only page
/// (`official_local_agent_screen.dart`) must build the official controller the
/// same way, so this factory mirrors the existing shell wiring instead of
/// inventing a second one. `shell_app` can be pointed at [OfficialAgentHost.create]
/// without changing any host-bound behaviour.
///
/// Local-only: the history source performs zero host reads, the preparer builds
/// an empty seed and the write-back coordinator refuses every write-back; the
/// binding owner is `model.officialOwnerAccountId` (the synthetic local owner).
library;

import 'package:flutter/foundation.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import 'official_agent_material_sync.dart';
import 'official_history_source.dart';
import 'official_identity_gate.dart';
import 'official_local_material.dart';
import 'official_local_provider.dart';
import 'official_model_router.dart';
import 'official_session_mapping.dart';
import 'official_session_preparer.dart';
import 'official_session_sync.dart';
import 'official_settings_policy.dart';
import 'official_turn_writeback_coordinator.dart';
import 'official_turn_writeback_store.dart';
import 'official_web_controller.dart';
import 'official_web_entry.dart';

/// Owns the official-agent controller and the pieces the shell also disposes.
final class OfficialAgentHost {
  OfficialAgentHost._(
    this.model,
    this.controller,
    this.localAgentService,
    this.sessionCoordinator,
    this.writebackCoordinator,
    this._modelStore,
    this._persistence,
  );

  /// Default local AI identity created by the first-run local-only onboarding.
  static const String defaultLocalAiAccountId = 'local-ai-1';
  static const String defaultLocalAiDisplayName = '本机小鲸';
  static const String defaultLocalPersonaText =
      '你是在本机运行的 AI 助手「本机小鲸」。你只在本机工作：不联网、不向宿主导入历史，也不写回任何消息或任务。请用简洁的中文回答，遇到不确定的事实直接说明不确定。';

  /// Production wiring, mirroring `shell_app`. Returns null when [model] is not
  /// the real client runtime (UI doubles never pretend to run), when the plugin
  /// controller is not ready, or when no official runtime adapter exists.
  static OfficialAgentHost? create(ShellViewModel model) {
    if (model is! ClientRuntime) return null;
    if (!model.pluginControllerReady) return null;
    final runtime = officialWebRuntimeFor(model);
    if (runtime == null) return null;
    final persistence = _localAgentPersistenceFor(model);
    final localService = OfficialLocalAgentService(
      model: model,
      persistence: persistence,
    );
    // Runtime binding delivery shares the G1 client: material goes only over
    // `jingyu/official_runtime` (bindAgentMaterial/revokeAgentBinding).
    final bindingSync = OfficialAgentBindingSync(
      service: localService,
      runtime: model.officialRuntime,
    );
    // R3/G7: in local-only mode the history source performs zero host reads and
    // returns the empty local snapshot; host-bound behaviour is unchanged.
    final historySource = RuntimeOfficialHistorySource(
      model,
      isLocalOnly: () => model.officialLocalOnly,
    );
    final sessionDriver = model.officialRuntime.sessionDriver;
    // Both coordinators share ONE memoized mapping-store loader so a write-back
    // checkpoint is immediately visible to the next prepare/reuse decision.
    Future<OfficialSessionMappingStore>? mappingStoreFuture;
    Future<OfficialSessionMappingStore> loadMappingStore() =>
        mappingStoreFuture ??= OfficialSessionMappingStore.load(
          ClientPersistenceOfficialSessionMappingPersistence(
            model.shell.persistence,
          ),
        );
    Future<OfficialTurnWritebackStore>? writebackStoreFuture;
    Future<OfficialTurnWritebackStore> loadWritebackStore() =>
        writebackStoreFuture ??= OfficialTurnWritebackStore.load(
          ClientPersistenceOfficialTurnWritebackPersistence(
            model.shell.persistence,
          ),
        );
    final turnWriteback = OfficialTurnWritebackCoordinator(
      localAgent: localService,
      turnDriver: model.officialRuntime.turnDriver,
      transport: HostOfficialTurnTransport(
        connectionProvider: () => model.connection,
      ),
      storeLoader: loadWritebackStore,
      mappingStoreLoader: loadMappingStore,
      // R3/G7: local-only refuses every write-back (no host message,
      // attachment, task or receipt); null/false keeps host-bound unchanged.
      isLocalOnly: () => model.officialLocalOnly,
    );
    late final OfficialSessionPreparer sessionPreparer;
    OfficialSessionCoordinator? coordinatorRef;
    sessionPreparer = OfficialSessionPreparer(
      historySource: historySource,
      driver: sessionDriver,
      // R3/G7: local-only builds an empty seed (zero history injection) and
      // never delegates write-back; host-bound behaviour is unchanged.
      isLocalOnly: () => model.officialLocalOnly,
      journalStore: ClientPersistenceOfficialSessionJournalStore(
        model.shell.persistence,
      ),
      turnWriteback: turnWriteback,
      onPublished: (receipt, seed, journal) async {
        final coordinator = coordinatorRef;
        if (coordinator != null) {
          await coordinator.onPublished(receipt, seed, journal);
        }
      },
    );
    coordinatorRef = OfficialSessionCoordinator(
      localAgent: localService,
      historySource: historySource,
      preparer: sessionPreparer,
      driver: sessionDriver,
      storeLoader: loadMappingStore,
      publishBinding: (expectation) async {
        final receipt = await bindingSync.publishForExpectation(expectation);
        return receipt?.accepted ?? false;
      },
      modelListenable: model,
    );
    // R3/G7: production wiring must inject the official settings allowlist and
    // the runtime identity/permission gate. The gate re-checks identity on
    // every operation. DSH exposes one virtual workspace inside its private
    // runtime, so file operations are limited to that root and never receive
    // an Android host path.
    // The gate is only consulted at runtime (never during construction), and a
    // not-yet-assigned controller fails closed instead of throwing.
    OfficialAgentController? agentControllerRef;
    OfficialIdentity? activeIdentity() {
      final exp = agentControllerRef?.currentExpectation;
      if (exp == null) return null;
      for (final b in localService.activeBindingsFor(exp.accountId)) {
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

    final gate = OfficialIdentityGate(
      mappingStoreLoader: loadMappingStore,
      activeIdentity: activeIdentity,
      approvedWorkspaceRoots: (_) => const <String>['/root/workspace'],
    );
    final controller = OfficialAgentController(
      model: model,
      runtime: runtime,
      controllerFactory:
          (OfficialWebRuntime runtime, OfficialWebScheduler? scheduler) =>
              OfficialWebController(
                runtime: runtime,
                scheduler: scheduler,
                settingsPolicy: OfficialSettingsPolicy.standard,
                identityGate: gate,
              ),
      bindingProvider: localService.resolve,
      bindingListenable: Listenable.merge(<Listenable>[
        localService,
        coordinatorRef,
      ]),
      bindingPublisher: (expectation, sessionId) async {
        final receipt = await bindingSync.publishForExpectation(expectation);
        return receipt?.accepted ?? false;
      },
      bindingRevoker: (next) => bindingSync.revokeIfChanged(next),
      sessionTargetProvider: coordinatorRef.currentTarget,
      sessionTargetResolver: coordinatorRef.resolveTarget,
      // R3/G5: enabling with unfinished work asks resume vs. a fresh generation.
      resumeAdvisor: OfficialResumeAdvisor(
        offer: () => model.agentTaskRecovery.gate.offer,
        present: () => model.agentTaskRecovery.gate.present(),
        accept: () => model.confirmAgentResume(),
        decline: () => model.declineAgentResume(),
      ),
    );
    agentControllerRef = controller;
    return OfficialAgentHost._(
      model,
      controller,
      localService,
      coordinatorRef,
      turnWriteback,
      null,
      persistence,
    );
  }

  /// Test / standalone-page seam: reuse an already-created controller, with an
  /// optional real [OfficialLocalAgentService] (local archive) and the
  /// persistence that backs it. No native runtime or coordinator is created.
  factory OfficialAgentHost.injected(
    ShellViewModel model,
    OfficialAgentController controller, {
    LocalAgentMaterialStore? modelStore,
    OfficialLocalAgentService? localAgentService,
    LocalAgentMaterialPersistence? modelPersistence,
  }) => OfficialAgentHost._(
    model,
    controller,
    localAgentService,
    null,
    null,
    modelStore,
    modelPersistence,
  );

  final ShellViewModel model;
  final OfficialAgentController controller;
  final OfficialLocalAgentService? localAgentService;
  final OfficialSessionCoordinator? sessionCoordinator;
  final OfficialTurnWritebackCoordinator? writebackCoordinator;
  LocalAgentMaterialStore? _modelStore;
  final LocalAgentMaterialPersistence? _persistence;

  /// Loads the local archive (and the model store used by [modelConfigStatus])
  /// and reads the official runtime status once.
  Future<void> initialize() async {
    await localAgentService?.initialize();
    if (_modelStore == null) {
      final persistence =
          _persistence ??
          (model is ClientRuntime
              ? _localAgentPersistenceFor(model as ClientRuntime)
              : null);
      if (persistence != null) {
        try {
          _modelStore = await LocalAgentMaterialStore.load(persistence);
        } catch (_) {
          // No model store: the configuration hint stays honest-absent.
          _modelStore = null;
        }
      }
    }
    await controller.initialize();
  }

  /// R3/G7: local profiles of the effective owner, in archive (creation) order.
  List<LocalAgentProfile> localProfiles() {
    final store = _modelStore;
    final owner = model.officialOwnerAccountId;
    if (store == null || owner == null || owner.isEmpty) return const [];
    return store.profilesFor(owner);
  }

  /// True when local-only still needs a first local AI profile.
  bool get needsLocalProfile =>
      model.officialLocalOnly &&
      localAgentService != null &&
      localProfiles().isEmpty;

  /// Re-reads the local archive from persistence so [modelConfigStatus] and
  /// [localProfiles] reflect profiles created/switched after initialize().
  Future<void> refreshModelStore() async {
    final persistence = _persistence;
    if (persistence == null) return;
    try {
      _modelStore = await LocalAgentMaterialStore.load(persistence);
    } catch (_) {
      // Keep the last known snapshot; never fabricate material.
    }
  }

  /// R3/G7: creates the first local AI profile for the effective owner without
  /// any host call. The local authorization is the explicit local decision
  /// ([LocalAgentAuthorization.local]); no host grant is ever invented and
  /// local-only still refuses every write-back. Returns null when no local
  /// material service is available or the profile could not be created.
  Future<LocalAgentProfile?> createLocalProfile({
    String aiAccountId = defaultLocalAiAccountId,
    String aiDisplayName = defaultLocalAiDisplayName,
    String personaText = defaultLocalPersonaText,
  }) async {
    final service = localAgentService;
    final owner = model.officialOwnerAccountId;
    if (service == null || owner == null || owner.isEmpty) return null;
    final LocalPersonaSnapshot persona;
    try {
      persona = LocalPersonaSnapshot.fromText(version: 1, text: personaText);
    } on FormatException {
      return null;
    }
    final profile = await service.upsertLocalProfile(
      ownerAccountId: owner,
      aiAccountId: aiAccountId,
      aiDisplayName: aiDisplayName,
      persona: persona,
      // Explicit local authorization; never a host grant.
      createLocalAuthorization: true,
    );
    if (profile == null) return null;
    // The archive writes are serialized in the background; flush before the
    // re-read so the refreshed store really contains the new profile.
    try {
      await service.flush();
    } catch (_) {
      // A failed write must not fabricate material; the re-read stays honest.
    }
    // Sync the local binding for exactly this profile (no host call) so the
    // model status and the switch see an active local binding immediately.
    try {
      service.captureRequest(
        requestId: 'g7-local-profile-create:$aiAccountId',
        aiAccountId: aiAccountId,
      );
    } catch (_) {
      // Binding sync is retried on the next resolve; nothing is fabricated.
    }
    await refreshModelStore();
    return profile;
  }

  /// R3/G7: structured missing-model status for the effective owner, or null
  /// when no model store is available. `requiresConfig` means the UI should
  /// show the configuration entry (never a fabricated success). With several
  /// local profiles the first (creation order) one is reported.
  OfficialModelConfigStatus? modelConfigStatus() {
    final store = _modelStore;
    if (store == null) return null;
    final owner = model.officialOwnerAccountId;
    if (owner == null || owner.isEmpty) return null;
    final profiles = store.profilesFor(owner);
    final aiAccountId = profiles.isEmpty
        ? defaultLocalAiAccountId
        : profiles.first.aiAccountId;
    return OfficialModelRouter(store: store)
        .configStatus(ownerAccountId: owner, aiAccountId: aiAccountId);
  }

  void dispose() {
    controller.dispose();
    localAgentService?.dispose();
    sessionCoordinator?.dispose();
    writebackCoordinator?.dispose();
  }

  static LocalAgentMaterialPersistence _localAgentPersistenceFor(
    ClientRuntime runtime,
  ) {
    try {
      return ClientPersistenceLocalAgentMaterialPersistence(
        runtime.shell.persistence,
      );
    } catch (_) {
      return InMemoryLocalAgentMaterialPersistence();
    }
  }
}
