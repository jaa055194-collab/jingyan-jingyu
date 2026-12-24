// Public constructor parameter names stay public while the backing fields are
// private; each field is captured once at construction.
// ignore_for_file: prefer_initializing_formals

/// R3/G3c official model router: selects the authorized model route (on-device
/// llama or BYOK direct online), enforces G3a authorization/model/runtime
/// generations and routes each single model turn to the matching backend.
///
/// Pure Dart orchestration around injected ports:
/// * [LocalAgentMaterialStore] — G3a profile/authorization/binding ledger.
/// * [OfficialModelCredentialResolver] — resolves a controlled BYOK
///   `credentialRef` into an in-memory endpoint+key (never persisted here).
/// * [OfficialLocalModelBackend] — on-device llama backend (PR2 wires the
///   native streaming/template/tool implementation).
/// * [OfficialModelOnlinePort] — single-turn BYOK direct online port
///   (`AgentModelOnlineAdapter` in `net/agent_model_online.dart`).
///
/// Failure policy: no automatic retry and no silent backend/provider fallback.
/// Selecting local never sends a request online; a failed local turn reports
/// an explicit failure (`local_model_unavailable`, `tool_calls_unsupported`, …)
/// so the UI can ask the user to choose another authorized model or switch to
/// plain text. Selecting BYOK never uses the local model.
library;

import 'dart:async';

import 'package:jingyu_core/agent_model.dart';

import 'official_local_material.dart';
import 'official_model_binding.dart';
import 'official_model_driver.dart';
import 'official_model_online_port.dart';
import 'official_model_ports.dart';

export 'official_model_ports.dart'
    show
        OfficialLocalModelBackend,
        OfficialModelOnlinePort,
        UnavailableOfficialLocalModelBackend;

final RegExp _requestIdPattern = RegExp(r'^[A-Za-z0-9_.:-]{1,128}$');

final class _ActiveTurn {
  _ActiveTurn({
    required this.requestId,
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.authGeneration,
    required this.modelRevision,
    required this.runtimeGeneration,
    required this.backend,
    required this.controller,
  });

  final String requestId;
  final String ownerAccountId;
  final String aiAccountId;
  final int authGeneration;
  final int modelRevision;
  final int runtimeGeneration;
  final AgentModelBackend backend;
  final StreamController<AgentModelEvent> controller;
  StreamSubscription<AgentModelEvent>? subscription;
  bool terminal = false;
  bool cancelled = false;
}

/// Why the router cannot run a model turn yet (missing model/profile/config).
///
/// R3/G7: missing model configuration must show an explicit configuration
/// entry instead of crashing or faking a successful turn. [configStatus]
/// returns this typed reason together with [OfficialModelConfigAction].
enum OfficialModelMissingReason {
  profileMissing('profile_missing'),
  noAuthorization('no_authorization'),
  noModelSelected('no_model_selected'),
  modelNotAuthorized('model_not_authorized'),
  bindingInactive('binding_inactive'),
  revoked('revoked'),
  modelUnsupported('model_unsupported');

  const OfficialModelMissingReason(this.wire);
  final String wire;
}

/// Typed configuration entry the UI should offer for a missing model state.
enum OfficialModelConfigAction {
  /// Open the model center to configure or import a model (local model /
  /// BYOK credential / authorization). Shown as the 「配置/导入模型」 entry.
  configureModel('configure_model'),

  /// Select one of the models already authorized for this AI.
  selectModel('select_model'),

  /// Re-establish the revoked/inactive authorization binding, then choose a
  /// model again.
  reauthorize('reauthorize'),

  /// Nothing is missing.
  none('none');

  const OfficialModelConfigAction(this.wire);
  final String wire;

  bool get requiresConfig => this != OfficialModelConfigAction.none;
}

