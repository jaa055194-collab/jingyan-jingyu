/// R3/G3a `jingyu-persona` binding contract and lock registry.
///
/// An [AgentPresetBinding] is the immutable material the client sends to the
/// private DSH runtime before importing an agent session. It pins the preset,
/// the owner/AI identity, the persona version/digest and the authorization
/// generation. [AgentPresetLockRegistry] enforces "bind before import, lock on
/// the first turn": a locked binding cannot be silently replaced, a retired or
/// revoked generation can never continue, and a new generation must use a
/// strictly newer `authGeneration`.
///
/// The JSON shape is the wire contract shared with the client channel and the
/// Kotlin runtime layer:
///
/// ```json
/// {
///   "schemaVersion": 1,
///   "presetId": "jingyu-persona",
///   "sessionId": "…",                 // optional, omitted when null
///   "runtimeGeneration": 3,
///   "ownerAccountId": "acct-owner",
///   "aiProfileId": "ai-profile",
///   "aiAccountId": "acct-ai",
///   "aiDisplayName": "小鲸",
///   "conversationId": "conv-1",       // optional, omitted when null
///   "personaVersion": 7,
///   "personaDigest": "<64 lowercase hex>",
///   "authGeneration": 2,
///   "bindingDigest": "<64 lowercase hex>",
///   "modelScope": {"providers": [], "models": [], "restricted": true},
///   "state": "active",
///   "createdAtMs": 1790000000000,
///   "updatedAtMs": 1790000000000,
///   "retiredReason": "…"              // optional, omitted when null
/// }
/// ```
///
/// `bindingDigest` is sha256 over a canonical JSON payload with a fixed key
/// order that excludes `state`, `createdAtMs`, `updatedAtMs`, `retiredReason`
/// and `bindingDigest` itself. Any identity, persona or authorization change
/// changes the digest; a state transition does not.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:jingyu_core/jingyu_core.dart';

import 'jingyu_persona_preset.dart';

/// The model scope a binding is restricted to. The preset contract fixes
/// `restricted: true`; the provider/model lists may be empty (no extra
/// restriction beyond the owner's own AI configuration) or name explicit
/// providers/models.
final class AgentModelScope {
  const AgentModelScope({
    this.providers = const <String>[],
    this.models = const <String>[],
    this.restricted = true,
  });

  final List<String> providers;
  final List<String> models;
  final bool restricted;

  Map<String, Object?> toJson() => <String, Object?>{
    'providers': List<String>.unmodifiable(providers),
    'models': List<String>.unmodifiable(models),
    'restricted': restricted,
  };

  factory AgentModelScope.fromJson(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid_field: modelScope');
    }
    final json = raw.cast<String, Object?>();
    final providers = _stringList(json, 'providers');
    final models = _stringList(json, 'models');
    final restricted = json['restricted'];
    if (restricted is! bool) {
      throw const FormatException('invalid_field: modelScope.restricted');
    }
    if (!restricted) {
      throw const FormatException('invalid_field: modelScope.restricted');
    }
    return AgentModelScope(
      providers: providers,
      models: models,
      restricted: true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is AgentModelScope &&
      _listEquals(providers, other.providers) &&
      _listEquals(models, other.models) &&
      restricted == other.restricted;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(providers),
    Object.hashAll(models),
    restricted,
  );
}

/// Lifecycle state of a binding. `pending`/`active` may still be replaced
/// before the first turn; `locked` may only be changed through an explicit
/// retire/revoke; `retired`/`revoked` can never continue.
enum AgentPresetState {
  pending('pending'),
  active('active'),
  locked('locked'),
  retired('retired'),
  revoked('revoked');

  const AgentPresetState(this.wire);

  final String wire;

  static AgentPresetState parse(String value) {
    for (final state in AgentPresetState.values) {
      if (state.wire == value) return state;
    }
    throw const FormatException('invalid_field: state');
  }
}

/// Why the registry refused a bind/lock/import operation. Details never carry
/// persona or system text.
enum AgentPresetConflictReason {
  notBound,
  lockedBinding,
  staleGeneration,
  retired,
  revoked,
  invalidBinding,
}

final class AgentPresetBindingConflict implements Exception {
  const AgentPresetBindingConflict(this.reason, {this.detail});

  final AgentPresetConflictReason reason;
  final String? detail;

  String get code => reason.name;

