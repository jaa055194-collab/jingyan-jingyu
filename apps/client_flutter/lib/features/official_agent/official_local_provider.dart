/// R3/G3a local material provider: offline/online local Agent material reads,
/// own-AI selection and the real `OfficialAgentBindingProvider`.
///
/// The provider is the bridge between the client shell (`ShellViewModel` /
/// `ClientRuntime`), the device-local archive in
/// `official_local_material.dart` and the G2 entry's `bindingProvider`
/// injection point.
///
/// Honesty rules:
/// * A binding is only produced from a local profile + authorized evidence.
///   Missing profile/persona, revoked grant, owner/AI/profile mismatch all
///   return `null` (never a fabricated expectation).
/// * Offline creation does not call the host. Persona text from the cache or
///   host is always projected through the whitelist; it is never logged and
///   never included in error text.
/// * `authGeneration` comes from the monotonic local ledger. Bindings are
///   keyed by `(ownerAccountId, aiAccountId)`; two AIs may be active at once
///   and switching the selected AI never retires the other AI's binding.
///   Account switch/logout/account-level revoke retires that owner's bindings.
/// * Time evidence uses the injected [Clock] through the shared T1
///   [RequestTimeClock]; the provider never reads the device time zone.
library;

import 'dart:async';

import 'package:flutter/foundation.dart' show ChangeNotifier;
import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show ClientPersistence, writeClientSection;
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

import '../../app/runtime.dart';
import '../../app/shell_view_model.dart';
import '../../net/owner_ai_direct_api.dart';
import '../../net/owner_ai_readiness_api.dart';
import '../../net/owner_recall_authorization_api.dart';
import '../agent/agent_api_client.dart';
import 'official_local_material.dart';
import 'official_web_entry.dart';
import 'official_web_models.dart';

// ---------------------------------------------------------------------------
// Host/cache source seams
// ---------------------------------------------------------------------------

/// A persona read from the device-local private-AI cache (offline).
final class LocalAgentPersonaDraft {
  const LocalAgentPersonaDraft({
    this.aiProfileId,
    this.displayName,
    required this.persona,
  });

  final String? aiProfileId;
  final String? displayName;
  final LocalPersonaSnapshot persona;
}

/// Fresh material read from the host while online. Every field is optional
/// except the identity: a partial read only updates what it actually proved.
final class LocalAgentHostMaterial {
  const LocalAgentHostMaterial({
    required this.aiProfileId,
    this.persona,
    this.displayName,
    this.consentKnown = false,
    this.grantEnabled,
    this.grantRevision,
    this.conversationId,
    this.recallEnabled,
    this.recallRevision,
    this.agentPolicyRevision,
  });

  final String aiProfileId;
  final LocalPersonaSnapshot? persona;
  final String? displayName;

  /// True when the live direct-consent state (grant) was read.
  final bool consentKnown;
  final bool? grantEnabled;
  final int? grantRevision;
  final String? conversationId;
  final bool? recallEnabled;
  final int? recallRevision;
  final int? agentPolicyRevision;
}

/// The read seams used by [OfficialLocalAgentService]. Production uses the
/// runtime-backed source; tests inject fakes (no network, no platform).
abstract interface class LocalAgentSource {
  /// Offline cache read for one AI account; null when nothing usable is cached.
  Future<LocalAgentPersonaDraft?> readCachedPersona(String aiAccountId);

  /// Online host read; null when offline/unavailable. Must never throw persona
  /// text or credentials into errors.
  Future<LocalAgentHostMaterial?> readHostMaterial({
    required String ownerAccountId,
    required String aiAccountId,
    String? knownProfileId,
  });
}

final class _UnavailableLocalAgentSource implements LocalAgentSource {
  const _UnavailableLocalAgentSource();

  @override
  Future<LocalAgentPersonaDraft?> readCachedPersona(String aiAccountId) async =>
      null;

  @override
  Future<LocalAgentHostMaterial?> readHostMaterial({
    required String ownerAccountId,
    required String aiAccountId,
    String? knownProfileId,
  }) async => null;
}

/// Runtime-backed source: cached persona from the encrypted `chat` vault
/// record; host persona/consent/recall/policy through the existing read APIs.
///
/// Every host call rechecks that the same authenticated, unlocked, online
/// session and owner are still current; no persona text or host error is ever
/// surfaced. The read is explicit (`refreshOnline`); it is not a background
/// poller.
final class ClientRuntimeLocalAgentSource implements LocalAgentSource {
  ClientRuntimeLocalAgentSource(this._runtime);

  final ClientRuntime _runtime;

