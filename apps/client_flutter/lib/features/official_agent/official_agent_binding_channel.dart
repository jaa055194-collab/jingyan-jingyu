/// Wire contract for the R3/G3a runtime-layer agent binding delivery
/// (`jingyu/official_runtime`: `bindAgentMaterial` / `revokeAgentBinding`).
///
/// This library is pure Dart (no Flutter imports), so the strict codec and the
/// delivery wrapper can be unit-tested without a platform channel. It mirrors
/// the Kotlin side (`OfficialAgentBindingModels.kt`) and the
/// `AgentPresetBinding` JSON shape from `package:jingyu_core/agent_preset.dart`.
///
/// Security:
///  - `persona.prompt` is internal material. It only travels inside the
///    `material` JSON string passed to `MethodChannel`; it is never logged,
///    emitted on a status stream, or written into an exception/receipt. The
///    related `toString()` implementations redact it.
///  - No token, credential or host path is part of this payload; the codec adds
///    nothing beyond the fields defined by DESIGN.md.
///  - Unknown additive fields are ignored at every level. Missing required
///    fields, wrong types, unknown enum values, unsupported presets/schemas and
///    inconsistent material fail with [FormatException] naming the field, not
///    echoing the payload value.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/request_time.dart';

/// Fixed identifiers of the R3/G3a binding delivery contract.
abstract final class OfficialAgentBindingContract {
  /// The only preset this contract delivers; any other id is invalid material.
  static const String presetId = 'jingyu-persona';

  /// Supported material and binding schema version.
  static const int schemaVersion = 1;

  /// MethodChannel methods on `jingyu/official_runtime`.
  static const String bindMethod = 'bindAgentMaterial';
  static const String revokeMethod = 'revokeAgentBinding';

  /// MethodChannel argument keys.
  static const String materialArg = 'material';
  static const String accountArg = 'account';
  static const String aiIdArg = 'aiId';
}

/// Stable machine-readable reason codes. Receipts carry only these codes (or
/// `runtime_unavailable` for anything unknown), never free-form text.
abstract final class OfficialAgentBindingReason {
  /// The runtime is not RUNNING; nothing can be bound.
  static const String engineNotRunning = 'engine_not_running';

  /// Requested account is empty or differs from the running instance's account,
  /// or `binding.ownerAccountId` differs from it.
  static const String accountMismatch = 'account_mismatch';

  /// Material is structurally valid but violates the delivery contract.
  static const String invalidMaterial = 'invalid_material';

  /// A revoked, superseded or already-consumed authGeneration was replayed.
  static const String staleGeneration = 'stale_generation';

  /// No native driver is injected (or it failed/declined without a reason).
  static const String runtimeUnavailable = 'runtime_unavailable';

  static const Set<String> all = <String>{
    engineNotRunning,
    accountMismatch,
    invalidMaterial,
    staleGeneration,
    runtimeUnavailable,
  };
}

/// `AgentPresetBinding.state` wire values.
enum OfficialAgentBindingState {
  pending('pending'),
  active('active'),
  locked('locked'),
  retired('retired'),
  revoked('revoked');

  const OfficialAgentBindingState(this.wire);

  final String wire;

  static OfficialAgentBindingState parse(String value) {
    for (final state in values) {
      if (state.wire == value) return state;
    }
    _invalid('binding.state');
  }
}

/// `memorySource.kind` wire values (evidence contents stay in core).
enum OfficialAgentMemoryKind {
  none('none'),
  ownerRecallAuthorized('ownerRecallAuthorized');

  const OfficialAgentMemoryKind(this.wire);

  final String wire;

  static OfficialAgentMemoryKind parse(String value) {
    for (final kind in values) {
      if (kind.wire == value) return kind;
    }
    _invalid('memorySource.kind');
  }
}