  @override
  String toString() =>
      'AgentPresetBindingConflict(${reason.name}'
      '${detail == null ? '' : '; $detail'})';
}

/// Immutable, strictly validated agent preset binding.
final class AgentPresetBinding {
  AgentPresetBinding._({
    required this.schemaVersion,
    required this.presetId,
    required this.sessionId,
    required this.runtimeGeneration,
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.aiDisplayName,
    required this.conversationId,
    required this.personaVersion,
    required this.personaDigest,
    required this.authGeneration,
    required this.bindingDigest,
    required this.modelScope,
    required this.state,
    required this.createdAtMs,
    required this.updatedAtMs,
    required this.retiredReason,
  });

  static const int currentSchemaVersion = 1;

  /// Mints a binding and computes its canonical [bindingDigest].
  ///
  /// [updatedAtMs] defaults to [createdAtMs]. Use [transition] for state and
  /// timestamp changes; they keep the same digest.
  factory AgentPresetBinding.create({
    String presetId = JingyuPersonaPreset.presetId,
    String? sessionId,
    required int runtimeGeneration,
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String aiDisplayName,
    String? conversationId,
    required int personaVersion,
    required String personaDigest,
    required int authGeneration,
    required AgentPresetState state,
    required int createdAtMs,
    int? updatedAtMs,
    String? retiredReason,
    AgentModelScope modelScope = const AgentModelScope(),
  }) {
    final digest = computeDigest(
      presetId: presetId,
      sessionId: sessionId,
      runtimeGeneration: runtimeGeneration,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      aiDisplayName: aiDisplayName,
      conversationId: conversationId,
      personaVersion: personaVersion,
      personaDigest: personaDigest,
      authGeneration: authGeneration,
      modelScope: modelScope,
    );
    return AgentPresetBinding.fromJson(<String, Object?>{
      'schemaVersion': currentSchemaVersion,
      'presetId': presetId,
      'sessionId': ?sessionId,
      'runtimeGeneration': runtimeGeneration,
      'ownerAccountId': ownerAccountId,
      'aiProfileId': aiProfileId,
      'aiAccountId': aiAccountId,
      'aiDisplayName': aiDisplayName,
      'conversationId': ?conversationId,
      'personaVersion': personaVersion,
      'personaDigest': personaDigest,
      'authGeneration': authGeneration,
      'bindingDigest': digest,
      'modelScope': modelScope.toJson(),
      'state': state.wire,
      'createdAtMs': createdAtMs,
      'updatedAtMs': updatedAtMs ?? createdAtMs,
      'retiredReason': ?retiredReason,
    });
  }

  /// Strict decoder. Missing required fields, wrong types, an unknown
  /// `presetId`/`state`, a non-restricted model scope or a `bindingDigest`
  /// that does not match the canonical payload throw [FormatException].
  /// Unknown additive fields are ignored.
  factory AgentPresetBinding.fromJson(Map<String, Object?> json) {
    final schemaVersion = _intField(json, 'schemaVersion');
    if (schemaVersion != currentSchemaVersion) {
      throw const FormatException('invalid_field: schemaVersion');
    }
    final presetId = _stringField(json, 'presetId');
    if (presetId != JingyuPersonaPreset.presetId) {
      throw const FormatException('invalid_field: presetId');
    }
    final sessionId = _optionalStringField(json, 'sessionId');
    final runtimeGeneration = _intField(json, 'runtimeGeneration');
    final ownerAccountId = _stringField(json, 'ownerAccountId');
    final aiProfileId = _stringField(json, 'aiProfileId');
    final aiAccountId = _stringField(json, 'aiAccountId');
    final aiDisplayName = _stringField(json, 'aiDisplayName');
    final conversationId = _optionalStringField(json, 'conversationId');
    final personaVersion = _intField(json, 'personaVersion');
    final personaDigest = _digestField(json, 'personaDigest');
    final authGeneration = _intField(json, 'authGeneration');
    final bindingDigest = _digestField(json, 'bindingDigest');
    final modelScope = AgentModelScope.fromJson(json['modelScope']);
    final stateValue = json['state'];
    if (stateValue is! String) {
      throw const FormatException('invalid_field: state');
    }
    final state = AgentPresetState.parse(stateValue);
    final createdAtMs = _intField(json, 'createdAtMs');
    final updatedAtMs = _intField(json, 'updatedAtMs');
    final retiredReason = _optionalStringField(json, 'retiredReason');
    final expected = computeDigest(
      presetId: presetId,
      sessionId: sessionId,
      runtimeGeneration: runtimeGeneration,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      aiDisplayName: aiDisplayName,
      conversationId: conversationId,
      personaVersion: personaVersion,
      personaDigest: personaDigest,
      authGeneration: authGeneration,
      modelScope: modelScope,
    );
    if (expected != bindingDigest) {
      throw const FormatException('invalid_field: bindingDigest');
    }
    return AgentPresetBinding._(
      schemaVersion: schemaVersion,
      presetId: presetId,
      sessionId: sessionId,
      runtimeGeneration: runtimeGeneration,
      ownerAccountId: ownerAccountId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
      aiDisplayName: aiDisplayName,
      conversationId: conversationId,
      personaVersion: personaVersion,
      personaDigest: personaDigest,
      authGeneration: authGeneration,
      bindingDigest: bindingDigest,
      modelScope: modelScope,
      state: state,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs,
      retiredReason: retiredReason,
    );
  }