/// Structured missing-model status for one `(owner, AI)` pair.
///
/// A ready binding has [ready] true, [reason] null and [action] `none`. A
/// missing profile/model returns an explicit [reason] plus a configuration
/// [action]; it never claims success. The router's `complete` stream keeps its
/// existing explicit failure codes (`binding_missing`, `no_model_selected`,
/// `no_authorization`, `model_not_authorized`, `revoked`, …); callers should
/// call [OfficialModelRouter.configStatus] when one of those arrives to show
/// the configuration entry.
final class OfficialModelConfigStatus {
  const OfficialModelConfigStatus({
    required this.ready,
    this.reason,
    required this.action,
    this.modelId,
    this.providerId,
    this.backend,
  }) : assert(ready == (action == OfficialModelConfigAction.none)),
       assert(ready == (reason == null));

  final bool ready;

  /// Missing reason; null when ready.
  final OfficialModelMissingReason? reason;

  /// Typed configuration entry; [OfficialModelConfigAction.none] when ready.
  final OfficialModelConfigAction action;

  /// Selected/requested model id when known (for the model-center entry).
  final String? modelId;
  final String? providerId;
  final AgentModelBackend? backend;

  bool get missing => !ready;

  /// True when the caller should show a configuration entry.
  bool get requiresConfig => action.requiresConfig;

  String get code => ready ? 'ready' : reason!.wire;

  Map<String, Object?> toJson() => <String, Object?>{
    'ready': ready,
    'code': code,
    if (reason != null) 'reason': reason!.wire,
    'action': action.wire,
    if (modelId != null) 'modelId': modelId,
    if (providerId != null) 'providerId': providerId,
    if (backend != null) 'backend': backend!.wire,
  };
}

/// Concrete [OfficialModelDriver] for the public layer.
final class OfficialModelRouter implements OfficialModelDriver {
  OfficialModelRouter({
    required LocalAgentMaterialStore store,
    OfficialModelCredentialResolver credentials =
        const UnavailableOfficialModelCredentialResolver(),
    OfficialLocalModelBackend localBackend =
        const UnavailableOfficialLocalModelBackend(),
    OfficialModelOnlinePort? online,
    int runtimeGeneration = 0,
    DateTime Function()? now,
  }) : _store = store,
       _credentials = credentials,
       _localBackend = localBackend,
       _online = online ?? OfficialModelOnlineAdapter(),
       _runtimeGeneration = runtimeGeneration,
       _now = now ?? DateTime.now;

  final LocalAgentMaterialStore _store;
  final OfficialModelCredentialResolver _credentials;
  final OfficialLocalModelBackend _localBackend;
  final OfficialModelOnlinePort _online;
  final DateTime Function() _now;

  int _runtimeGeneration;
  bool _closed = false;
  final Map<String, _ActiveTurn> _active = <String, _ActiveTurn>{};

  int _nowMs() => _now().toUtc().millisecondsSinceEpoch;

  /// Current G1 runtime generation used to fence stale turns.
  int get runtimeGeneration => _runtimeGeneration;

  /// Updates the G1 runtime generation. When it changes, every in-flight turn
  /// is cancelled and terminates with `stale_runtime_generation`.
  void setRuntimeGeneration(int generation) {
    if (generation < 0) {
      throw const FormatException('invalid runtime generation');
    }
    if (generation == _runtimeGeneration) return;
    _runtimeGeneration = generation;
    for (final turn in _active.values.toList(growable: false)) {
      _terminate(
        turn,
        const AgentModelFailed(
          AgentModelFailure.staleRuntimeGeneration,
          code: 'runtime_generation_stale',
        ),
      );
    }
  }

  // ------------------------------------------------------------- model config