/// Model scope carried inside the binding (`{providers, models, restricted}`).
/// The preset contract fixes `restricted: true`; the lists may be empty.
class OfficialAgentModelScope {
  const OfficialAgentModelScope({
    required this.providers,
    required this.models,
    required this.restricted,
  });

  final List<String> providers;
  final List<String> models;
  final bool restricted;

  factory OfficialAgentModelScope.fromJson(Object? raw) {
    final map = _object(raw, 'binding.modelScope');
    final providers = _stringList(map, 'providers', 'binding.modelScope');
    final models = _stringList(map, 'models', 'binding.modelScope');
    final restricted = _bool(map, 'restricted', 'binding.modelScope');
    if (!restricted) _invalid('binding.modelScope.restricted');
    for (final provider in providers) {
      if (!_nonEmptyText(provider)) _invalid('binding.modelScope.providers');
    }
    for (final model in models) {
      if (!_nonEmptyText(model)) _invalid('binding.modelScope.models');
    }
    return OfficialAgentModelScope(
      providers: List<String>.unmodifiable(providers),
      models: List<String>.unmodifiable(models),
      restricted: true,
    );
  }

  Map<String, Object?> toJson() {
    if (!restricted) _invalid('binding.modelScope.restricted');
    for (final provider in providers) {
      if (!_nonEmptyText(provider)) _invalid('binding.modelScope.providers');
    }
    for (final model in models) {
      if (!_nonEmptyText(model)) _invalid('binding.modelScope.models');
    }
    return <String, Object?>{
      'providers': List<String>.unmodifiable(providers),
      'models': List<String>.unmodifiable(models),
      'restricted': true,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentModelScope &&
      other.restricted == restricted &&
      _listEquals(other.providers, providers) &&
      _listEquals(other.models, models);

  @override
  int get hashCode =>
      Object.hash(Object.hashAll(providers), Object.hashAll(models), restricted);

  @override
  String toString() =>
      'OfficialAgentModelScope(providers: $providers, models: $models, restricted: $restricted)';
}

/// The fixed `jingyu-persona` preset reference in the material. Structural
/// codec only; the material-level delivery check rejects any other id or flag.
class OfficialAgentPresetRef {
  const OfficialAgentPresetRef({
    required this.id,
    required this.interpolate,
    required this.complete,
  });

  final String id;
  final bool interpolate;
  final bool complete;

  factory OfficialAgentPresetRef.fromJson(Object? raw) {
    final map = _object(raw, 'preset');
    return OfficialAgentPresetRef(
      id: _string(map, 'id', 'preset'),
      interpolate: _bool(map, 'interpolate', 'preset'),
      complete: _bool(map, 'complete', 'preset'),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'interpolate': interpolate,
    'complete': complete,
  };

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentPresetRef &&
      other.id == id &&
      other.interpolate == interpolate &&
      other.complete == complete;

  @override
  int get hashCode => Object.hash(id, interpolate, complete);

  @override
  String toString() =>
      'OfficialAgentPresetRef(id: $id, interpolate: $interpolate, complete: $complete)';
}

/// Whitelist-projected persona material. [prompt] is internal: [toString]
/// redacts it so an accidental log/interpolation never prints persona text.
class OfficialAgentPersonaMaterial {
  const OfficialAgentPersonaMaterial({
    required this.version,
    required this.digest,
    required this.prompt,
  });

  final int version;

  /// sha256 (lowercase hex) of the persona material; must equal
  /// `binding.personaDigest`.
  final String digest;

  /// Internal prompt text; carried verbatim (braces are never interpolated).
  final String prompt;

  factory OfficialAgentPersonaMaterial.fromJson(Object? raw) {
    final map = _object(raw, 'persona');
    return OfficialAgentPersonaMaterial(
      version: _int(map, 'version', 'persona'),
      digest: _string(map, 'digest', 'persona'),
      prompt: _string(map, 'prompt', 'persona'),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'version': version,
    'digest': digest,
    'prompt': prompt,
  };

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentPersonaMaterial &&
      other.version == version &&
      other.digest == digest &&
      other.prompt == prompt;

  @override
  int get hashCode => Object.hash(version, digest, prompt);

  @override
  String toString() =>
      'OfficialAgentPersonaMaterial(version: $version, digest: $digest, prompt: <redacted>)';
}

/// `AgentPresetBinding.toJson()` decoded and validated with the same invariants
/// as core's `AgentPresetBinding` (schema/preset fixed, non-empty ids, sha256
/// digests, non-negative counters, restricted model scope). Nullable keys
/// (`sessionId`, `conversationId`, `retiredReason`) accept absent or null and
/// are omitted when null on output, matching core.
class OfficialAgentBinding {
  const OfficialAgentBinding({
    required this.schemaVersion,
    required this.presetId,
    this.sessionId,
    required this.runtimeGeneration,
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.aiDisplayName,
    this.conversationId,
    required this.personaVersion,
    required this.personaDigest,
    required this.authGeneration,
    required this.bindingDigest,
    required this.modelScope,
    required this.state,
    required this.createdAtMs,
    required this.updatedAtMs,
    this.retiredReason,
  });

  final int schemaVersion;
  final String presetId;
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
  final OfficialAgentModelScope modelScope;
  final OfficialAgentBindingState state;
  final int createdAtMs;
  final int updatedAtMs;
  final String? retiredReason;

  factory OfficialAgentBinding.fromJson(Object? raw) {
    final map = _object(raw, 'binding');
    final binding = OfficialAgentBinding(
      schemaVersion: _int(map, 'schemaVersion', 'binding'),
      presetId: _string(map, 'presetId', 'binding'),
      sessionId: _optionalString(map, 'sessionId', 'binding'),
      runtimeGeneration: _int(map, 'runtimeGeneration', 'binding'),
      ownerAccountId: _string(map, 'ownerAccountId', 'binding'),
      aiProfileId: _string(map, 'aiProfileId', 'binding'),
      aiAccountId: _string(map, 'aiAccountId', 'binding'),
      aiDisplayName: _string(map, 'aiDisplayName', 'binding'),
      conversationId: _optionalString(map, 'conversationId', 'binding'),
      personaVersion: _int(map, 'personaVersion', 'binding'),
      personaDigest: _string(map, 'personaDigest', 'binding'),
      authGeneration: _int(map, 'authGeneration', 'binding'),
      bindingDigest: _string(map, 'bindingDigest', 'binding'),
      modelScope: OfficialAgentModelScope.fromJson(map['modelScope']),
      state: OfficialAgentBindingState.parse(_string(map, 'state', 'binding')),
      createdAtMs: _int(map, 'createdAtMs', 'binding'),
      updatedAtMs: _int(map, 'updatedAtMs', 'binding'),
      retiredReason: _optionalString(map, 'retiredReason', 'binding'),
    );
    binding._validate();
    return binding;
  }

  Map<String, Object?> toJson() {
    _validate();
    return _wireJson();
  }

  /// The wire map without validation; [toJson] and the canonical digest check
  /// share it so the digest is always computed over exactly what is sent.
  Map<String, Object?> _wireJson() => <String, Object?>{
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

  void _validate() {
    if (schemaVersion != OfficialAgentBindingContract.schemaVersion) {
      _invalid('binding.schemaVersion');
    }
    if (presetId != OfficialAgentBindingContract.presetId) {
      _invalid('binding.presetId');
    }
    if (sessionId != null && !_nonEmptyText(sessionId!)) {
      _invalid('binding.sessionId');
    }
    if (runtimeGeneration < 0) _invalid('binding.runtimeGeneration');
    if (!_nonEmptyText(ownerAccountId)) _invalid('binding.ownerAccountId');
    if (!_nonEmptyText(aiProfileId)) _invalid('binding.aiProfileId');
    if (!_nonEmptyText(aiAccountId)) _invalid('binding.aiAccountId');
    if (!_nonEmptyText(aiDisplayName)) _invalid('binding.aiDisplayName');
    if (conversationId != null && !_nonEmptyText(conversationId!)) {
      _invalid('binding.conversationId');
    }
    if (personaVersion < 0) _invalid('binding.personaVersion');
    if (!_digestPattern.hasMatch(personaDigest)) {
      _invalid('binding.personaDigest');
    }
    if (authGeneration < 0) _invalid('binding.authGeneration');
    if (!_digestPattern.hasMatch(bindingDigest)) {
      _invalid('binding.bindingDigest');
    }
    if (!modelScope.restricted) _invalid('binding.modelScope.restricted');
    for (final provider in modelScope.providers) {
      if (!_nonEmptyText(provider)) _invalid('binding.modelScope.providers');
    }
    for (final model in modelScope.models) {
      if (!_nonEmptyText(model)) _invalid('binding.modelScope.models');
    }
    if (createdAtMs < 0) _invalid('binding.createdAtMs');
    if (updatedAtMs < 0) _invalid('binding.updatedAtMs');
    if (retiredReason != null && !_nonEmptyText(retiredReason!)) {
      _invalid('binding.retiredReason');
    }
    // Canonical bindingDigest: recompute through core's AgentPresetBinding over
    // exactly the wire fields (the shape checks above only prove 64 hex chars).
    // A stale/tampered bindingDigest or any field changed without its digest is
    // rejected; core's message names only a field, never a payload value.
    try {
      AgentPresetBinding.fromJson(_wireJson());
    } on FormatException catch (error) {
      if (error.message.contains('bindingDigest')) {
        _invalid('binding.bindingDigest');
      }
      _invalid('binding');
    } catch (_) {
      _invalid('binding');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentBinding &&
      other.schemaVersion == schemaVersion &&
      other.presetId == presetId &&
      other.sessionId == sessionId &&
      other.runtimeGeneration == runtimeGeneration &&
      other.ownerAccountId == ownerAccountId &&
      other.aiProfileId == aiProfileId &&
      other.aiAccountId == aiAccountId &&
      other.aiDisplayName == aiDisplayName &&
      other.conversationId == conversationId &&
      other.personaVersion == personaVersion &&
      other.personaDigest == personaDigest &&
      other.authGeneration == authGeneration &&
      other.bindingDigest == bindingDigest &&
      other.modelScope == modelScope &&
      other.state == state &&
      other.createdAtMs == createdAtMs &&
      other.updatedAtMs == updatedAtMs &&
      other.retiredReason == retiredReason;

  @override
  int get hashCode => Object.hash(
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
  );

  @override
  String toString() =>
      'OfficialAgentBinding(preset: $presetId, session: $sessionId, '
      'runtimeGen: $runtimeGeneration, owner: $ownerAccountId, '
      'ai: $aiProfileId/$aiAccountId/$aiDisplayName, conversation: $conversationId, '
      'persona: $personaVersion/$personaDigest, authGen: $authGeneration, '
      'digest: $bindingDigest, state: ${state.wire})';
}

/// Memory source annotation; carries no memory contents.
class OfficialAgentMemorySource {
  const OfficialAgentMemorySource({required this.kind, required this.revision});

  final OfficialAgentMemoryKind kind;
  final int revision;

  factory OfficialAgentMemorySource.fromJson(Object? raw) {
    final map = _object(raw, 'memorySource');
    final kind = OfficialAgentMemoryKind.parse(
      _string(map, 'kind', 'memorySource'),
    );
    final revision = _int(map, 'revision', 'memorySource');
    return OfficialAgentMemorySource(kind: kind, revision: revision)
      .._validate();
  }

  Map<String, Object?> toJson() {
    _validate();
    return <String, Object?>{'kind': kind.wire, 'revision': revision};
  }

  void _validate() {
    if (revision < 0) _invalid('memorySource.revision');
    if (kind == OfficialAgentMemoryKind.none && revision != 0) {
      _invalid('memorySource.revision');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentMemorySource &&
      other.kind == kind &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(kind, revision);

  @override
  String toString() =>
      'OfficialAgentMemorySource(kind: ${kind.wire}, revision: $revision)';
}

/// Complete `material` payload of `bindAgentMaterial` (see DESIGN.md).
///
/// Delivery invariants enforced by [toJson]/[fromJson]/[encode]/[decode]:
///  - `schemaVersion == 1`;
///  - `preset` is `jingyu-persona` with `interpolate: false`, `complete: true`;
///  - `binding.state` is `active` or `pending`;
///  - `persona.version` / `persona.digest` equal `binding.personaVersion` /
///    `binding.personaDigest`.
/// Runtime-dependent checks (`engine_not_running`, `account_mismatch`,
/// `stale_generation`, driver availability) are decided by the Kotlin bridge
/// and surface as a receipt, never as a local decode failure.
class OfficialAgentMaterial {
  const OfficialAgentMaterial({
    required this.account,
    required this.binding,
    required this.preset,
    required this.persona,
    required this.time,
    required this.memorySource,
    this.schemaVersion = OfficialAgentBindingContract.schemaVersion,
  });

  final int schemaVersion;

  /// Owner account the material is delivered for; the bridge requires it to be
  /// the running instance's account.
  final String account;
  final OfficialAgentBinding binding;
  final OfficialAgentPresetRef preset;
  final OfficialAgentPersonaMaterial persona;

  /// T1 snapshot; the only time source the runtime may inject for this request.
  final RequestTimeSnapshot time;
  final OfficialAgentMemorySource memorySource;

  factory OfficialAgentMaterial.fromJson(Object? raw) {
    final map = _object(raw, 'material');
    final material = OfficialAgentMaterial(
      schemaVersion: _int(map, 'schemaVersion', 'material'),
      account: _string(map, 'account', 'material'),
      binding: OfficialAgentBinding.fromJson(map['binding']),
      preset: OfficialAgentPresetRef.fromJson(map['preset']),
      persona: OfficialAgentPersonaMaterial.fromJson(map['persona']),
      time: _decodeTime(_object(map['time'], 'time')),
      memorySource: OfficialAgentMemorySource.fromJson(map['memorySource']),
    );
    material._validateDelivery();
    return material;
  }

  Map<String, Object?> toJson() {
    _validateDelivery();
    return <String, Object?>{
      'schemaVersion': schemaVersion,
      'account': account,
      'binding': binding.toJson(),
      'preset': preset.toJson(),
      'persona': persona.toJson(),
      'time': time.toJson(),
      'memorySource': memorySource.toJson(),
    };
  }

  /// Wire JSON string. The only place the material is serialized; callers pass
  /// it directly to the `MethodChannel` and must not log it.
  String encode() => jsonEncode(toJson());

  /// Decodes one wire JSON string. Malformed JSON, missing/wrong-typed fields
  /// and invalid delivery invariants all throw [FormatException].
  static OfficialAgentMaterial decode(String source) {
    final dynamic decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException {
      throw const FormatException('invalid material field: material');
    }
    if (decoded is! Map) {
      throw const FormatException('invalid material field: material');
    }
    return OfficialAgentMaterial.fromJson(decoded);
  }

  void _validateDelivery() {
    if (schemaVersion != OfficialAgentBindingContract.schemaVersion) {
      _invalid('material.schemaVersion');
    }
    if (preset.id != OfficialAgentBindingContract.presetId) {
      _invalid('preset.id');
    }
    if (preset.interpolate) _invalid('preset.interpolate');
    if (!preset.complete) _invalid('preset.complete');
    // Validates every binding field AND the canonical bindingDigest through
    // core's AgentPresetBinding, so a field changed without recomputing its
    // digest (or a forged bindingDigest) is rejected even on the encode path.
    binding._validate();
    if (binding.state != OfficialAgentBindingState.active &&
        binding.state != OfficialAgentBindingState.pending) {
      _invalid('binding.state');
    }
    if (persona.version < 0) _invalid('persona.version');
    if (binding.personaVersion != persona.version) {
      _invalid('persona.version');
    }
    if (binding.personaDigest != persona.digest) {
      _invalid('persona.digest');
    }
    // Integrity of the persona material: the digest must be the SHA-256 of the
    // exact UTF-8 prompt. This closes the same-generation prompt-swap hole
    // (per-version/digest checks alone never look at the prompt bytes).
    if (sha256.convert(utf8.encode(persona.prompt)).toString() !=
        persona.digest) {
      _invalid('persona.digest');
    }
  }

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentMaterial &&
      other.schemaVersion == schemaVersion &&
      other.account == account &&
      other.binding == binding &&
      other.preset == preset &&
      other.persona == persona &&
      other.time.snapshotId == time.snapshotId &&
      other.memorySource == memorySource;

  @override
  int get hashCode => Object.hash(
    schemaVersion,
    account,
    binding,
    preset,
    persona,
    time.snapshotId,
    memorySource,
  );

  /// Redacts persona text: only ids, counts and digests are printable.
  @override
  String toString() =>
      'OfficialAgentMaterial(account: $account, preset: ${preset.id}, '
      'binding: ${binding.aiProfileId}/${binding.authGeneration}/${binding.bindingDigest}, '
      'state: ${binding.state.wire}, time: ${time.snapshotId}, '
      'memorySource: ${memorySource.kind.wire}/${memorySource.revision})';
}

/// Receipt of `bindAgentMaterial` / `revokeAgentBinding`:
/// `{accepted, account, generation, bindingDigest?, reason?}`.
///
/// Strict decode: unknown additive fields are ignored; `accepted` must be a
/// bool, `account` a string, `generation` a non-negative int; `bindingDigest`
/// and `reason` are non-empty strings when present. A rejection
/// (`accepted=false`) must carry a reason and an acceptance must not, so a
/// failed delivery can never be mistaken for success. No field ever carries
/// persona text, tokens, paths or native exception text.
class OfficialAgentBindingReceipt {
  const OfficialAgentBindingReceipt({
    required this.accepted,
    required this.account,
    required this.generation,
    this.bindingDigest,
    this.reason,
  });

  final bool accepted;

  /// Echo of the requested account (trimmed), for correlation.
  final String account;

  /// Current run generation (`activeGeneration ?? generation`).
  final int generation;

  /// Present only on an accepted bind; revoke returns none.
  final String? bindingDigest;

  /// Stable [OfficialAgentBindingReason] code; present exactly on rejection.
  final String? reason;

  factory OfficialAgentBindingReceipt.fromMap(Object? raw) {
    final map = _object(raw, 'receipt');
    final accepted = map['accepted'];
    if (accepted is! bool) _invalid('receipt.accepted');
    final account = _string(map, 'account', 'receipt');
    final generation = _int(map, 'generation', 'receipt');
    if (generation < 0) _invalid('receipt.generation');
    final bindingDigest = _optionalString(map, 'bindingDigest', 'receipt');
    if (bindingDigest != null && bindingDigest.isEmpty) {
      _invalid('receipt.bindingDigest');
    }
    final reason = _optionalString(map, 'reason', 'receipt');
    if (reason != null && reason.isEmpty) _invalid('receipt.reason');
    if (accepted && reason != null) _invalid('receipt.reason');
    if (!accepted && reason == null) _invalid('receipt.reason');
    return OfficialAgentBindingReceipt(
      accepted: accepted,
      account: account,
      generation: generation,
      bindingDigest: bindingDigest,
      reason: reason,
    );
  }

  Map<String, Object?> toMap() => <String, Object?>{
    'accepted': accepted,
    'account': account,
    'generation': generation,
    'bindingDigest': ?bindingDigest,
    'reason': ?reason,
  };

  @override
  bool operator ==(Object other) =>
      other is OfficialAgentBindingReceipt &&
      other.accepted == accepted &&
      other.account == account &&
      other.generation == generation &&
      other.bindingDigest == bindingDigest &&
      other.reason == reason;

  @override
  int get hashCode =>
      Object.hash(accepted, account, generation, bindingDigest, reason);

  @override
  String toString() =>
      'OfficialAgentBindingReceipt(accepted: $accepted, account: $account, '
      'generation: $generation, bindingDigest: ${bindingDigest ?? '-'}, '
      'reason: ${reason ?? '-'})';
}

/// Invoker shape matching `OfficialRuntimeClient._invoke`: performs one
/// `MethodChannel` call, mapping `PlatformException`/`MissingPluginException`
/// into the client's `OfficialRuntimeException` before returning/throw-ing.
typedef OfficialRuntimeInvoker =
    Future<Object?> Function(String method, Map<String, Object?>? args);

/// Delivery wrapper for `bindAgentMaterial` / `revokeAgentBinding`.
///
/// It knows the wire argument shape, encodes material only at the last moment,
/// and validates the receipt (including correlation with the requested
/// account). Platform/missing-channel errors are propagated from [invoke]
/// untouched, so the client's existing `runtime_unavailable` mapping applies.
class OfficialAgentBindingChannel {
  const OfficialAgentBindingChannel({required this.invoke});

  /// Performs one `jingyu/official_runtime` call (usually
  /// `OfficialRuntimeClient._invoke`).
  final OfficialRuntimeInvoker invoke;

  /// Sends [material] to the private runtime driver and returns the strict
  /// receipt. A malformed/invalid material throws [FormatException] before any
  /// native call. An accepted receipt must carry `bindingDigest`; its `account`
  /// must echo the requested (trimmed) account.
  Future<OfficialAgentBindingReceipt> bindAgentMaterial(
    OfficialAgentMaterial material,
  ) async {
    final encoded = material.encode();
    final raw = await invoke(OfficialAgentBindingContract.bindMethod, <String, Object?>{
      OfficialAgentBindingContract.materialArg: encoded,
    });
    final receipt = OfficialAgentBindingReceipt.fromMap(raw);
    if (receipt.account != material.account.trim()) {
      throw const FormatException(
        'invalid material field: receipt.account does not match the request',
      );
    }
    if (receipt.accepted) {
      if (receipt.bindingDigest == null) {
        throw const FormatException(
          'invalid material field: accepted bind receipt must carry bindingDigest',
        );
      }
      // The runtime's acceptance must echo the exact canonical digest of the
      // material we sent; a mismatched acceptance is never a success.
      if (receipt.bindingDigest != material.binding.bindingDigest) {
        throw const FormatException(
          'invalid material field: receipt.bindingDigest does not match the request',
        );
      }
    }
    return receipt;
  }

  /// Revokes the bindings for [account] (only [aiId]'s when given; the bridge
  /// matches `aiProfileId` or `aiAccountId`). [aiId] is omitted when null; an
  /// explicit empty value is still sent so the bridge rejects it as `bad_args`
  /// instead of silently widening the revoke to all bindings.
  Future<OfficialAgentBindingReceipt> revokeAgentBinding({
    required String account,
    String? aiId,
  }) async {
    final raw = await invoke(
      OfficialAgentBindingContract.revokeMethod,
      <String, Object?>{
        OfficialAgentBindingContract.accountArg: account,
        OfficialAgentBindingContract.aiIdArg: ?aiId,
      },
    );
    final receipt = OfficialAgentBindingReceipt.fromMap(raw);
    if (receipt.account != account.trim()) {
      throw const FormatException(
        'invalid material field: receipt.account does not match the request',
      );
    }
    return receipt;
  }
}

// -----------------------------------------------------------------------------
// Strict decoding helpers.
//
// Error messages name the field path only; payload values (persona text,
// account ids, digests, native text) are never echoed into exceptions.
// -----------------------------------------------------------------------------

final RegExp _digestPattern = RegExp(r'^[0-9a-f]{64}$');
final RegExp _controlPattern = RegExp(r'[\x00-\x1f\x7f]');

Never _invalid(String field) =>
    throw FormatException('invalid material field: $field');

bool _nonEmptyText(String value) =>
    value.trim().isNotEmpty && !_controlPattern.hasMatch(value);

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Map<String, Object?> _object(Object? value, String field) {
  if (value is! Map) _invalid(field);
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) _invalid(field);
    out[key] = entry.value;
  }
  return out;
}

String _string(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value is! String) _invalid('$path.$key');
  return value;
}

String? _optionalString(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value == null) return null;
  if (value is! String) _invalid('$path.$key');
  return value;
}

bool _bool(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value is! bool) _invalid('$path.$key');
  return value;
}

int _int(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value is! int) _invalid('$path.$key');
  return value;
}

int? _optionalInt(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value == null) return null;
  if (value is! int) _invalid('$path.$key');
  return value;
}

List<String> _stringList(Map<String, Object?> map, String key, String path) {
  final value = map[key];
  if (value is! List) _invalid('$path.$key');
  final out = <String>[];
  for (final item in value) {
    if (item is! String) _invalid('$path.$key');
    out.add(item);
  }
  return out;
}

/// Decodes the T1 `time` section without letting a wrong-typed field surface as
/// a raw `TypeError` from the T1 codec. `RequestTimeSnapshot.fromJson` verifies
/// `snapshotId` against the canonical content; we additionally require the
/// derived fields (`localDate`, `localTime`, `weekday`, normalized zone/offset)
/// to match the rebuilt snapshot, so a tampered time projection is rejected.
RequestTimeSnapshot _decodeTime(Map<String, Object?> map) {
  final v = _int(map, 'v', 'time');
  if (v != 1) _invalid('time.v');
  _string(map, 'snapshotId', 'time');
  _string(map, 'scope', 'time');
  _string(map, 'requestId', 'time');
  _int(map, 'fixedAtMs', 'time');
  _optionalString(map, 'ianaZone', 'time');
  _optionalInt(map, 'utcOffsetMinutes', 'time');
  _optionalString(map, 'localDate', 'time');
  _optionalString(map, 'localTime', 'time');
  _optionalInt(map, 'weekday', 'time');
  final evidence = _string(map, 'timeZoneEvidence', 'time');
  if (!TimeZoneEvidence.values.any((item) => item.name == evidence)) {
    _invalid('time.timeZoneEvidence');
  }
  _optionalInt(map, 'historyCutoffSeq', 'time');
  _optionalInt(map, 'lastMessageAtMs', 'time');
  _optionalInt(map, 'lastDeliveredAtMs', 'time');
  _optionalInt(map, 'authorizationVersion', 'time');
  _optionalString(map, 'authorizationSource', 'time');

  final RequestTimeSnapshot snapshot;
  try {
    snapshot = RequestTimeSnapshot.fromJson(map);
  } on FormatException {
    rethrow;
  } catch (_) {
    _invalid('time');
  }
  final canonical = snapshot.toJson();
  for (final entry in canonical.entries) {
    if (map[entry.key] != entry.value) {
      _invalid('time.${entry.key}');
    }
  }
  // `weekday` is a derived projection that T1's toJson omits; accept absent
  // (matching T1 output) but never a conflicting explicit value.
  final rawWeekday = map['weekday'];
  if (rawWeekday != null && rawWeekday != snapshot.weekday) {
    _invalid('time.weekday');
  }
  return snapshot;
}