  /// Decodes a JSON string with [fromJson].
  factory AgentPresetBinding.fromJsonString(String source) {
    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('invalid AgentPresetBinding JSON');
    }
    return AgentPresetBinding.fromJson(decoded.cast<String, Object?>());
  }

  /// Canonical digest payload fields, in fixed key order. Optional keys are
  /// omitted when null. `state`, timestamps, `retiredReason` and
  /// `bindingDigest` are deliberately excluded.
  static String computeDigest({
    String presetId = JingyuPersonaPreset.presetId,
    String? sessionId,
    required int runtimeGeneration,
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String aiDisplayName,
    String? conversationId,
    required int personaVersion,
    required String personaDigest,
    required int authGeneration,
    required AgentModelScope modelScope,
  }) {
    final canonical = <String, Object?>{
      'schemaVersion': currentSchemaVersion,
      'presetId': presetId,
      'sessionId': ?sessionId,
      'runtimeGeneration': runtimeGeneration,
      'ownerAccountId': ownerAccountId,
      'aiProfileId': aiProfileId,
      'aiAccountId': aiAccountId,
      'aiDisplayName': aiDisplayName,
      'conversationId': ?conversationId,
      'personaVersion': personaVersion,
      'personaDigest': personaDigest,
      'authGeneration': authGeneration,
      'modelScope': modelScope.toJson(),
    };
    return sha256.convert(utf8.encode(jsonEncode(canonical))).toString();
  }

  final int schemaVersion;
  final String presetId;

  /// DSH session the binding applies to; null means the binding is keyed by
  /// `dsh:<aiProfileId>` until a session is imported.
  final String? sessionId;
  final int runtimeGeneration;
  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String aiDisplayName;
  final String? conversationId;
  final int personaVersion;
  final String personaDigest;
  final int authGeneration;
  final String bindingDigest;
  final AgentModelScope modelScope;
  final AgentPresetState state;
  final int createdAtMs;
  final int updatedAtMs;
  final String? retiredReason;

  bool get isUsable =>
      state == AgentPresetState.active || state == AgentPresetState.locked;
  bool get isTerminal =>
      state == AgentPresetState.retired || state == AgentPresetState.revoked;

  /// Registry key: the DSH session id, or `dsh:<aiProfileId>` before a session
  /// exists. Two AIs never share a key unless they deliberately share a
  /// session.
  String get key => sessionId ?? 'dsh:$aiProfileId';

  /// Returns a copy with a new state/timestamps. The [bindingDigest] is
  /// unchanged because state and timestamps are not part of the canonical
  /// identity payload.
  AgentPresetBinding transition({
    required AgentPresetState state,
    required int updatedAtMs,
    String? retiredReason,
    bool clearRetiredReason = false,
  }) {
    return AgentPresetBinding.fromJson(<String, Object?>{
      ...toJson(),
      'state': state.wire,
      'updatedAtMs': updatedAtMs,
      'retiredReason': clearRetiredReason ? null : retiredReason,
    });
  }

  /// Wire JSON: all required keys are always present; `sessionId`,
  /// `conversationId` and `retiredReason` are omitted when null.
  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': schemaVersion,
    'presetId': presetId,
    'sessionId': ?sessionId,
    'runtimeGeneration': runtimeGeneration,
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'aiDisplayName': aiDisplayName,
    'conversationId': ?conversationId,
    'personaVersion': personaVersion,
    'personaDigest': personaDigest,
    'authGeneration': authGeneration,
    'bindingDigest': bindingDigest,
    'modelScope': modelScope.toJson(),
    'state': state.wire,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
    'retiredReason': ?retiredReason,
  };

  @override
  bool operator ==(Object other) =>
      other is AgentPresetBinding &&
      schemaVersion == other.schemaVersion &&
      presetId == other.presetId &&
      sessionId == other.sessionId &&
      runtimeGeneration == other.runtimeGeneration &&
      ownerAccountId == other.ownerAccountId &&
      aiProfileId == other.aiProfileId &&
      aiAccountId == other.aiAccountId &&
      aiDisplayName == other.aiDisplayName &&
      conversationId == other.conversationId &&
      personaVersion == other.personaVersion &&
      personaDigest == other.personaDigest &&
      authGeneration == other.authGeneration &&
      bindingDigest == other.bindingDigest &&
      modelScope == other.modelScope &&
      state == other.state &&
      createdAtMs == other.createdAtMs &&
      updatedAtMs == other.updatedAtMs &&
      retiredReason == other.retiredReason;

  @override
  int get hashCode => Object.hashAll(<Object?>[
    schemaVersion,
    presetId,
    sessionId,
    runtimeGeneration,
    ownerAccountId,
    aiProfileId,
    aiAccountId,
    aiDisplayName,
    conversationId,
    personaVersion,
    personaDigest,
    authGeneration,
    bindingDigest,
    modelScope,
    state,
    createdAtMs,
    updatedAtMs,
    retiredReason,
  ]);

  @override
  String toString() =>
      'AgentPresetBinding(preset: $presetId, ai: $aiProfileId, '
      'persona: v$personaVersion, authGen: $authGeneration, '
      'state: ${state.wire}, digest: ${bindingDigest.substring(0, 12)}…)';
}