  /// Structured missing-model / configuration status for one `(owner, AI)`
  /// pair. Read-only: never touches credentials, backends, the network or the
  /// binding ledger.
  ///
  /// * no local profile or no model binding -> `profile_missing` +
  ///   [OfficialModelConfigAction.configureModel] (配置/导入模型 entry);
  /// * no authorized model scope -> `no_authorization` + `configureModel`;
  /// * authorized scope but nothing selected / selected model not authorized /
  ///   unsupported model -> `selectModel` (within the authorized list only);
  /// * inactive/revoked binding -> `reauthorize`;
  /// * ready -> `ready`, action `none`, selected model/provider/backend.
  ///
  /// [requestedModelId] (optional) is echoed as [OfficialModelConfigStatus.modelId]
  /// when no route is selected yet, so the model center can list the missing
  /// model the caller tried to use.
  OfficialModelConfigStatus configStatus({
    required String ownerAccountId,
    required String aiAccountId,
    String? requestedModelId,
  }) {
    final requested =
        requestedModelId == null || requestedModelId.trim().isEmpty
        ? null
        : requestedModelId.trim();
    final profile = _store.profile(ownerAccountId, aiAccountId);
    if (profile == null) {
      return OfficialModelConfigStatus(
        ready: false,
        reason: OfficialModelMissingReason.profileMissing,
        action: OfficialModelConfigAction.configureModel,
        modelId: requested,
      );
    }
    final binding = bindingFor(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    if (binding == null) {
      return OfficialModelConfigStatus(
        ready: false,
        reason: OfficialModelMissingReason.profileMissing,
        action: OfficialModelConfigAction.configureModel,
        modelId: requested,
      );
    }
    final route = binding.route;
    if (binding.isReady) {
      return OfficialModelConfigStatus(
        ready: true,
        action: OfficialModelConfigAction.none,
        modelId: route?.modelId,
        providerId: route?.providerId,
        backend: route?.backend,
      );
    }
    final reason = switch (binding.reason) {
      OfficialModelBindingReason.noAuthorization =>
        OfficialModelMissingReason.noAuthorization,
      OfficialModelBindingReason.noModelSelected =>
        OfficialModelMissingReason.noModelSelected,
      OfficialModelBindingReason.modelNotAuthorized =>
        OfficialModelMissingReason.modelNotAuthorized,
      OfficialModelBindingReason.modelUnsupported =>
        OfficialModelMissingReason.modelUnsupported,
      OfficialModelBindingReason.revoked => OfficialModelMissingReason.revoked,
      _ => OfficialModelMissingReason.bindingInactive,
    };
    final action = switch (reason) {
      OfficialModelMissingReason.noAuthorization =>
        OfficialModelConfigAction.configureModel,
      OfficialModelMissingReason.noModelSelected ||
      OfficialModelMissingReason.modelNotAuthorized ||
      OfficialModelMissingReason.modelUnsupported =>
        OfficialModelConfigAction.selectModel,
      OfficialModelMissingReason.bindingInactive ||
      OfficialModelMissingReason.revoked => OfficialModelConfigAction.reauthorize,
      OfficialModelMissingReason.profileMissing =>
        OfficialModelConfigAction.configureModel,
    };
    return OfficialModelConfigStatus(
      ready: false,
      reason: reason,
      action: action,
      modelId: route?.modelId ?? requested,
      providerId: route?.providerId,
      backend: route?.backend,
    );
  }

  // ------------------------------------------------------------------ binding

  @override
  OfficialModelBinding? bindingFor({
    required String ownerAccountId,
    required String aiAccountId,
  }) {
    final profile = _store.profile(ownerAccountId, aiAccountId);
    if (profile == null) return null;
    final active = _store.activeBinding(ownerAccountId, aiAccountId);
    if (active != null && active.isActive) {
      return OfficialModelBinding.evaluate(
        profile: profile,
        authGeneration: active.authGeneration,
        bindingActive: true,
      );
    }
    final bindings = _store.bindingsFor(ownerAccountId, aiAccountId);
    final latest = bindings.isEmpty ? null : bindings.last;
    return OfficialModelBinding.evaluate(
      profile: profile,
      authGeneration: 0,
      bindingActive: false,
      inactiveReason:
          latest != null && latest.state == LocalAgentBindingState.revoked
          ? OfficialModelBindingReason.revoked
          : null,
    );
  }

  /// Replaces the authorized `(providerId, modelId)` pairs for one AI.
  ///
  /// Changing the pairs is an authorization-scope change: the old binding is
  /// retired and a new `authGeneration` is allocated immediately (when an
  /// enabled authorization exists), so stale in-flight turns are cancelled and
  /// can never submit. A selected route that is no longer authorized is
  /// cleared. Passing an empty list clears the authorization (pending model
  /// selection state). Returns the resulting binding.
  OfficialModelBinding authorizeModels({
    required String ownerAccountId,
    required String aiAccountId,
    required List<AgentModelPair> pairs,
  }) {
    _ensureOpen();
    final profile = _store.profile(ownerAccountId, aiAccountId);
    if (profile == null) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'profile_missing',
      );
    }
    final providers = <String>[];
    final models = <String>[];
    final seen = <String>{};
    for (final pair in pairs) {
      if (!_safeId(pair.providerId) || !_safeModel(pair.modelId)) {
        throw const AgentModelException(
          AgentModelFailure.invalidInput,
          code: 'model_pair_invalid',
        );
      }
      if (!seen.add('${pair.providerId}\u0000${pair.modelId}')) continue;
      providers.add(pair.providerId);
      models.add(pair.modelId);
    }
    final previous = profile.modelScope;
    final previousSelected = previous?.selected;
    final beforeActive = _store.activeBinding(ownerAccountId, aiAccountId);
    final beforeGeneration = beforeActive?.isActive == true
        ? beforeActive!.authGeneration
        : 0;
    final nextScopeProbe = agentModelScopeForLocal(
      LocalModelScope(
        providers: providers,
        models: models,
        selected: previousSelected,
      ),
    );
    final keepSelected =
        previousSelected != null &&
        agentModelScopeAuthorizes(nextScopeProbe, previousSelected);
    final nextScope = LocalModelScope(
      providers: providers,
      models: models,
      selected: keepSelected ? previousSelected : null,
    );
    var updated = profile.copyWith(modelScope: nextScope);
    _store.upsertProfile(updated, nowMs: _nowMs());
    updated = _store.profile(ownerAccountId, aiAccountId) ?? updated;
    final authorization = _store.authorization(ownerAccountId, aiAccountId);
    if (authorization != null && authorization.grantEnabled) {
      final evidence = LocalBindingEvidence.fromAuthorization(
        profile: updated,
        authorization: authorization,
      );
      _store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: updated,
        evidence: evidence,
        nowMs: _nowMs(),
      );
    } else if (_store.activeBinding(ownerAccountId, aiAccountId) != null) {
      _store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: updated,
        evidence: null,
        reason: LocalAgentRetireReason.revoked,
        nowMs: _nowMs(),
      );
    }
    final binding = bindingFor(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )!;
    final changed =
        binding.authGeneration != beforeGeneration ||
        !binding.isReady && beforeGeneration != 0;
    if (changed) {
      _cancelTurnsFor(
        ownerAccountId,
        aiAccountId,
        binding.state == OfficialModelBindingState.denied &&
                binding.reason == OfficialModelBindingReason.revoked
            ? const AgentModelFailed(AgentModelFailure.revoked, code: 'revoked')
            : const AgentModelFailed(
                AgentModelFailure.staleAuthorization,
                code: 'authorization_changed',
              ),
      );
    }
    return binding;
  }

  /// Selects an already-authorized model route for one AI.
  ///
  /// * The selected route's `(providerId, modelId)` pair must be authorized by
  ///   the current scope; otherwise [AgentModelException] with
  ///   `modelNotAuthorized` is thrown and nothing changes.
  /// * Switching to a different model (or changing its capabilities / credential
  ///   reference) bumps `modelRevision` monotonically beyond the previous
  ///   route; re-selecting the identical route is idempotent.
  /// * Switching models keeps the binding's `authGeneration` (authorization
  ///   scope is unchanged), cancels in-flight turns for that AI with
  ///   `stale_model_revision`, and takes effect for new turns immediately.
  OfficialModelBinding selectModel({
    required String ownerAccountId,
    required String aiAccountId,
    required AgentModelRoute route,
  }) {
    _ensureOpen();
    final profile = _store.profile(ownerAccountId, aiAccountId);
    if (profile == null) {
      throw const AgentModelException(
        AgentModelFailure.invalidInput,
        code: 'profile_missing',
      );
    }
    final scope = agentModelScopeForLocal(profile.modelScope);
    if (!agentModelScopeHasExplicitAuthorization(scope)) {
      throw const AgentModelException(
        AgentModelFailure.modelNotAuthorized,
        code: 'no_authorization',
      );
    }
    if (!agentModelScopeAuthorizes(scope, route)) {
      throw const AgentModelException(
        AgentModelFailure.modelNotAuthorized,
        code: 'model_not_authorized',
      );
    }
    if (!route.capabilities.text) {
      throw const AgentModelException(
        AgentModelFailure.unsupported,
        code: 'model_unsupported',
      );
    }
    final current = profile.modelScope?.selected;
    final sameIdentity =
        current != null &&
        current.backend == route.backend &&
        current.providerId == route.providerId &&
        current.modelId == route.modelId;
    final sameRoute =
        sameIdentity &&
        current.capabilities == route.capabilities &&
        current.credentialRef == route.credentialRef;
    if (sameRoute) {
      return bindingFor(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )!;
    }
    final nextRevision = sameIdentity
        ? current.modelRevision + 1
        : (current?.modelRevision ?? 0) + 1;
    final selected = route.copyWith(modelRevision: nextRevision);
    final nextScope = (profile.modelScope ?? LocalModelScope()).copyWith(
      selected: selected,
    );
    _store.upsertProfile(
      profile.copyWith(modelScope: nextScope),
      nowMs: _nowMs(),
    );
    _cancelTurnsFor(
      ownerAccountId,
      aiAccountId,
      const AgentModelFailed(
        AgentModelFailure.staleModelRevision,
        code: 'model_switched',
      ),
    );
    return bindingFor(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )!;
  }

  // ------------------------------------------------------------------ turns

  @override
  Stream<AgentModelEvent> complete({
    required String ownerAccountId,
    required String aiAccountId,
    required int authGeneration,
    required int modelRevision,
    required int runtimeGeneration,
    required String requestId,
    required AgentModelRequest request,
  }) {
    if (_closed) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.unavailable,
          code: 'router_closed',
        ),
      );
    }
    if (!_requestIdPattern.hasMatch(requestId)) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.invalidInput,
          code: 'request_id_invalid',
        ),
      );
    }
    if (_active.containsKey(requestId)) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.invalidInput,
          code: 'duplicate_request_id',
        ),
      );
    }
    if (runtimeGeneration < 0) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.invalidInput,
          code: 'runtime_generation_invalid',
        ),
      );
    }
    if (runtimeGeneration != _runtimeGeneration) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.staleRuntimeGeneration,
          code: 'runtime_generation_stale',
        ),
      );
    }
    final binding = bindingFor(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    if (binding == null) {
      return Stream<AgentModelEvent>.value(
        const AgentModelFailed(
          AgentModelFailure.staleAuthorization,
          code: 'binding_missing',
        ),
      );
    }
    final rejection = _rejectRequest(
      binding: binding,
      authGeneration: authGeneration,
      modelRevision: modelRevision,
      request: request,
    );
    if (rejection != null) {
      return Stream<AgentModelEvent>.value(rejection);
    }
    final route = binding.route!;
    final effective = request.copyWith(model: route.modelId);
    final controller = StreamController<AgentModelEvent>();
    final turn = _ActiveTurn(
      requestId: requestId,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      authGeneration: authGeneration,
      modelRevision: modelRevision,
      runtimeGeneration: runtimeGeneration,
      backend: route.backend,
      controller: controller,
    );
    _active[requestId] = turn;
    controller.onCancel = () {
      if (turn.terminal) return;
      turn.terminal = true;
      turn.cancelled = true;
      _active.remove(requestId);
      _abortUpstream(turn, route.backend);
    };
    unawaited(_runTurn(turn, route, effective));
    return controller.stream;
  }

  /// Cancels an in-flight turn; if it has not already terminated, its stream
  /// ends with [AgentModelCancelled].
  @override
  Future<void> cancel(String requestId) async {
    final turn = _active[requestId];
    if (turn == null) return;
    _terminate(turn, const AgentModelCancelled());
    if (turn.backend == AgentModelBackend.local) {
      try {
        await _localBackend.cancel();
      } on Object {
        // Cancellation is best-effort; the turn already terminated.
      }
    }
  }

  /// Cancels every in-flight turn (for example when the runtime stops).
  void cancelAll() {
    for (final turn in _active.values.toList(growable: false)) {
      _terminate(turn, const AgentModelCancelled());
    }
    unawaited(_localBackend.cancel());
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final turn in _active.values.toList(growable: false)) {
      _terminate(turn, const AgentModelCancelled());
    }
    _online.close();
    _localBackend.close();
  }

  // ------------------------------------------------------------------ internals

  void _ensureOpen() {
    if (_closed) {
      throw const AgentModelException(
        AgentModelFailure.unavailable,
        code: 'router_closed',
      );
    }
  }

  AgentModelFailed? _rejectRequest({
    required OfficialModelBinding binding,
    required int authGeneration,
    required int modelRevision,
    required AgentModelRequest request,
  }) {
    if (binding.state == OfficialModelBindingState.unsupported) {
      return AgentModelFailed(
        AgentModelFailure.unsupported,
        code: binding.reason,
      );
    }
    if (!binding.isReady) {
      if (binding.reason == OfficialModelBindingReason.revoked) {
        return const AgentModelFailed(
          AgentModelFailure.revoked,
          code: 'revoked',
        );
      }
      if (binding.reason == OfficialModelBindingReason.modelNotAuthorized ||
          binding.reason == OfficialModelBindingReason.noAuthorization) {
        return AgentModelFailed(
          AgentModelFailure.modelNotAuthorized,
          code: binding.reason,
        );
      }
      if (binding.reason == OfficialModelBindingReason.noModelSelected) {
        return const AgentModelFailed(
          AgentModelFailure.staleModelRevision,
          code: 'no_model_selected',
        );
      }
      return AgentModelFailed(
        AgentModelFailure.staleAuthorization,
        code: binding.reason,
      );
    }
    final route = binding.route!;
    if (authGeneration != binding.authGeneration) {
      return const AgentModelFailed(
        AgentModelFailure.staleAuthorization,
        code: 'auth_generation_stale',
      );
    }
    if (modelRevision != binding.modelRevision) {
      return const AgentModelFailed(
        AgentModelFailure.staleModelRevision,
        code: 'model_revision_stale',
      );
    }
    if (request.model != route.modelId) {
      return const AgentModelFailed(
        AgentModelFailure.invalidInput,
        code: 'model_mismatch',
      );
    }
    if (request.tools.isNotEmpty && !route.capabilities.toolCalls) {
      return const AgentModelFailed(
        AgentModelFailure.unsupported,
        code: 'tool_calls_unsupported',
      );
    }
    if (request.maxOutputTokens > route.capabilities.maxOutputTokens) {
      return const AgentModelFailed(
        AgentModelFailure.budgetExceeded,
        code: 'max_output_tokens_exceeded',
      );
    }
    return null;
  }

  /// Re-checks the ledger, selected revision and runtime generation before
  /// forwarding any event or reporting a terminal success.
  AgentModelFailed? _gate(_ActiveTurn turn) {
    if (turn.runtimeGeneration != _runtimeGeneration) {
      return const AgentModelFailed(
        AgentModelFailure.staleRuntimeGeneration,
        code: 'runtime_generation_stale',
      );
    }
    final binding = bindingFor(
      ownerAccountId: turn.ownerAccountId,
      aiAccountId: turn.aiAccountId,
    );
    if (binding == null) {
      return const AgentModelFailed(
        AgentModelFailure.staleAuthorization,
        code: 'binding_missing',
      );
    }
    if (binding.state == OfficialModelBindingState.unsupported) {
      return AgentModelFailed(
        AgentModelFailure.unsupported,
        code: binding.reason,
      );
    }
    if (!binding.isReady) {
      if (binding.reason == OfficialModelBindingReason.revoked) {
        return const AgentModelFailed(
          AgentModelFailure.revoked,
          code: 'revoked',
        );
      }
      if (binding.reason == OfficialModelBindingReason.modelNotAuthorized ||
          binding.reason == OfficialModelBindingReason.noAuthorization) {
        return AgentModelFailed(
          AgentModelFailure.modelNotAuthorized,
          code: binding.reason,
        );
      }
      return AgentModelFailed(
        AgentModelFailure.staleAuthorization,
        code: binding.reason,
      );
    }
    if (binding.authGeneration != turn.authGeneration) {
      return const AgentModelFailed(
        AgentModelFailure.staleAuthorization,
        code: 'auth_generation_stale',
      );
    }
    final route = binding.route!;
    if (binding.modelRevision != turn.modelRevision ||
        route.backend != turn.backend) {
      return const AgentModelFailed(
        AgentModelFailure.staleModelRevision,
        code: 'model_revision_stale',
      );
    }
    return null;
  }

  Future<void> _runTurn(
    _ActiveTurn turn,
    AgentModelRoute route,
    AgentModelRequest request,
  ) async {
    try {
      final Stream<AgentModelEvent> source;
      if (route.backend == AgentModelBackend.byok) {
        final credential = await _credentials.resolve(route);
        if (_isDone(turn)) return;
        if (credential == null) {
          _terminate(
            turn,
            const AgentModelFailed(
              AgentModelFailure.unavailable,
              code: 'credential_unavailable',
            ),
          );
          return;
        }
        final online = _online;
        final gate = _gate(turn);
        if (gate != null) {
          _terminate(turn, gate);
          return;
        }
        if (request.stream && route.capabilities.streaming) {
          source = online.stream(
            endpoint: credential.endpoint,
            apiKey: credential.apiKey,
            request: request.copyWith(stream: true),
          );
        } else {
          source = _fromCompletion(
            online.complete(
              endpoint: credential.endpoint,
              apiKey: credential.apiKey,
              request: request.copyWith(stream: false),
            ),
          );
        }
      } else {
        final available = await _localBackend.isAvailable(route);
        if (_isDone(turn)) return;
        if (!available) {
          _terminate(
            turn,
            const AgentModelFailed(
              AgentModelFailure.unsupported,
              code: 'local_model_unavailable',
            ),
          );
          return;
        }
        final gate = _gate(turn);
        if (gate != null) {
          _terminate(turn, gate);
          return;
        }
        source = _localBackend.complete(request, route: route);
      }
      final subscription = source.listen(
        (event) => _onBackendEvent(turn, event),
        onError: (Object error) {
          if (turn.terminal) return;
          if (error is AgentModelException) {
            _terminate(turn, AgentModelFailed(error.kind, code: error.code));
          } else {
            _terminate(
              turn,
              const AgentModelFailed(AgentModelFailure.unavailable),
            );
          }
        },
        onDone: () {
          if (turn.terminal) return;
          final gate = _gate(turn);
          if (gate != null) {
            _terminate(turn, gate);
            return;
          }
          _terminate(
            turn,
            const AgentModelFailed(
              AgentModelFailure.invalidResponse,
              code: 'missing_terminal_event',
            ),
          );
        },
      );
      turn.subscription = subscription;
      if (_isDone(turn)) {
        unawaited(subscription.cancel());
      }
    } on AgentModelException catch (error) {
      _terminate(turn, AgentModelFailed(error.kind, code: error.code));
    } on Object {
      _terminate(turn, const AgentModelFailed(AgentModelFailure.unavailable));
    }
  }

  Stream<AgentModelEvent> _fromCompletion(
    Future<AgentModelTurnResult> pending,
  ) async* {
    try {
      final result = await pending;
      yield AgentModelCompleted(result);
    } on AgentModelException catch (error) {
      yield AgentModelFailed(error.kind, code: error.code);
    } on Object {
      yield const AgentModelFailed(AgentModelFailure.unavailable);
    }
  }

  void _onBackendEvent(_ActiveTurn turn, AgentModelEvent event) {
    if (turn.terminal) return;
    final gate = _gate(turn);
    if (gate != null) {
      _terminate(turn, gate);
      return;
    }
    if (event is AgentModelCompleted) {
      final incomplete = _incompleteFailure(event.result);
      _terminate(turn, incomplete ?? event);
      return;
    }
    if (event is AgentModelFailed || event is AgentModelCancelled) {
      if (event is AgentModelFailed &&
          event.failure == AgentModelFailure.cancelled) {
        _terminate(turn, const AgentModelCancelled());
        return;
      }
      _terminate(turn, event);
      return;
    }
    if (!turn.controller.isClosed) turn.controller.add(event);
  }

  AgentModelFailed? _incompleteFailure(AgentModelTurnResult result) {
    switch (result.finishReason) {
      case AgentModelFinishReason.stop:
      case AgentModelFinishReason.toolCalls:
        return null;
      case AgentModelFinishReason.length:
        return const AgentModelFailed(
          AgentModelFailure.truncated,
          finishReason: AgentModelFinishReason.length,
          code: 'length',
        );
      case AgentModelFinishReason.contentFilter:
        return const AgentModelFailed(
          AgentModelFailure.rejected,
          finishReason: AgentModelFinishReason.contentFilter,
          code: 'content_filter',
        );
      case AgentModelFinishReason.cancelled:
        return const AgentModelFailed(
          AgentModelFailure.cancelled,
          finishReason: AgentModelFinishReason.cancelled,
          code: 'cancelled',
        );
      case AgentModelFinishReason.error:
        return const AgentModelFailed(
          AgentModelFailure.unavailable,
          finishReason: AgentModelFinishReason.error,
          code: 'model_error',
        );
    }
  }

  bool _isDone(_ActiveTurn turn) => turn.terminal || turn.cancelled;

  void _terminate(_ActiveTurn turn, AgentModelEvent terminalEvent) {
    if (turn.terminal) return;
    turn.terminal = true;
    _active.remove(turn.requestId);
    final subscription = turn.subscription;
    turn.subscription = null;
    if (subscription != null) unawaited(subscription.cancel());
    if (!turn.controller.isClosed) {
      turn.controller.add(terminalEvent);
      unawaited(turn.controller.close());
    }
  }

  void _abortUpstream(_ActiveTurn turn, AgentModelBackend backend) {
    final subscription = turn.subscription;
    turn.subscription = null;
    if (subscription != null) unawaited(subscription.cancel());
    if (backend == AgentModelBackend.local) {
      unawaited(_localBackend.cancel());
    }
  }

  void _cancelTurnsFor(
    String ownerAccountId,
    String aiAccountId,
    AgentModelFailed terminalFailure,
  ) {
    for (final turn in _active.values.toList(growable: false)) {
      if (turn.ownerAccountId == ownerAccountId &&
          turn.aiAccountId == aiAccountId) {
        _terminate(turn, terminalFailure);
      }
    }
  }

  static bool _safeId(String value) =>
      RegExp(r'^[A-Za-z0-9_.:-]{1,128}$').hasMatch(value);

  static bool _safeModel(String value) =>
      RegExp(r'^[A-Za-z0-9_.:/@+-]{1,256}$').hasMatch(value);
}