  @override
  Future<LocalAgentPersonaDraft?> readCachedPersona(String aiAccountId) async {
    try {
      final record = await _runtime.readAndroidPrivateAiVault(
        'chat',
        aiAccountId,
      );
      if (record == null) return null;
      final text = record['personaText'];
      final version = record['personaVersion'];
      if (text is! String || version is! int || version < 1) return null;
      final persona = LocalPersonaSnapshot.fromText(
        version: version,
        text: text,
      );
      final rawProfileId = record['profileId'];
      final rawName = record['personaName'];
      final profileId = rawProfileId is String ? rawProfileId.trim() : '';
      final name = rawName is String ? rawName.trim() : '';
      return LocalAgentPersonaDraft(
        aiProfileId: profileId.isEmpty ? null : profileId,
        displayName: name.isEmpty ? null : name,
        persona: persona,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<LocalAgentHostMaterial?> readHostMaterial({
    required String ownerAccountId,
    required String aiAccountId,
    String? knownProfileId,
  }) async {
    final runtime = _runtime;
    final session = runtime.connection;
    if (session == null ||
        runtime.connectedAccountId != ownerAccountId ||
        !runtime.authenticated ||
        runtime.locked ||
        !runtime.online) {
      return null;
    }
    bool current() =>
        identical(runtime.connection, session) &&
        runtime.connectedAccountId == ownerAccountId &&
        runtime.authenticated &&
        !runtime.locked &&
        runtime.online;
    try {
      final direct = OwnerAiDirectApi(session);
      final identity = await direct.registerOrResolve(
        aiAccountId,
        expectedOwnerAccountId: ownerAccountId,
        retryAuthentication: false,
      );
      if (!current()) return null;
      final readiness = OwnerAiReadinessApi(session);
      LocalPersonaSnapshot? persona;
      try {
        final read = await readiness.readPersona(
          identity,
          retryAuthentication: false,
        );
        if (!current()) return null;
        final card = read.value;
        if (read.status == ConfigurationReadStatus.configurationPresent &&
            card != null) {
          persona = projectLocalPersona(
            version: card.version,
            layers: card.layers,
            v2: card.v2,
          );
        }
      } catch (_) {
        // Keep whatever the read proved; an unreadable persona is not stored.
      }
      var consentKnown = false;
      bool? grantEnabled;
      int? grantRevision;
      String? conversationId;
      try {
        final consent = await direct.read(
          identity.profileId,
          retryAuthentication: false,
        );
        if (!current()) return null;
        consentKnown = true;
        grantEnabled = consent.enabled;
        grantRevision = consent.revision;
        conversationId = consent.conversationId;
      } catch (_) {
        // Consent stays unknown; the stored last-known authorization is kept.
      }
      bool? recallEnabled;
      int? recallRevision;
      try {
        final recall = await OwnerRecallAuthorizationApi(
          session,
        ).read(identity.profileId);
        if (!current()) return null;
        recallEnabled = recall.enabled;
        recallRevision = recall.revision;
      } catch (_) {
        // Recall authorization stays unknown.
      }
      int? policyRevision;
      try {
        final policy = await AgentApiClient(
          session,
        ).getPolicy(identity.profileId);
        if (!current()) return null;
        policyRevision = policy.revision;
      } catch (_) {
        // Agent policy revision stays unknown.
      }
      return LocalAgentHostMaterial(
        aiProfileId: identity.profileId,
        persona: persona,
        consentKnown: consentKnown,
        grantEnabled: grantEnabled,
        grantRevision: grantRevision,
        conversationId: conversationId,
        recallEnabled: recallEnabled,
        recallRevision: recallRevision,
        agentPolicyRevision: policyRevision,
      );
    } catch (_) {
      // No host error text (which could be transport detail) reaches the UI.
      return null;
    }
  }
}

// ---------------------------------------------------------------------------
// Persistence over the account-scoped encrypted client store
// ---------------------------------------------------------------------------

/// Stores the local agent material archive in one section of the existing
/// account-scoped [ClientPersistence] (Android: Keystore vault).
final class ClientPersistenceLocalAgentMaterialPersistence
    implements LocalAgentMaterialPersistence {
  ClientPersistenceLocalAgentMaterialPersistence(
    this._persistence, {
    this.section = 'officialAgentMaterial',
  });

  static const String defaultSection = 'officialAgentMaterial';

  final ClientPersistence _persistence;
  final String section;

  @override
  Future<Map<String, Object?>?> read() async {
    final snapshot = await _persistence.read();
    final raw = snapshot?[section];
    if (raw == null) return null;
    if (raw is! Map) {
      throw const FormatException('local agent material section is invalid');
    }
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      final key = entry.key;
      if (key is! String) {
        throw const FormatException('local agent material section is invalid');
      }
      out[key] = entry.value;
    }
    return out;
  }

  @override
  Future<void> write(Map<String, Object?> data) =>
      writeClientSection(_persistence, section, data);
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

/// The resolved, currently active material for one AI.
final class _ActiveMaterial {
  const _ActiveMaterial({required this.profile, required this.binding});

  final LocalAgentProfile profile;
  final LocalAgentBinding binding;
}

/// Client-side local material service: loads the archive, hydrates cached
/// personas, resolves the binding for the selected own AI and produces the
/// G3a [OfficialUiExpectation] + per-request [LocalAgentRequestSnapshot].
///
/// Create it before the [OfficialAgentController] so its model listener runs
/// first, pass [resolve] as the controller's `bindingProvider` and the service
/// itself as `bindingListenable`. Call [initialize] (or [settle] in tests).
final class OfficialLocalAgentService extends ChangeNotifier {
  OfficialLocalAgentService({
    required ShellViewModel model,
    LocalAgentMaterialPersistence? persistence,
    LocalAgentSource? source,
    Clock clock = const SystemClock(),
    RequestTimeClock? requestTimeClock,
  }) : _model = model,
       _persistence = persistence ?? InMemoryLocalAgentMaterialPersistence(),
       _source =
           source ??
           (model is ClientRuntime
               ? ClientRuntimeLocalAgentSource(model)
               : const _UnavailableLocalAgentSource()),
       _clock = clock,
       _timeClock = requestTimeClock ?? RequestTimeClock(clock: clock) {
    _lastOwner = model.officialOwnerAccountId;
    _model.addListener(_onModelChanged);
  }

  final ShellViewModel _model;
  final LocalAgentMaterialPersistence _persistence;
  final LocalAgentSource _source;
  final Clock _clock;
  final RequestTimeClock _timeClock;

  LocalAgentMaterialStore? _store;
  bool _initialized = false;
  bool _disposed = false;
  String? _lastOwner;
  final Set<String> _hydrating = <String>{};
  final Set<String> _hydrationAttempted = <String>{};
  final Set<Future<void>> _hydrationTasks = <Future<void>>{};
  Future<void>? _initializeFuture;
  String? _lastError;

  // ------------------------------------------------------------------ public state

  /// True once the archive has been loaded successfully. Before that (or when
  /// the archive is unreadable) the provider returns null instead of guessing.
  bool get ready => _initialized && _store != null;

  /// A safe, persona-free status for callers/tests; null when healthy.
  String? get lastError => _lastError;

  /// The effective owner currently driving the local material service: the
  /// signed-in account in host-bound mode, or the stable synthetic local owner
  /// in local-only mode. The G3b coordinator uses it to fence mappings of a
  /// previous owner (account switch/logout) instead of offering their old
  /// targets.
  String? get connectedOwnerAccountId => _model.officialOwnerAccountId;

  /// Monotonic next generation of the local ledger (1 before the first bind).
  int get nextAuthGeneration => _store?.nextAuthGeneration ?? 1;

  LocalAgentProfile? profileFor(String ownerAccountId, String aiAccountId) =>
      _store?.profile(ownerAccountId, aiAccountId);

  LocalAgentAuthorization? authorizationFor(
    String ownerAccountId,
    String aiAccountId,
  ) => _store?.authorization(ownerAccountId, aiAccountId);

  LocalAgentBinding? activeBindingFor(
    String ownerAccountId,
    String aiAccountId,
  ) => _store?.activeBinding(ownerAccountId, aiAccountId);

  List<LocalAgentBinding> bindingsFor(
    String ownerAccountId,
    String aiAccountId,
  ) => _store?.bindingsFor(ownerAccountId, aiAccountId) ?? const [];

  /// Read-only: every currently active local binding of [ownerAccountId]
  /// (one per AI; a retired/revoked binding is never included). Used by the
  /// PR2 binding sync to diff published runtime material against the ledger.
  List<LocalAgentBinding> activeBindingsFor(String ownerAccountId) =>
      _store?.activeBindingsForOwner(ownerAccountId) ?? const [];

  LocalAgentBinding? bindingForGeneration(int authGeneration) =>
      _store?.bindingForGeneration(authGeneration);

  // ------------------------------------------------------------------ lifecycle

  /// Loads the archive and starts cache hydration for the signed-in owner.
  /// Idempotent; never throws on a corrupt archive (fails closed instead).
  Future<void> initialize() => _initializeFuture ??= _doInitialize();

  Future<void> _doInitialize() async {
    if (_disposed) return;
    try {
      _store = await LocalAgentMaterialStore.load(_persistence);
      _initialized = true;
      _lastError = null;
      _lastOwner ??= _model.officialOwnerAccountId;
      _scheduleHydration();
    } catch (_) {
      // Fail closed: an unreadable archive must not be overwritten or faked.
      _store = null;
      _initialized = true;
      _lastError = '本机 Agent 资料不可用';
    }
    _notify();
  }

  /// Awaits initialization, in-flight cache hydration and pending archive
  /// writes. Used by tests and by callers that need durability before exit.
  Future<void> settle() async {
    await initialize();
    while (_hydrationTasks.isNotEmpty) {
      await Future.wait(_hydrationTasks.toList());
    }
    await flush();
  }

  /// Awaits pending archive writes; throws when the last write failed.
  Future<void> flush() async {
    final store = _store;
    if (store != null) await store.flush();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _model.removeListener(_onModelChanged);
    super.dispose();
  }

  // ------------------------------------------------------------------ model listener

  void _onModelChanged() {
    if (_disposed) return;
    final owner = _model.officialOwnerAccountId;
    if (owner != _lastOwner) {
      final previous = _lastOwner;
      _lastOwner = owner;
      final store = _store;
      if (store != null && previous != null && previous.isNotEmpty) {
        // Account switch or logout: every binding of the old owner is retired.
        store.retireOwner(
          previous,
          reason: LocalAgentRetireReason.ownerChanged,
          nowMs: _nowMs,
        );
      }
    }
    _reconcileBindingEvidence();
    _scheduleHydration();
  }

  /// Retires active bindings whose live direct-consent state changed while
  /// they were not the selected AI (the controller resolves the selected AI on
  /// the same model notification; this keeps the other AI's old generation
  /// from staying current after a persona/grant/identity change).
  void _reconcileBindingEvidence() {
    final store = _store;
    // R3/G7: local-only has no host direct-consent state; nothing to reconcile.
    if (_model.officialLocalOnly) return;
    final owner = _model.officialOwnerAccountId;
    if (_disposed || store == null || owner == null || owner.isEmpty) return;
    for (final binding in store.activeBindingsForOwner(owner)) {
      final ShellOwnAiDirectState direct;
      try {
        direct = _model.ownAiDirectState(binding.aiAccountId);
      } catch (_) {
        continue;
      }
      if (direct.phase != ShellOwnAiDirectPhase.ready) continue;
      final revision = direct.revision;
      final enabled = direct.enabled;
      if (revision == null || enabled == null || revision < 0) {
        store.retireActive(
          owner,
          binding.aiAccountId,
          reason: LocalAgentRetireReason.mismatch,
          nowMs: _nowMs,
        );
        continue;
      }
      if (!enabled) {
        final existing = store.authorization(owner, binding.aiAccountId);
        final rawConversation = direct.conversationId?.trim();
        final next = LocalAgentAuthorization(
          ownerAccountId: owner,
          aiAccountId: binding.aiAccountId,
          grantEnabled: false,
          grantRevision: revision,
          conversationId: rawConversation != null && rawConversation.isNotEmpty
              ? rawConversation
              : existing?.conversationId,
          recallEnabled: existing?.recallEnabled ?? false,
          recallRevision: existing?.recallRevision ?? 0,
          agentPolicyRevision: existing?.agentPolicyRevision ?? 0,
        );
        // setAuthorization retires the active binding as `revoked` when the
        // evidence digest changes (it always does when the grant is disabled).
        store.setAuthorization(next, nowMs: _nowMs);
        store.retireActive(
          owner,
          binding.aiAccountId,
          reason: LocalAgentRetireReason.revoked,
          nowMs: _nowMs,
        );
        continue;
      }
      final hostProfileId = direct.profileId?.trim() ?? '';
      final profile = store.profile(owner, binding.aiAccountId);
      final localIdAdoption =
          hostProfileId.isNotEmpty &&
          hostProfileId != binding.aiProfileId &&
          (profile?.hasLocalProfileId ?? false);
      if (localIdAdoption) {
        store.retireActive(
          owner,
          binding.aiAccountId,
          reason: LocalAgentRetireReason.evidenceChanged,
          nowMs: _nowMs,
        );
        continue;
      }
      if (hostProfileId.isNotEmpty && hostProfileId != binding.aiProfileId) {
        store.retireActive(
          owner,
          binding.aiAccountId,
          reason: LocalAgentRetireReason.mismatch,
          nowMs: _nowMs,
        );
        continue;
      }
      final rawConversation = direct.conversationId?.trim();
      final conversationId =
          rawConversation != null && rawConversation.isNotEmpty
          ? rawConversation
          : null;
      if (revision != binding.evidence.grantRevision ||
          conversationId != binding.evidence.conversationId) {
        store.retireActive(
          owner,
          binding.aiAccountId,
          reason: LocalAgentRetireReason.evidenceChanged,
          nowMs: _nowMs,
        );
      }
    }
  }

  int get _nowMs => _clock.now().millisecondsSinceEpoch;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------------ cache hydration

  void _scheduleHydration() {
    final store = _store;
    // R3/G7: cache hydration adopts host persona caches for the host-bound
    // owner only; local-only profiles come from the local archive itself.
    if (_model.officialLocalOnly) return;
    final owner = _model.officialOwnerAccountId;
    if (_disposed || store == null || owner == null || owner.isEmpty) return;
    for (final ai in _model.ownAiAccounts) {
      if (ai.disabled) continue;
      if (store.profile(owner, ai.accountId) != null) continue;
      final key = '$owner\u0000${ai.accountId}';
      // One cache hydration attempt per (owner, AI) per service lifetime
      // keeps an absent cache from re-reading the vault on every model notify.
      if (!_hydrationAttempted.add(key)) continue;
      if (!_hydrating.add(key)) continue;
      final task = _hydrateOne(owner, ai, key);
      _hydrationTasks.add(task);
      task.whenComplete(() {
        _hydrationTasks.remove(task);
      });
    }
  }

  Future<void> _hydrateOne(String owner, ShellOwnedAi ai, String key) async {
    try {
      final draft = await _source.readCachedPersona(ai.accountId);
      if (_disposed || draft == null) return;
      final store = _store;
      if (store == null || _model.officialLocalOnly || _model.officialOwnerAccountId != owner) {
        return;
      }
      // Never overwrite a profile created while the cache read was in flight.
      if (store.profile(owner, ai.accountId) != null) return;
      final ownName = ai.displayName.trim();
      final displayName = ownName.isNotEmpty
          ? ownName
          : (draft.displayName ?? ai.accountId);
      final profile = LocalAgentProfile.local(
        ownerAccountId: owner,
        aiAccountId: ai.accountId,
        aiDisplayName: displayName,
        persona: draft.persona,
        aiProfileId: draft.aiProfileId,
      );
      store.upsertProfile(profile, nowMs: _nowMs);
      // Deliberately no authorization is invented from a cached persona: an
      // explicit local authorization or a known host grant is still required.
      _notify();
    } catch (_) {
      // An unreadable cache never fabricates material; honest absence remains.
    } finally {
      _hydrating.remove(key);
    }
  }

  // ------------------------------------------------------------------ local archive API (offline)

  /// Creates or updates the local profile offline (no host call). When no
  /// authorization exists and [authorization] is omitted, creating the local
  /// profile is the explicit local authorization decision
  /// ([LocalAgentAuthorization.local]).
  ///
  /// Returns the stored profile, or null when the archive is unavailable or
  /// the owner does not match the signed-in account.
  Future<LocalAgentProfile?> upsertLocalProfile({
    required String ownerAccountId,
    required String aiAccountId,
    required String aiDisplayName,
    required LocalPersonaSnapshot persona,
    String? aiProfileId,
    LocalModelScope? modelScope,
    LocalAgentAuthorization? authorization,
    bool createLocalAuthorization = true,
  }) async {
    await initialize();
    final store = _store;
    if (_disposed || store == null) return null;
    // R3/G7: the effective owner is the signed-in account (host-bound) or the
    // synthetic local owner (local-only); writes for any other owner are refused.
    final owner = _model.officialOwnerAccountId;
    if (owner != null && owner != ownerAccountId) return null;
    if (authorization != null &&
        (authorization.ownerAccountId != ownerAccountId ||
            authorization.aiAccountId != aiAccountId)) {
      return null;
    }
    final existing = store.profile(ownerAccountId, aiAccountId);
    final profile = LocalAgentProfile(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      aiProfileId:
          aiProfileId ??
          existing?.aiProfileId ??
          LocalAgentProfile.localProfileIdFor(ownerAccountId, aiAccountId),
      aiDisplayName: aiDisplayName,
      persona: persona,
      modelScope: modelScope ?? existing?.modelScope,
    );
    store.upsertProfile(profile, nowMs: _nowMs);
    if (authorization != null) {
      store.setAuthorization(authorization, nowMs: _nowMs);
    } else if (createLocalAuthorization &&
        store.authorization(ownerAccountId, aiAccountId) == null) {
      store.setAuthorization(
        LocalAgentAuthorization.local(
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
        ),
        nowMs: _nowMs,
      );
    }
    _notify();
    return profile;
  }

  /// Replaces the stored authorization snapshot (grant/recall/policy) for one
  /// AI. The old binding of that AI is retired immediately if the evidence
  /// changed; other AIs keep their bindings.
  Future<bool> setLocalAuthorization(
    LocalAgentAuthorization authorization,
  ) async {
    await initialize();
    final store = _store;
    if (_disposed || store == null) return false;
    final owner = _model.officialOwnerAccountId;
    if (owner != null && owner != authorization.ownerAccountId) {
      return false;
    }
    final changed = store.setAuthorization(authorization, nowMs: _nowMs);
    if (changed) _notify();
    return changed;
  }

  /// Explicit local grant toggle. Revoking retires that AI's binding and bumps
  /// `grantRevision`; re-granting bumps it again and needs a new generation.
  /// Other AIs are untouched.
  Future<LocalAgentAuthorization?> setLocalGrant({
    required String ownerAccountId,
    required String aiAccountId,
    required bool enabled,
  }) async {
    await initialize();
    final store = _store;
    if (_disposed || store == null) return null;
    final owner = _model.officialOwnerAccountId;
    if (owner != null && owner != ownerAccountId) return null;
    final existing = store.authorization(ownerAccountId, aiAccountId);
    if (existing != null && existing.grantEnabled == enabled) return existing;
    final next = existing == null
        ? LocalAgentAuthorization.local(
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            grantEnabled: enabled,
            grantRevision: enabled ? 1 : 0,
          )
        : existing.copyWith(
            grantEnabled: enabled,
            grantRevision: existing.grantRevision + 1,
          );
    store.setAuthorization(next, nowMs: _nowMs);
    _notify();
    return next;
  }

  /// Revokes the whole local account: every authorization of [ownerAccountId]
  /// is marked disabled (revision bumped) and every active binding is retired
  /// as `revoked`. Other owners are untouched. Returns the retired count.
  Future<int> revokeLocalAccount(String ownerAccountId) async {
    await initialize();
    final store = _store;
    if (_disposed || store == null || ownerAccountId.isEmpty) return 0;
    final retired = store.retireOwner(
      ownerAccountId,
      reason: LocalAgentRetireReason.revoked,
      nowMs: _nowMs,
    );
    for (final profile in store.profilesFor(ownerAccountId)) {
      final existing = store.authorization(
        ownerAccountId,
        profile.aiAccountId,
      );
      final next = existing == null
          ? LocalAgentAuthorization.local(
              ownerAccountId: ownerAccountId,
              aiAccountId: profile.aiAccountId,
              grantEnabled: false,
              grantRevision: 1,
            )
          : existing.copyWith(
              grantEnabled: false,
              grantRevision: existing.grantRevision + 1,
            );
      store.setAuthorization(next, nowMs: _nowMs);
    }
    _notify();
    return retired;
  }

  // ------------------------------------------------------------------ online refresh

  /// Explicit online refresh (no automatic polling). For each enabled own AI
  /// (or the single [aiAccountId]): reads the host identity/persona, live
  /// direct consent, recall authorization and agent-policy revision, updates
  /// the local archive (changing evidence → new generation on the next
  /// resolve) and re-resolves the selected AI.
  ///
  /// Returns whether any material was read and applied. Failures stay local
  /// and never fabricate a binding.
  Future<bool> refreshOnline({String? aiAccountId}) async {
    await initialize();
    final store = _store;
    // R3/G7: local-only performs zero host reads; refresh is a no-op.
    if (_model.officialLocalOnly) return false;
    final owner = _model.officialOwnerAccountId;
    if (_disposed || store == null || owner == null || owner.isEmpty) {
      return false;
    }
    final targets = <ShellOwnedAi>[];
    if (aiAccountId != null) {
      for (final ai in _model.ownAiAccounts) {
        if (ai.accountId == aiAccountId && !ai.disabled) {
          targets.add(ai);
          break;
        }
      }
      if (targets.isEmpty) return false;
    } else {
      for (final ai in _model.ownAiAccounts) {
        if (!ai.disabled) targets.add(ai);
      }
    }
    var any = false;
    for (final ai in targets) {
      final LocalAgentHostMaterial? material;
      try {
        material = await _source.readHostMaterial(
          ownerAccountId: owner,
          aiAccountId: ai.accountId,
          knownProfileId: store.profile(owner, ai.accountId)?.aiProfileId,
        );
      } catch (_) {
        // A source failure is reported as "nothing read"; no host/persona text
        // reaches the caller, and the stored material is left untouched.
        continue;
      }
      if (_disposed ||
          _store == null ||
          _model.officialLocalOnly ||
          _model.officialOwnerAccountId != owner) {
        return any;
      }
      if (material == null) continue;
      try {
        if (_applyHostMaterial(owner: owner, ai: ai, material: material)) {
          any = true;
        }
      } catch (_) {
        // A malformed host value cannot crash the refresh or leak its text.
        continue;
      }
    }
    if (any) {
      // Sync the selected (or requested) AI binding so the expectation and
      // ledger reflect the fresh material immediately.
      try {
        _resolveMaterial(
          ownerAccountId: owner,
          requestedAiAccountId: aiAccountId,
          viewModel: _model,
        );
      } catch (_) {
        // resolve()/captureRequest() will fail closed on the next call.
      }
      _notify();
    }
    return any;
  }

  bool _applyHostMaterial({
    required String owner,
    required ShellOwnedAi ai,
    required LocalAgentHostMaterial material,
  }) {
    final store = _store;
    if (store == null) return false;
    var changed = false;
    final existing = store.profile(owner, ai.accountId);
    final ownName = ai.displayName.trim();
    final displayName = ownName.isNotEmpty
        ? ownName
        : (existing?.aiDisplayName ??
              (material.displayName?.trim().isNotEmpty == true
                  ? material.displayName!.trim()
                  : ai.accountId));
    final persona = material.persona ?? existing?.persona;
    if (persona != null) {
      final profile = LocalAgentProfile(
        ownerAccountId: owner,
        aiAccountId: ai.accountId,
        aiProfileId: material.aiProfileId,
        aiDisplayName: displayName,
        persona: persona,
        modelScope: existing?.modelScope,
      );
      if (profile != existing) {
        changed =
            store.upsertProfile(profile, nowMs: _nowMs) || changed;
      }
    } else if (existing != null && existing.aiProfileId != material.aiProfileId) {
      changed =
          store.upsertProfile(
            existing.copyWith(aiProfileId: material.aiProfileId),
            nowMs: _nowMs,
          ) ||
          changed;
    }
    final stored = store.authorization(owner, ai.accountId);
    LocalAgentAuthorization? next;
    if (material.consentKnown &&
        material.grantEnabled != null &&
        material.grantRevision != null) {
      next = LocalAgentAuthorization(
        ownerAccountId: owner,
        aiAccountId: ai.accountId,
        grantEnabled: material.grantEnabled!,
        grantRevision: material.grantRevision!,
        conversationId: material.conversationId,
        recallEnabled:
            material.recallEnabled ?? stored?.recallEnabled ?? false,
        recallRevision:
            material.recallRevision ?? stored?.recallRevision ?? 0,
        agentPolicyRevision:
            material.agentPolicyRevision ?? stored?.agentPolicyRevision ?? 0,
      );
    } else if (stored != null &&
        (material.recallEnabled != null ||
            material.recallRevision != null ||
            material.agentPolicyRevision != null)) {
      next = stored.copyWith(
        recallEnabled: material.recallEnabled,
        recallRevision: material.recallRevision,
        agentPolicyRevision: material.agentPolicyRevision,
      );
    }
    if (next != null && next != stored) {
      changed = store.setAuthorization(next, nowMs: _nowMs) || changed;
    }
    return changed;
  }

  // ------------------------------------------------------------------ resolve

  /// The real [OfficialAgentBindingProvider]: resolves the selected own AI
  /// from the local profile + current authorization and returns the binding
  /// expectation, or null when there is no usable/authorized material.
  OfficialUiExpectation? resolve(OfficialAgentBindingInput input) {
    try {
      if (_disposed) return null;
      final owner = input.accountId;
      if (owner.isEmpty) return null;
      final model = input.model;
      // R3/G7: local-only only resolves for the synthetic local owner; the
      // host-bound path keeps its exact "signed-in account must match" rule.
      if (model.officialLocalOnly) {
        if (model.officialOwnerAccountId != owner) return null;
      } else {
        final connected = model.connectedAccountId;
        if (connected != null && connected != owner) return null;
      }
      final material = _resolveMaterial(
        ownerAccountId: owner,
        requestedAiAccountId: null,
        viewModel: model,
      );
      if (material == null) return null;
      final status = input.runtimeStatus;
      final runtimeGeneration =
          status != null && status.account == owner
          ? status.activeGeneration
          : null;
      final profile = material.profile;
      final binding = material.binding;
      // G3b: the full B1 SessionReceipt shape flows through the binding input;
      // a blank/independent view keeps boundary 0 and no session generation.
      final target = input.sessionTarget;
      return OfficialUiExpectation(
        accountId: owner,
        aiId: profile.aiProfileId,
        aiName: profile.aiDisplayName,
        authGeneration: binding.authGeneration,
        personaVersion: binding.personaVersion,
        bindingDigest: binding.bindingDigest,
        runtimeGeneration: runtimeGeneration,
        sessionId: target?.sessionId ?? input.sessionId,
        sessionGeneration: target?.sessionGeneration,
        expectedBoundary: target?.expectedBoundary ?? 0,
        expectedPresetId: profile.presetId,
      );
    } catch (_) {
      // Fail closed; never leak persona/transport text through the UI.
      return null;
    }
  }

  /// Captures the per-request local material snapshot (one T1 time snapshot
  /// with the ledger generation as authorization version, the memory source
  /// label, and the active binding). `requestId` is supplied by the caller;
  /// retries with the same `(scope, requestId)` reuse the same snapshot.
  ///
  /// [aiAccountId] defaults to the currently selected own AI. Time inputs are
  /// explicit only: missing zone/offset stays unknown and the device time zone
  /// is never read.
  LocalAgentRequestSnapshot? captureRequest({
    required String requestId,
    String? aiAccountId,
    String? ianaZone,
    int? utcOffsetMinutes,
    int? historyCutoffSeq,
    DateTime? lastMessageAtUtc,
    DateTime? lastDeliveredAtUtc,
  }) {
    try {
      if (_disposed) return null;
      final owner = _model.officialOwnerAccountId;
      if (owner == null || owner.isEmpty) return null;
      final material = _resolveMaterial(
        ownerAccountId: owner,
        requestedAiAccountId: aiAccountId,
        viewModel: _model,
      );
      if (material == null) return null;
      return captureLocalAgentRequestSnapshot(
        profile: material.profile,
        binding: material.binding,
        clock: _timeClock,
        requestId: requestId,
        ianaZone: ianaZone,
        utcOffsetMinutes: utcOffsetMinutes,
        historyCutoffSeq: historyCutoffSeq,
        lastMessageAtUtc: lastMessageAtUtc,
        lastDeliveredAtUtc: lastDeliveredAtUtc,
      );
    } catch (_) {
      return null;
    }
  }

  _ActiveMaterial? _resolveMaterial({
    required String ownerAccountId,
    required String? requestedAiAccountId,
    required ShellViewModel viewModel,
  }) {
    final store = _store;
    if (_disposed || store == null || ownerAccountId.isEmpty) return null;
    // R3/G7: local-only selects from the local archive and never consults the
    // host own-AI list / direct-consent state.
    final bool localOnly = viewModel.officialLocalOnly;

    // A resolve for another owner implies the previous owner is gone: retire
    // every binding of the previous owner (account switch / logout).
    if (_lastOwner != ownerAccountId) {
      final previous = _lastOwner;
      _lastOwner = ownerAccountId;
      if (previous != null && previous.isNotEmpty) {
        store.retireOwner(
          previous,
          reason: LocalAgentRetireReason.ownerChanged,
          nowMs: _nowMs,
        );
      }
    }

    // Bindings whose AI is no longer owned/enabled must not stay active. Only
    // purge when the own-AI list is known (non-empty or explicitly loaded), so
    // a transient empty list during startup cannot revoke anything.
    final knownAis = viewModel.ownAiAccounts;
    if (!localOnly && (knownAis.isNotEmpty || viewModel.ownAiLoaded)) {
      final available = <String>{
        for (final ai in knownAis)
          if (!ai.disabled) ai.accountId,
      };
      store.retireUnavailable(
        ownerAccountId,
        available,
        reason: LocalAgentRetireReason.revoked,
        nowMs: _nowMs,
      );
    }

    final OfficialOwnAiChoice? choice;
    final ShellOwnedAi? selectedAi;
    if (localOnly) {
      // R3/G7: local-only has no host own-AI list; the local archive's profiles
      // are the only selectable AIs (stable archive order). A requested AI must
      // exist in the archive; nothing is fabricated.
      final localProfiles = store.profilesFor(ownerAccountId);
      if (localProfiles.isEmpty) return null;
      LocalAgentProfile? chosen;
      if (requestedAiAccountId != null) {
        for (final profile in localProfiles) {
          if (profile.aiAccountId == requestedAiAccountId) {
            chosen = profile;
            break;
          }
        }
      } else {
        chosen = localProfiles.first;
      }
      if (chosen == null) return null;
      selectedAi = ShellOwnedAi(
        accountId: chosen.aiAccountId,
        displayName: chosen.aiDisplayName,
        disabled: false,
      );
      choice = null;
    } else if (requestedAiAccountId != null) {
      ShellOwnedAi? found;
      for (final ai in knownAis) {
        if (ai.accountId == requestedAiAccountId && !ai.disabled) {
          found = ai;
          break;
        }
      }
      if (found == null) return null;
      selectedAi = found;
      choice = null;
    } else {
      choice = selectOfficialOwnAi(viewModel);
      ShellOwnedAi? found;
      if (choice != null) {
        for (final ai in knownAis) {
          if (ai.accountId == choice.aiAccountId) {
            found = ai;
            break;
          }
        }
      }
      selectedAi = found;
    }
    if (selectedAi == null) {
      // Nothing selectable: do not retire other AIs' still-valid bindings
      // (unavailable AIs were already purged above). Honest absence only.
      return null;
    }
    final aiAccountId = selectedAi.accountId;

    var profile = store.profile(ownerAccountId, aiAccountId);
    if (profile == null) {
      store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: null,
        evidence: null,
        reason: LocalAgentRetireReason.noMaterial,
        nowMs: _nowMs,
      );
      return null;
    }
    // The shell's own-AI display name is the user-visible label; keep the
    // profile's cached display name in sync (display name is not binding
    // evidence, so this never changes a generation).
    final ownName = selectedAi.displayName.trim();
    if (ownName.isNotEmpty && ownName != profile.aiDisplayName) {
      profile = profile.copyWith(aiDisplayName: ownName);
      store.upsertProfile(profile, nowMs: _nowMs);
    }

    // Merge live direct-consent state (authoritative when loaded) with the
    // stored last-known/local authorization. A mismatch or revocation fails
    // closed for this AI only. Local-only has no host consent state at all.
    final direct = localOnly
        ? const ShellOwnAiDirectState()
        : viewModel.ownAiDirectState(aiAccountId);
    var auth = store.authorization(ownerAccountId, aiAccountId);
    var mismatch = false;
    if (direct.phase == ShellOwnAiDirectPhase.ready) {
      final revision = direct.revision;
      final enabled = direct.enabled;
      if (revision == null || enabled == null || revision < 0) {
        mismatch = true;
      } else {
        final hostProfileId = direct.profileId?.trim() ?? '';
        if (hostProfileId.isNotEmpty &&
            hostProfileId != profile.aiProfileId) {
          if (profile.hasLocalProfileId) {
            // The host profile id is authoritative: adopt it (an identity
            // change that retires the old local-id binding and allocates a new
            // generation on sync).
            profile = profile.copyWith(aiProfileId: hostProfileId);
            store.upsertProfile(profile, nowMs: _nowMs);
          } else {
            mismatch = true;
          }
        }
      }
      if (!mismatch) {
        final rawConversation = direct.conversationId?.trim();
        final conversationId = rawConversation != null && rawConversation.isNotEmpty
            ? rawConversation
            : (enabled! ? null : auth?.conversationId);
        final candidate = LocalAgentAuthorization(
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          grantEnabled: enabled!,
          grantRevision: revision!,
          conversationId: conversationId,
          recallEnabled: auth?.recallEnabled ?? false,
          recallRevision: auth?.recallRevision ?? 0,
          agentPolicyRevision: auth?.agentPolicyRevision ?? 0,
        );
        if (auth == null || auth != candidate) {
          store.setAuthorization(candidate, nowMs: _nowMs);
        }
        auth = candidate;
      }
    }
    if (mismatch) {
      store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: profile,
        evidence: null,
        reason: LocalAgentRetireReason.mismatch,
        nowMs: _nowMs,
      );
      return null;
    }
    if (auth == null) {
      store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: profile,
        evidence: null,
        reason: LocalAgentRetireReason.noMaterial,
        nowMs: _nowMs,
      );
      return null;
    }
    if (!auth.grantEnabled) {
      store.syncBinding(
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        profile: profile,
        evidence: null,
        reason: LocalAgentRetireReason.revoked,
        nowMs: _nowMs,
      );
      return null;
    }
    final evidence = LocalBindingEvidence.fromAuthorization(
      profile: profile,
      authorization: auth,
    );
    final binding = store.syncBinding(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      profile: profile,
      evidence: evidence,
      reason: LocalAgentRetireReason.evidenceChanged,
      nowMs: _nowMs,
    );
    if (binding == null) return null;
    return _ActiveMaterial(profile: profile, binding: binding);
  }
}