/// Per-session binding lock ledger.
///
/// Lifecycle: `bind` (before import) → `lockForTurn` (first turn, pending /
/// active → locked) → `retireStale` / `retire` / `revokeAccount` (terminal).
/// Same key + same digest is idempotent; a different digest is only accepted
/// before the lock and only with a strictly newer `authGeneration`. Retired and
/// revoked generations are never reusable, even with the same digest.
final class AgentPresetLockRegistry {
  AgentPresetLockRegistry({
    Clock clock = const SystemClock(),
    this.maxRetained = 128,
  }) : _clock = clock;

  final Clock _clock;
  final int maxRetained;

  final Map<String, AgentPresetBinding> _current =
      <String, AgentPresetBinding>{};
  final List<AgentPresetBinding> _retired = <AgentPresetBinding>[];

  int _now(int? nowMs) => nowMs ?? _clock.now().toUtc().millisecondsSinceEpoch;

  int _monotonic(int previous, int nowMs) =>
      nowMs < previous ? previous : nowMs;

  /// Current bindings (one per key). Retired/revoked records remain here until
  /// replaced by a newer generation so callers can observe `canContinue ==
  /// false`.
  List<AgentPresetBinding> get bindings =>
      List<AgentPresetBinding>.unmodifiable(_current.values);

  /// Every binding that was superseded, retired or revoked, in order.
  List<AgentPresetBinding> get retiredBindings =>
      List<AgentPresetBinding>.unmodifiable(_retired);

  /// Binds material before the session is imported. Returns the effective
  /// stored binding (idempotent for the same digest).
  AgentPresetBinding bind(AgentPresetBinding binding) {
    if (binding.presetId != JingyuPersonaPreset.presetId) {
      throw const AgentPresetBindingConflict(
        AgentPresetConflictReason.invalidBinding,
        detail: 'presetId',
      );
    }
    if (binding.state == AgentPresetState.retired) {
      throw const AgentPresetBindingConflict(AgentPresetConflictReason.retired);
    }
    if (binding.state == AgentPresetState.revoked) {
      throw const AgentPresetBindingConflict(AgentPresetConflictReason.revoked);
    }
    final key = binding.key;
    final existing = _current[key];
    if (existing == null) {
      _store(key, binding);
      return binding;
    }
    if (existing.bindingDigest == binding.bindingDigest) {
      // Idempotent re-bind. Keep the stronger state; never downgrade a lock.
      if (existing.state == AgentPresetState.retired) {
        throw const AgentPresetBindingConflict(
          AgentPresetConflictReason.retired,
        );
      }
      if (existing.state == AgentPresetState.revoked) {
        throw const AgentPresetBindingConflict(
          AgentPresetConflictReason.revoked,
        );
      }
      final effective = _maxState(existing.state, binding.state);
      if (effective == existing.state) return existing;
      final updated = existing.transition(
        state: effective,
        updatedAtMs: _monotonic(existing.updatedAtMs, binding.updatedAtMs),
      );
      _store(key, updated);
      return updated;
    }
    // Different digest: the binding identity/persona/authorization changed.
    if (existing.state == AgentPresetState.locked) {
      throw const AgentPresetBindingConflict(
        AgentPresetConflictReason.lockedBinding,
        detail: 'retire the locked binding before rebinding',
      );
    }
    if (binding.authGeneration <= existing.authGeneration) {
      throw const AgentPresetBindingConflict(
        AgentPresetConflictReason.staleGeneration,
        detail: 'rebinding requires a strictly newer authGeneration',
      );
    }
    _retired.add(
      existing.transition(
        state: AgentPresetState.retired,
        updatedAtMs: _monotonic(existing.updatedAtMs, binding.updatedAtMs),
        retiredReason: 'superseded',
      ),
    );
    _store(key, binding);
    return binding;
  }

  /// Locks the binding on the first `turn/start`. [sessionId] is the DSH
  /// session id, or `dsh:<aiProfileId>` for a binding without a session.
  AgentPresetBinding lockForTurn(String sessionId, {int? nowMs}) {
    final existing = _current[sessionId];
    if (existing == null) {
      throw const AgentPresetBindingConflict(
        AgentPresetConflictReason.notBound,
        detail: 'bind material before importing the session',
      );
    }
    switch (existing.state) {
      case AgentPresetState.pending:
      case AgentPresetState.active:
        final updated = existing.transition(
          state: AgentPresetState.locked,
          updatedAtMs: _monotonic(existing.updatedAtMs, _now(nowMs)),
        );
        _store(sessionId, updated);
        return updated;
      case AgentPresetState.locked:
        return existing;
      case AgentPresetState.retired:
        throw const AgentPresetBindingConflict(
          AgentPresetConflictReason.retired,
        );
      case AgentPresetState.revoked:
        throw const AgentPresetBindingConflict(
          AgentPresetConflictReason.revoked,
        );
    }
  }

  /// Retires every current binding matching the given stale identity
  /// selectors. Callers pass the *old* values (e.g. the previous persona
  /// version or auth generation) to force a new generation before rebinding.
  /// A null selector matches any value.
  List<AgentPresetBinding> retireStale({
    required String ownerAccountId,
    String? aiAccountId,
    String? aiProfileId,
    int? personaVersion,
    int? authGeneration,
    String? reason,
    int? nowMs,
  }) {
    final now = _now(nowMs);
    final retired = <AgentPresetBinding>[];
    for (final key in _current.keys.toList()) {
      final current = _current[key]!;
      if (current.ownerAccountId != ownerAccountId) continue;
      if (aiAccountId != null && current.aiAccountId != aiAccountId) continue;
      if (aiProfileId != null && current.aiProfileId != aiProfileId) continue;
      if (personaVersion != null && current.personaVersion != personaVersion) {
        continue;
      }
      if (authGeneration != null && current.authGeneration != authGeneration) {
        continue;
      }
      if (current.state != AgentPresetState.pending &&
          current.state != AgentPresetState.active &&
          current.state != AgentPresetState.locked) {
        continue;
      }
      final updated = current.transition(
        state: AgentPresetState.retired,
        updatedAtMs: _monotonic(current.updatedAtMs, now),
        retiredReason: reason ?? 'stale',
      );
      _retired.add(updated);
      _store(key, updated);
      retired.add(updated);
    }
    return retired;
  }

  /// Retires one binding by key/session id. Returns the retired binding, or
  /// null when there is no binding or it is already terminal.
  AgentPresetBinding? retire(
    String sessionId, {
    String reason = 'retired',
    int? nowMs,
  }) {
    final current = _current[sessionId];
    if (current == null) return null;
    if (current.state == AgentPresetState.retired ||
        current.state == AgentPresetState.revoked) {
      return null;
    }
    final updated = current.transition(
      state: AgentPresetState.retired,
      updatedAtMs: _monotonic(current.updatedAtMs, _now(nowMs)),
      retiredReason: reason,
    );
    _retired.add(updated);
    _store(sessionId, updated);
    return updated;
  }

  /// Revokes every binding belonging to [account] (owner account id or AI
  /// account id). Revoked bindings can never continue; a later bind must use a
  /// strictly newer `authGeneration`. Returns the revoked bindings.
  List<AgentPresetBinding> revokeAccount(String account, {int? nowMs}) {
    final now = _now(nowMs);
    final revoked = <AgentPresetBinding>[];
    for (final key in _current.keys.toList()) {
      final current = _current[key]!;
      if (current.ownerAccountId != account && current.aiAccountId != account) {
        continue;
      }
      if (current.state == AgentPresetState.revoked) continue;
      final updated = current.transition(
        state: AgentPresetState.revoked,
        updatedAtMs: _monotonic(current.updatedAtMs, now),
        retiredReason: 'account_revoked',
      );
      _retired.add(updated);
      _store(key, updated);
      revoked.add(updated);
    }
    return revoked;
  }

  /// Current binding for a session key (including retired/revoked records), or
  /// null when nothing was bound.
  AgentPresetBinding? current(String sessionId) => _current[sessionId];

  /// Current binding matching [binding]'s key.
  AgentPresetBinding? currentForBinding(AgentPresetBinding binding) =>
      _current[binding.key];

  bool isBound(String sessionId) => _current.containsKey(sessionId);

  bool isLocked(String sessionId) =>
      _current[sessionId]?.state == AgentPresetState.locked;

  /// Whether the current generation for [sessionId] may still serve turns: a
  /// pending binding can still be imported and locked, active/locked ones can
  /// serve; retired/revoked generations can never continue.
  bool canContinue(String sessionId) {
    final current = _current[sessionId];
    if (current == null) return false;
    return current.state == AgentPresetState.pending ||
        current.state == AgentPresetState.active ||
        current.state == AgentPresetState.locked;
  }

  /// Throws [AgentPresetBindingConflict] when nothing is bound for [sessionId].
  AgentPresetBinding requireBound(String sessionId) {
    final current = _current[sessionId];
    if (current == null) {
      throw const AgentPresetBindingConflict(
        AgentPresetConflictReason.notBound,
        detail: 'bind material before importing the session',
      );
    }
    return current;
  }

  void _store(String key, AgentPresetBinding binding) {
    _current.remove(key);
    _current[key] = binding;
    if (_current.length <= maxRetained) return;
    // Prefer evicting terminal records; never drop an active locked binding
    // unless every record is active.
    String? victim;
    for (final entry in _current.entries) {
      if (entry.key == key) continue;
      if (entry.value.isTerminal) {
        victim = entry.key;
        break;
      }
    }
    victim ??= _current.keys.firstWhere((candidate) => candidate != key);
    _current.remove(victim);
  }

  static AgentPresetState _maxState(AgentPresetState a, AgentPresetState b) {
    int rank(AgentPresetState s) => switch (s) {
      AgentPresetState.pending => 0,
      AgentPresetState.active => 1,
      AgentPresetState.locked => 2,
      AgentPresetState.retired => 3,
      AgentPresetState.revoked => 4,
    };
    return rank(a) >= rank(b) ? a : b;
  }
}

// -----------------------------------------------------------------------------
// Strict JSON helpers
// -----------------------------------------------------------------------------

String _stringField(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || value.trim().isEmpty) {
    throw FormatException('invalid_field: $key');
  }
  if (value.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
    throw FormatException('invalid_field: $key');
  }
  return value;
}

String? _optionalStringField(Map<String, Object?> json, String key) {
  if (!json.containsKey(key) || json[key] == null) return null;
  return _stringField(json, key);
}

int _intField(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! int || value < 0) {
    throw FormatException('invalid_field: $key');
  }
  return value;
}

final RegExp _digestPattern = RegExp(r'^[0-9a-f]{64}$');

String _digestField(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! String || !_digestPattern.hasMatch(value)) {
    throw FormatException('invalid_field: $key');
  }
  return value;
}

List<String> _stringList(Map<String, Object?> json, String key) {
  final value = json[key];
  if (value is! List) throw FormatException('invalid_field: $key');
  final result = <String>[];
  for (final item in value) {
    if (item is! String || item.trim().isEmpty) {
      throw FormatException('invalid_field: $key');
    }
    result.add(item);
  }
  return result;
}

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
