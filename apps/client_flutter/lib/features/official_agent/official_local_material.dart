/// R3/G3a local agent material: offline profile archive, persona whitelist
/// projection, binding evidence ledger and the local request-time snapshot.
///
/// Pure Dart (no Flutter / platform imports) so the rules are unit-testable
/// and shared by the provider, tests and the future runtime binding delivery.
///
/// Security / honesty rules:
/// * The persona text is untrusted free text. It is stored literally, never
///   interpolated (a `{{...}}` card stays byte-identical) and never placed in
///   logs, error messages, `toString` output or evidence digests.
/// * Only the stable projection (`p0`/`p1`/`p2` + voice, life/proactive
///   stripped and reply pinned to "always", same semantics as the Android
///   direct-chat `privateAiPersonaPrompt`) enters the profile.
/// * `bindingDigest` is the local ledger evidence digest. It covers
///   owner/aiProfile/aiAccount/conversation/personaVersion/personaDigest/
///   grant/recall/agent-policy fields plus the canonical model authorization
///   scope digest (authorized `(providerId, modelId)` pairs), and deliberately
///   excludes `authGeneration`, display name, runtime generation, the selected
///   model route/revision and session target. It is NOT the PR2 runtime
///   `AgentPresetBinding` digest.
/// * Changing the authorized model pairs is an evidence change: the old
///   binding retires and the next sync allocates a new `authGeneration`.
///   Switching between two already-authorized models (or changing only the
///   selected route's `modelRevision`) does not change the evidence digest.
/// * `authGeneration` is a monotonic ledger generation: a generation is never
///   reused, neither across AIs nor across owners using the same store.
///   Bindings are keyed by `(ownerAccountId, aiAccountId)`; two AIs can be
///   active at the same time. Retiring one AI's binding never retires another
///   AI's binding; switching accounts/logout/account-level revocation retires
///   all of that owner's bindings.
/// * Time evidence is the shared T1 [RequestTimeSnapshot]; local time is only
///   derived from an explicit offset, never from the device time zone.
library;

// ignore_for_file: prefer_initializing_formals
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_model.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/request_time.dart';

/// Maps the client's [LocalModelScope] snapshot to the core [AgentModelScope]
/// used by the model authorization helpers.
AgentModelScope agentModelScopeForLocal(LocalModelScope? scope) =>
    AgentModelScope(
      providers: List<String>.unmodifiable(
        scope?.providers ?? const <String>[],
      ),
      models: List<String>.unmodifiable(scope?.models ?? const <String>[]),
      restricted: true,
    );

/// The only agent preset this client binds locally.
const String localAgentPresetId = 'jingyu-persona';

/// Stable source name written into the T1 snapshot for the binding generation.
const String localAgentAuthorizationSource = 'local_agent_binding';

/// Prefix of a locally generated AI profile id (used before the host profile
/// id is known).
const String localAgentProfileIdPrefix = 'local_';

/// Schema version of the persisted archive.
const int localAgentMaterialSchema = 1;

/// Engine rules of the direct-chat persona projection. Kept byte-identical to
/// `_directEngineRules` in `android_private_ai_route.dart` so the direct chat
/// and the local agent share one persona projection.
const String localAgentDirectEngineRules =
    '你是用户本人的 AI 伙伴。请保持下面的人格设定与说话方式，用自然的中文聊天。';

// ---------------------------------------------------------------------------
// Validation helpers
// ---------------------------------------------------------------------------

final RegExp _control = RegExp(r'[\x00-\x1f\x7f]');
final RegExp _digestPattern = RegExp(r'^[0-9a-f]{64}$');

bool _wellFormed(String text) {
  for (var i = 0; i < text.length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0xd800 && unit <= 0xdbff) {
      if (++i >= text.length) return false;
      final low = text.codeUnitAt(i);
      if (low < 0xdc00 || low > 0xdfff) return false;
    } else if (unit >= 0xdc00 && unit <= 0xdfff) {
      return false;
    }
  }
  return true;
}

bool _isId(String value, {int maxLength = 256}) =>
    value.isNotEmpty &&
    value.length <= maxLength &&
    value.trim() == value &&
    !_control.hasMatch(value) &&
    _wellFormed(value);

bool _isText(String value, {int maxLength = 512}) =>
    value.isNotEmpty &&
    value.length <= maxLength &&
    value.trim() == value &&
    _wellFormed(value);

bool _isDigest(String value) => _digestPattern.hasMatch(value);

String _sha256Hex(String text) => sha256.convert(utf8.encode(text)).toString();

/// Canonical JSON used by every digest in this file: object keys sorted
/// lexicographically, lists kept in order, no whitespace.
String _canonicalJson(Object? value) {
  Object? normalize(Object? item) {
    if (item is Map) {
      final keys = item.keys.map((key) => key.toString()).toList()..sort();
      return <String, Object?>{
        for (final key in keys) key: normalize(item[key]),
      };
    }
    if (item is List) return item.map(normalize).toList(growable: false);
    return item;
  }

  return jsonEncode(normalize(value));
}

String _digestOf(Object? value) => _sha256Hex(_canonicalJson(value));

String _requireString(Object? value, String field) {
  if (value is! String) throw FormatException('$field must be a string');
  return value;
}

int _requireInt(Object? value, String field) {
  if (value is! int) throw FormatException('$field must be an integer');
  return value;
}

bool _requireBool(Object? value, String field) {
  if (value is! bool) throw FormatException('$field must be a boolean');
  return value;
}

Map<String, Object?> _requireMap(Object? value, String field) {
  if (value is! Map) throw FormatException('$field must be an object');
  final out = <String, Object?>{};
  for (final entry in value.entries) {
    final key = entry.key;
    if (key is! String) throw FormatException('$field keys must be strings');
    out[key] = entry.value;
  }
  return out;
}

// ---------------------------------------------------------------------------
// Persona projection
// ---------------------------------------------------------------------------

/// Whitelist persona projection: `p0`/`p1`/`p2` + voice only.
///
/// Same semantics as the Android direct-chat `privateAiPersonaPrompt`:
/// * legacy cards (no `voice`) keep the exact three-line `P0/P1/P2` text;
/// * cards with a voice block use [PersonaPromptAssembler] with the neutral
///   engine rules, `life` and `proactive` removed and `reply` pinned to
///   "always" (the direct path always replies).
/// The result is literal text: `{`, `}`, `$` and `{{...}}` are never
/// evaluated or replaced.
String localAgentPersonaPrompt(
  Map<String, Map<String, String>> layers,
  PersonaCardV2? v2,
) {
  final p0 = layers['p0'];
  final p1 = layers['p1'];
  final p2 = layers['p2'];
  if (p0 == null || p1 == null || p2 == null) {
    throw const FormatException('persona p0/p1/p2 layers are required');
  }
  String line(String name, Map<String, String> layer) =>
      '$name：${layer.entries.map((entry) => '${entry.key}=${entry.value}').join('；')}';
  final legacy = [
    line('P0 核心', p0),
    line('P1 风格', p1),
    line('P2 情绪', p2),
  ].join('\n');
  final voice = v2?.voice;
  if (voice == null) return legacy;
  return const PersonaPromptAssembler().assemble(
    engineRules: localAgentDirectEngineRules,
    layers: <String, Map<String, String>>{'p0': p0, 'p1': p1, 'p2': p2},
    v2: PersonaCardV2(
      voice: voice,
      reply: const PersonaReplyV2(policy: ReplyPolicy.always),
    ),
  );
}

/// Builds the whitelist persona snapshot from a host persona card.
LocalPersonaSnapshot projectLocalPersona({
  required int version,
  required Map<String, Map<String, String>> layers,
  PersonaCardV2? v2,
}) => LocalPersonaSnapshot.fromText(
  version: version,
  text: localAgentPersonaPrompt(layers, v2),
);

// ---------------------------------------------------------------------------
// Persona snapshot
// ---------------------------------------------------------------------------

/// The projected persona text + version + UTF-8 SHA-256 digest.
///
/// The text is internal: [toString] never includes it and validation errors
/// never echo it.
final class LocalPersonaSnapshot {
  LocalPersonaSnapshot._({
    required this.version,
    required this.text,
    required this.digest,
  });

  factory LocalPersonaSnapshot.fromText({
    required int version,
    required String text,
  }) {
    if (version < 1) {
      throw const FormatException('persona version must be >= 1');
    }
    if (text.trim().isEmpty || text.length > 512 * 1024 || !_wellFormed(text)) {
      throw const FormatException('persona text is not usable');
    }
    return LocalPersonaSnapshot._(
      version: version,
      text: text,
      digest: _sha256Hex(text),
    );
  }

  factory LocalPersonaSnapshot.fromJson(Map<String, Object?> json) {
    final version = _requireInt(json['version'], 'persona.version');
    final text = _requireString(json['text'], 'persona.text');
    final digest = _requireString(json['digest'], 'persona.digest');
    final restored = LocalPersonaSnapshot.fromText(
      version: version,
      text: text,
    );
    if (restored.digest != digest) {
      throw const FormatException('persona digest mismatch');
    }
    return restored;
  }

  final int version;

  /// Projected persona text; internal only.
  final String text;

  /// SHA-256 (UTF-8) of [text].
  final String digest;

  Map<String, Object?> toJson() => <String, Object?>{
    'version': version,
    'text': text,
    'digest': digest,
  };

  @override
  bool operator ==(Object other) =>
      other is LocalPersonaSnapshot &&
      other.version == version &&
      other.digest == digest &&
      other.text == text;

  @override
  int get hashCode => Object.hash(version, digest, text);

  @override
  String toString() =>
      'LocalPersonaSnapshot(version: $version, digest: $digest)';
}

// ---------------------------------------------------------------------------
// Model scope
// ---------------------------------------------------------------------------

/// Optional model scope snapshot for the local binding.
///
/// * [providers] and [models] are parallel allow-lists: `providers[i]` and
///   `models[i]` form one authorized `(providerId, modelId)` pair. Two
///   independent lists never multiply into extra provider × model
///   combinations (see `agentModelScopePairs` in `jingyu_core`).
/// * [selected] is the currently selected model route record (backend,
///   provider, model, monotonic `modelRevision`, capabilities and a controlled
///   credential reference for BYOK). It is delivered to the model router; it
///   is not part of the runtime wire `modelScope` (which keeps the G3a
///   allow-list shape).
/// * The authorization pairs (not the selected route) are part of the binding
///   evidence digest: changing the authorized pairs retires the old binding and
///   allocates a new `authGeneration`; switching between already-authorized
///   models only bumps `modelRevision` (see `OfficialModelRouter`).
final class LocalModelScope {
  LocalModelScope({
    List<String> providers = const <String>[],
    List<String> models = const <String>[],
    this.restricted = true,
    this.selected,
  }) : providers = List<String>.unmodifiable(providers),
       models = List<String>.unmodifiable(models) {
    for (final value in [...this.providers, ...this.models]) {
      if (!_isText(value, maxLength: 256)) {
        throw const FormatException('model scope entry is invalid');
      }
    }
    if (!restricted) {
      throw const FormatException('model scope must stay restricted');
    }
  }

  factory LocalModelScope.fromJson(Map<String, Object?> json) {
    final providers = json['providers'];
    final models = json['models'];
    if (providers is! List || models is! List) {
      throw const FormatException('model scope lists are required');
    }
    final rawSelected = json['selected'];
    final selected = rawSelected == null
        ? null
        : AgentModelRoute.fromJson(
            _requireMap(rawSelected, 'modelScope.selected'),
          );
    return LocalModelScope(
      providers: [
        for (final value in providers) _requireString(value, 'providers[]'),
      ],
      models: [for (final value in models) _requireString(value, 'models[]')],
      restricted: json['restricted'] == null
          ? true
          : _requireBool(json['restricted'], 'modelScope.restricted'),
      selected: selected,
    );
  }

  final List<String> providers;
  final List<String> models;
  final bool restricted;

  /// The currently selected model route, or null while model selection is
  /// still pending.
  final AgentModelRoute? selected;

  LocalModelScope copyWith({
    List<String>? providers,
    List<String>? models,
    bool? restricted,
    AgentModelRoute? selected,
    bool clearSelected = false,
  }) => LocalModelScope(
    providers: providers ?? this.providers,
    models: models ?? this.models,
    restricted: restricted ?? this.restricted,
    selected: clearSelected ? null : (selected ?? this.selected),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'providers': providers,
    'models': models,
    'restricted': restricted,
    if (selected != null) 'selected': selected!.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is LocalModelScope &&
      other.restricted == restricted &&
      other.selected == selected &&
      _listEquals(other.providers, providers) &&
      _listEquals(other.models, models);

  @override
  int get hashCode => Object.hash(
    restricted,
    selected,
    Object.hashAll(providers),
    Object.hashAll(models),
  );
}

bool _listEquals(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Local profile
// ---------------------------------------------------------------------------

/// Device-local Agent profile. It can be minted offline (no host HTTP): the
/// AI profile id is derived locally until the host profile id is known.
final class LocalAgentProfile {
  LocalAgentProfile({
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.aiProfileId,
    required this.aiDisplayName,
    required this.persona,
    this.presetId = localAgentPresetId,
    this.modelScope,
  }) {
    if (!_isId(ownerAccountId) || !_isId(aiAccountId) || !_isId(aiProfileId)) {
      throw const FormatException('local agent profile identity is invalid');
    }
    if (!_isText(aiDisplayName) || aiDisplayName.length > 128) {
      throw const FormatException(
        'local agent profile display name is invalid',
      );
    }
    if (presetId != localAgentPresetId) {
      throw const FormatException('unsupported agent preset');
    }
  }

  /// Offline construction with a locally derived stable profile id.
  factory LocalAgentProfile.local({
    required String ownerAccountId,
    required String aiAccountId,
    required String aiDisplayName,
    required LocalPersonaSnapshot persona,
    String? aiProfileId,
    LocalModelScope? modelScope,
  }) => LocalAgentProfile(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    aiProfileId: aiProfileId ?? localProfileIdFor(ownerAccountId, aiAccountId),
    aiDisplayName: aiDisplayName,
    persona: persona,
    modelScope: modelScope,
  );

  /// Stable locally generated AI profile id (`local_` + 24 hex).
  static String localProfileIdFor(String ownerAccountId, String aiAccountId) {
    if (!_isId(ownerAccountId) || !_isId(aiAccountId)) {
      throw const FormatException('local agent profile identity is invalid');
    }
    final digest = _sha256Hex(
      'jingyu.local-agent.profile.v1\n$ownerAccountId\n$aiAccountId',
    );
    return '$localAgentProfileIdPrefix${digest.substring(0, 24)}';
  }

  final String ownerAccountId;
  final String aiAccountId;
  final String aiProfileId;
  final String aiDisplayName;
  final LocalPersonaSnapshot persona;
  final String presetId;
  final LocalModelScope? modelScope;

  /// True while [aiProfileId] is a locally generated placeholder.
  bool get hasLocalProfileId =>
      aiProfileId.startsWith(localAgentProfileIdPrefix);

  /// Fields that participate in identity evidence (display name is metadata
  /// and never forces a new generation; model authorization pairs are covered
  /// by the binding evidence digest instead, while the selected model route
  /// only bumps its `modelRevision`).
  late final String identityDigest = _digestOf(<String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiAccountId': aiAccountId,
    'aiProfileId': aiProfileId,
    'personaVersion': persona.version,
    'personaDigest': persona.digest,
  });

  LocalAgentProfile copyWith({
    String? aiProfileId,
    String? aiDisplayName,
    LocalPersonaSnapshot? persona,
    LocalModelScope? modelScope,
    bool clearModelScope = false,
  }) => LocalAgentProfile(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    aiProfileId: aiProfileId ?? this.aiProfileId,
    aiDisplayName: aiDisplayName ?? this.aiDisplayName,
    persona: persona ?? this.persona,
    presetId: presetId,
    modelScope: clearModelScope ? null : (modelScope ?? this.modelScope),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiAccountId': aiAccountId,
    'aiProfileId': aiProfileId,
    'aiDisplayName': aiDisplayName,
    'presetId': presetId,
    'persona': persona.toJson(),
    if (modelScope != null) 'modelScope': modelScope!.toJson(),
  };

  factory LocalAgentProfile.fromJson(Map<String, Object?> json) {
    final rawScope = json['modelScope'];
    return LocalAgentProfile(
      ownerAccountId: _requireString(json['ownerAccountId'], 'ownerAccountId'),
      aiAccountId: _requireString(json['aiAccountId'], 'aiAccountId'),
      aiProfileId: _requireString(json['aiProfileId'], 'aiProfileId'),
      aiDisplayName: _requireString(json['aiDisplayName'], 'aiDisplayName'),
      persona: LocalPersonaSnapshot.fromJson(
        _requireMap(json['persona'], 'persona'),
      ),
      presetId: json['presetId'] == null
          ? localAgentPresetId
          : _requireString(json['presetId'], 'presetId'),
      modelScope: rawScope == null
          ? null
          : LocalModelScope.fromJson(_requireMap(rawScope, 'modelScope')),
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LocalAgentProfile &&
      other.ownerAccountId == ownerAccountId &&
      other.aiAccountId == aiAccountId &&
      other.aiProfileId == aiProfileId &&
      other.aiDisplayName == aiDisplayName &&
      other.presetId == presetId &&
      other.persona == persona &&
      other.modelScope == modelScope;

  @override
  int get hashCode => Object.hash(
    ownerAccountId,
    aiAccountId,
    aiProfileId,
    aiDisplayName,
    presetId,
    persona,
    modelScope,
  );

  @override
  String toString() =>
      'LocalAgentProfile(owner: $ownerAccountId, aiAccount: $aiAccountId, '
      'aiProfile: $aiProfileId, name: $aiDisplayName, '
      'persona: ${persona.version}/${persona.digest.substring(0, 12)}…)';
}

// ---------------------------------------------------------------------------
// Local authorization snapshot
// ---------------------------------------------------------------------------

/// Local view of the grant/recall/policy evidence for one owner+AI.
///
/// Offline it is the persisted last-known/local authorization; online the
/// provider refreshes the grant fields from the live direct-consent state.
final class LocalAgentAuthorization {
  LocalAgentAuthorization({
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.grantEnabled,
    required this.grantRevision,
    this.conversationId,
    this.recallEnabled = false,
    this.recallRevision = 0,
    this.agentPolicyRevision = 0,
  }) {
    if (!_isId(ownerAccountId) || !_isId(aiAccountId)) {
      throw const FormatException('local authorization identity is invalid');
    }
    if (grantRevision < 0 || recallRevision < 0 || agentPolicyRevision < 0) {
      throw const FormatException('local authorization revision is invalid');
    }
    final conversation = conversationId;
    if (conversation != null && !_isId(conversation)) {
      throw const FormatException(
        'local authorization conversation is invalid',
      );
    }
  }

  /// Explicit local authorization decision for offline profile creation.
  factory LocalAgentAuthorization.local({
    required String ownerAccountId,
    required String aiAccountId,
    String? conversationId,
    bool grantEnabled = true,
    int grantRevision = 1,
    bool recallEnabled = false,
    int recallRevision = 0,
    int agentPolicyRevision = 0,
  }) => LocalAgentAuthorization(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    grantEnabled: grantEnabled,
    grantRevision: grantRevision,
    conversationId: conversationId,
    recallEnabled: recallEnabled,
    recallRevision: recallRevision,
    agentPolicyRevision: agentPolicyRevision,
  );

  final String ownerAccountId;
  final String aiAccountId;
  final bool grantEnabled;
  final int grantRevision;
  final String? conversationId;
  final bool recallEnabled;
  final int recallRevision;
  final int agentPolicyRevision;

  LocalAgentAuthorization copyWith({
    bool? grantEnabled,
    int? grantRevision,
    String? conversationId,
    bool clearConversation = false,
    bool? recallEnabled,
    int? recallRevision,
    int? agentPolicyRevision,
  }) => LocalAgentAuthorization(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    grantEnabled: grantEnabled ?? this.grantEnabled,
    grantRevision: grantRevision ?? this.grantRevision,
    conversationId: clearConversation
        ? null
        : (conversationId ?? this.conversationId),
    recallEnabled: recallEnabled ?? this.recallEnabled,
    recallRevision: recallRevision ?? this.recallRevision,
    agentPolicyRevision: agentPolicyRevision ?? this.agentPolicyRevision,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiAccountId': aiAccountId,
    'grantEnabled': grantEnabled,
    'grantRevision': grantRevision,
    'conversationId': conversationId,
    'recallEnabled': recallEnabled,
    'recallRevision': recallRevision,
    'agentPolicyRevision': agentPolicyRevision,
  };

  factory LocalAgentAuthorization.fromJson(
    Map<String, Object?> json,
  ) => LocalAgentAuthorization(
    ownerAccountId: _requireString(
      json['ownerAccountId'],
      'authorization.ownerAccountId',
    ),
    aiAccountId: _requireString(
      json['aiAccountId'],
      'authorization.aiAccountId',
    ),
    grantEnabled: _requireBool(
      json['grantEnabled'],
      'authorization.grantEnabled',
    ),
    grantRevision: _requireInt(
      json['grantRevision'],
      'authorization.grantRevision',
    ),
    conversationId: json['conversationId'] == null
        ? null
        : _requireString(
            json['conversationId'],
            'authorization.conversationId',
          ),
    recallEnabled: json['recallEnabled'] == null
        ? false
        : _requireBool(json['recallEnabled'], 'authorization.recallEnabled'),
    recallRevision: json['recallRevision'] == null
        ? 0
        : _requireInt(json['recallRevision'], 'authorization.recallRevision'),
    agentPolicyRevision: json['agentPolicyRevision'] == null
        ? 0
        : _requireInt(
            json['agentPolicyRevision'],
            'authorization.agentPolicyRevision',
          ),
  );

  @override
  bool operator ==(Object other) =>
      other is LocalAgentAuthorization &&
      other.ownerAccountId == ownerAccountId &&
      other.aiAccountId == aiAccountId &&
      other.grantEnabled == grantEnabled &&
      other.grantRevision == grantRevision &&
      other.conversationId == conversationId &&
      other.recallEnabled == recallEnabled &&
      other.recallRevision == recallRevision &&
      other.agentPolicyRevision == agentPolicyRevision;

  @override
  int get hashCode => Object.hash(
    ownerAccountId,
    aiAccountId,
    grantEnabled,
    grantRevision,
    conversationId,
    recallEnabled,
    recallRevision,
    agentPolicyRevision,
  );

  @override
  String toString() =>
      'LocalAgentAuthorization(owner: $ownerAccountId, ai: $aiAccountId, '
      'grant: $grantEnabled@$grantRevision, recall: $recallEnabled@$recallRevision, '
      'policy: $agentPolicyRevision)';
}

// ---------------------------------------------------------------------------
// Binding evidence + binding
// ---------------------------------------------------------------------------

/// The explicit evidence snapshot of one local binding.
///
/// `bindingDigest` = SHA-256 of the canonical JSON of every field below
/// (sorted keys, no whitespace), including [modelAuthorizationDigest]. It
/// changes whenever any identity, persona, authorization or authorized-model
/// field changes; `authGeneration` is carried by the ledger binding and is
/// intentionally not part of this digest. Archives written before G3c lack
/// `modelAuthorizationDigest`; they load with their legacy digest so the old
/// active binding is retired safely on reconcile and re-bound at a new
/// generation.
final class LocalBindingEvidence {
  LocalBindingEvidence({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    this.conversationId,
    required this.grantEnabled,
    required this.grantRevision,
    required this.personaVersion,
    required this.personaDigest,
    required this.recallEnabled,
    required this.recallRevision,
    required this.agentPolicyRevision,
    String? modelAuthorizationDigest,
  }) : _legacyDigest = null,
       modelAuthorizationDigest =
           modelAuthorizationDigest ??
           agentModelAuthorizationDigest(const AgentModelScope()) {
    if (!_isId(ownerAccountId) || !_isId(aiProfileId) || !_isId(aiAccountId)) {
      throw const FormatException('binding evidence identity is invalid');
    }
    final conversation = conversationId;
    if (conversation != null && !_isId(conversation)) {
      throw const FormatException('binding evidence conversation is invalid');
    }
    if (grantRevision < 0 ||
        recallRevision < 0 ||
        agentPolicyRevision < 0 ||
        personaVersion < 1 ||
        !_isDigest(personaDigest) ||
        !_isDigest(this.modelAuthorizationDigest)) {
      throw const FormatException('binding evidence revision is invalid');
    }
  }

  LocalBindingEvidence._legacy({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.conversationId,
    required this.grantEnabled,
    required this.grantRevision,
    required this.personaVersion,
    required this.personaDigest,
    required this.recallEnabled,
    required this.recallRevision,
    required this.agentPolicyRevision,
    required String legacyDigest,
  }) : _legacyDigest = legacyDigest,
       modelAuthorizationDigest = agentModelAuthorizationDigest(
         const AgentModelScope(),
       );

  /// Builds evidence from a profile and its effective authorization.
  ///
  /// The authorized `(providerId, modelId)` pairs carried by
  /// `profile.modelScope` contribute [modelAuthorizationDigest]; the selected
  /// route and its `modelRevision` are intentionally excluded (switching
  /// between authorized models does not allocate a new `authGeneration`).
  factory LocalBindingEvidence.fromAuthorization({
    required LocalAgentProfile profile,
    required LocalAgentAuthorization authorization,
  }) {
    if (authorization.ownerAccountId != profile.ownerAccountId ||
        authorization.aiAccountId != profile.aiAccountId) {
      throw const FormatException('binding evidence identity mismatch');
    }
    return LocalBindingEvidence(
      ownerAccountId: profile.ownerAccountId,
      aiProfileId: profile.aiProfileId,
      aiAccountId: profile.aiAccountId,
      conversationId: authorization.conversationId,
      grantEnabled: authorization.grantEnabled,
      grantRevision: authorization.grantRevision,
      personaVersion: profile.persona.version,
      personaDigest: profile.persona.digest,
      recallEnabled: authorization.recallEnabled,
      recallRevision: authorization.recallRevision,
      agentPolicyRevision: authorization.agentPolicyRevision,
      modelAuthorizationDigest: agentModelAuthorizationDigest(
        agentModelScopeForLocal(profile.modelScope),
      ),
    );
  }

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String? conversationId;
  final bool grantEnabled;
  final int grantRevision;
  final int personaVersion;
  final String personaDigest;
  final bool recallEnabled;
  final int recallRevision;
  final int agentPolicyRevision;

  /// Canonical SHA-256 of the normalized authorized `(providerId, modelId)`
  /// pair set. Empty scope (pending selection) has a stable digest.
  final String modelAuthorizationDigest;

  /// Non-null only for archives written before G3c that lacked
  /// [modelAuthorizationDigest]; preserves their legacy digest on load.
  final String? _legacyDigest;

  Map<String, Object?> _canonicalPayload({
    required bool includeModelScope,
  }) => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'grantEnabled': grantEnabled,
    'grantRevision': grantRevision,
    'personaVersion': personaVersion,
    'personaDigest': personaDigest,
    'recallEnabled': recallEnabled,
    'recallRevision': recallRevision,
    'agentPolicyRevision': agentPolicyRevision,
    if (includeModelScope) 'modelAuthorizationDigest': modelAuthorizationDigest,
  };

  /// SHA-256 of the canonical evidence JSON (see class docs).
  late final String bindingDigest =
      _legacyDigest ?? _digestOf(_canonicalPayload(includeModelScope: true));

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'grantEnabled': grantEnabled,
    'grantRevision': grantRevision,
    'personaVersion': personaVersion,
    'personaDigest': personaDigest,
    'recallEnabled': recallEnabled,
    'recallRevision': recallRevision,
    'agentPolicyRevision': agentPolicyRevision,
    if (_legacyDigest == null)
      'modelAuthorizationDigest': modelAuthorizationDigest,
    'bindingDigest': bindingDigest,
  };

  factory LocalBindingEvidence.fromJson(Map<String, Object?> json) {
    String str(String key) => _requireString(json[key], 'evidence.$key');
    int integer(String key) => _requireInt(json[key], 'evidence.$key');
    final rawDigest = json['modelAuthorizationDigest'];
    final storedDigest = json['bindingDigest'];
    if (rawDigest == null) {
      // Pre-G3c archive: verify the stored digest against the legacy payload,
      // then let reconcile retire the old binding safely.
      final read = <String, Object?>{};
      for (final key in const [
        'ownerAccountId',
        'aiProfileId',
        'aiAccountId',
        'conversationId',
        'grantEnabled',
        'grantRevision',
        'personaVersion',
        'personaDigest',
        'recallEnabled',
        'recallRevision',
        'agentPolicyRevision',
      ]) {
        read[key] = json[key];
      }
      final legacy = LocalBindingEvidence._legacy(
        ownerAccountId: str('ownerAccountId'),
        aiProfileId: str('aiProfileId'),
        aiAccountId: str('aiAccountId'),
        conversationId: json['conversationId'] == null
            ? null
            : str('conversationId'),
        grantEnabled: _requireBool(
          json['grantEnabled'],
          'evidence.grantEnabled',
        ),
        grantRevision: integer('grantRevision'),
        personaVersion: integer('personaVersion'),
        personaDigest: str('personaDigest'),
        recallEnabled: json['recallEnabled'] == null
            ? false
            : _requireBool(json['recallEnabled'], 'evidence.recallEnabled'),
        recallRevision: json['recallRevision'] == null
            ? 0
            : integer('recallRevision'),
        agentPolicyRevision: json['agentPolicyRevision'] == null
            ? 0
            : integer('agentPolicyRevision'),
        legacyDigest: _digestOf(<String, Object?>{
          'ownerAccountId': read['ownerAccountId'],
          'aiProfileId': read['aiProfileId'],
          'aiAccountId': read['aiAccountId'],
          'conversationId': read['conversationId'],
          'grantEnabled': read['grantEnabled'],
          'grantRevision': read['grantRevision'],
          'personaVersion': read['personaVersion'],
          'personaDigest': read['personaDigest'],
          'recallEnabled': read['recallEnabled'] ?? false,
          'recallRevision': read['recallRevision'] ?? 0,
          'agentPolicyRevision': read['agentPolicyRevision'] ?? 0,
        }),
      );
      if (storedDigest != null && storedDigest != legacy.bindingDigest) {
        throw const FormatException('binding evidence digest mismatch');
      }
      return legacy;
    }
    final evidence = LocalBindingEvidence(
      ownerAccountId: str('ownerAccountId'),
      aiProfileId: str('aiProfileId'),
      aiAccountId: str('aiAccountId'),
      conversationId: json['conversationId'] == null
          ? null
          : str('conversationId'),
      grantEnabled: _requireBool(json['grantEnabled'], 'evidence.grantEnabled'),
      grantRevision: integer('grantRevision'),
      personaVersion: integer('personaVersion'),
      personaDigest: str('personaDigest'),
      recallEnabled: json['recallEnabled'] == null
          ? false
          : _requireBool(json['recallEnabled'], 'evidence.recallEnabled'),
      recallRevision: json['recallRevision'] == null
          ? 0
          : integer('recallRevision'),
      agentPolicyRevision: json['agentPolicyRevision'] == null
          ? 0
          : integer('agentPolicyRevision'),
      modelAuthorizationDigest: _requireString(
        rawDigest,
        'evidence.modelAuthorizationDigest',
      ),
    );
    if (storedDigest != null && storedDigest != evidence.bindingDigest) {
      throw const FormatException('binding evidence digest mismatch');
    }
    return evidence;
  }

  @override
  bool operator ==(Object other) =>
      other is LocalBindingEvidence && other.bindingDigest == bindingDigest;

  @override
  int get hashCode => bindingDigest.hashCode;

  @override
  String toString() =>
      'LocalBindingEvidence(owner: $ownerAccountId, aiProfile: $aiProfileId, '
      'aiAccount: $aiAccountId, conversation: $conversationId, '
      'grant: $grantEnabled@$grantRevision, recall: $recallEnabled@$recallRevision, '
      'policy: $agentPolicyRevision, persona: $personaVersion, '
      'digest: ${bindingDigest.substring(0, 12)}…)';
}

/// Why a binding was retired.
enum LocalAgentRetireReason {
  evidenceChanged('evidence_changed'),
  revoked('revoked'),
  ownerChanged('owner_changed'),
  mismatch('mismatch'),
  noMaterial('no_material'),
  manual('manual');

  const LocalAgentRetireReason(this.wire);

  final String wire;

  static LocalAgentRetireReason fromWire(Object? value) {
    for (final reason in values) {
      if (reason.wire == value) return reason;
    }
    throw const FormatException('unknown retire reason');
  }
}

enum LocalAgentBindingState { active, retired, revoked }

/// One ledger binding: the evidence snapshot + monotonically allocated
/// `authGeneration`. The generation is never reused.
final class LocalAgentBinding {
  LocalAgentBinding._({
    required this.authGeneration,
    required this.evidence,
    required this.state,
    this.retiredReason,
    this.createdAtMs,
    this.retiredAtMs,
  });

  factory LocalAgentBinding.active({
    required int authGeneration,
    required LocalBindingEvidence evidence,
    int? createdAtMs,
  }) {
    if (authGeneration < 1) {
      throw const FormatException('binding generation must be >= 1');
    }
    return LocalAgentBinding._(
      authGeneration: authGeneration,
      evidence: evidence,
      state: LocalAgentBindingState.active,
      createdAtMs: createdAtMs,
    );
  }

  final int authGeneration;
  final LocalBindingEvidence evidence;
  final LocalAgentBindingState state;
  final LocalAgentRetireReason? retiredReason;
  final int? createdAtMs;
  final int? retiredAtMs;

  String get ownerAccountId => evidence.ownerAccountId;
  String get aiAccountId => evidence.aiAccountId;
  String get aiProfileId => evidence.aiProfileId;
  int get personaVersion => evidence.personaVersion;
  String get personaDigest => evidence.personaDigest;
  String get bindingDigest => evidence.bindingDigest;
  bool get isActive => state == LocalAgentBindingState.active;

  LocalAgentBinding retired({
    required LocalAgentRetireReason reason,
    int? nowMs,
  }) {
    if (!isActive) return this;
    return LocalAgentBinding._(
      authGeneration: authGeneration,
      evidence: evidence,
      state: reason == LocalAgentRetireReason.revoked
          ? LocalAgentBindingState.revoked
          : LocalAgentBindingState.retired,
      retiredReason: reason,
      createdAtMs: createdAtMs,
      retiredAtMs: nowMs,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'authGeneration': authGeneration,
    'state': state.name,
    'bindingDigest': bindingDigest,
    'evidence': evidence.toJson(),
    if (retiredReason != null) 'retiredReason': retiredReason!.wire,
    if (createdAtMs != null) 'createdAtMs': createdAtMs,
    if (retiredAtMs != null) 'retiredAtMs': retiredAtMs,
  };

  factory LocalAgentBinding.fromJson(Map<String, Object?> json) {
    final generation = _requireInt(
      json['authGeneration'],
      'binding.authGeneration',
    );
    if (generation < 1) {
      throw const FormatException('binding authGeneration must be >= 1');
    }
    final evidence = LocalBindingEvidence.fromJson(
      _requireMap(json['evidence'], 'binding.evidence'),
    );
    final stateName = _requireString(json['state'], 'binding.state');
    LocalAgentBindingState? state;
    for (final value in LocalAgentBindingState.values) {
      if (value.name == stateName) state = value;
    }
    if (state == null) throw const FormatException('unknown binding state');
    final reason = json['retiredReason'] == null
        ? null
        : LocalAgentRetireReason.fromWire(json['retiredReason']);
    if (state == LocalAgentBindingState.active && reason != null) {
      throw const FormatException('active binding cannot have a retire reason');
    }
    if (state != LocalAgentBindingState.active && reason == null) {
      throw const FormatException('retired binding needs a retire reason');
    }
    final storedDigest = json['bindingDigest'];
    if (storedDigest != null && storedDigest != evidence.bindingDigest) {
      throw const FormatException('binding digest mismatch');
    }
    final created = json['createdAtMs'];
    final retiredAt = json['retiredAtMs'];
    if (created != null && created is! int) {
      throw const FormatException('binding.createdAtMs must be an integer');
    }
    if (retiredAt != null && retiredAt is! int) {
      throw const FormatException('binding.retiredAtMs must be an integer');
    }
    return LocalAgentBinding._(
      authGeneration: generation,
      evidence: evidence,
      state: state,
      retiredReason: reason,
      createdAtMs: created as int?,
      retiredAtMs: retiredAt as int?,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is LocalAgentBinding &&
      other.authGeneration == authGeneration &&
      other.state == state &&
      other.evidence == evidence &&
      other.retiredReason == retiredReason &&
      other.createdAtMs == createdAtMs &&
      other.retiredAtMs == retiredAtMs;

  @override
  int get hashCode => Object.hash(
    authGeneration,
    state,
    evidence,
    retiredReason,
    createdAtMs,
    retiredAtMs,
  );

  @override
  String toString() =>
      'LocalAgentBinding(gen: $authGeneration, state: ${state.name}, '
      'owner: $ownerAccountId, aiAccount: $aiAccountId, '
      'persona: $personaVersion, digest: ${bindingDigest.substring(0, 12)}…)';
}

// ---------------------------------------------------------------------------
// Persistence
// ---------------------------------------------------------------------------

/// Durable storage for the local agent material archive.
///
/// Production injects an account-scoped encrypted store (the existing Keystore
/// vault / `ClientPersistence`); tests use [InMemoryLocalAgentMaterialPersistence].
abstract interface class LocalAgentMaterialPersistence {
  Future<Map<String, Object?>?> read();
  Future<void> write(Map<String, Object?> data);
}

/// Default in-memory persistence. A deep copy is taken on every read/write so
/// callers cannot mutate stored state through a shared map.
final class InMemoryLocalAgentMaterialPersistence
    implements LocalAgentMaterialPersistence {
  InMemoryLocalAgentMaterialPersistence([Map<String, Object?>? initial])
    : _data = initial == null ? null : _copy(initial);

  Map<String, Object?>? _data;
  int writeCount = 0;

  static Map<String, Object?> _copy(Map<String, Object?> source) =>
      (jsonDecode(jsonEncode(source)) as Map).cast<String, Object?>();

  @override
  Future<Map<String, Object?>?> read() async =>
      _data == null ? null : _copy(_data!);

  @override
  Future<void> write(Map<String, Object?> data) async {
    _data = _copy(data);
    writeCount++;
  }

  /// A copy of the last stored archive, for assertions.
  Map<String, Object?>? get stored => _data == null ? null : _copy(_data!);
}

// ---------------------------------------------------------------------------
// Archive + store
// ---------------------------------------------------------------------------

/// Mutable in-memory ledger + archive with serialized background persistence.
///
/// Every mutation is synchronous and immediately reflected in memory; the
/// encrypted write is serialized and can be awaited with [flush]. A failed
/// write is reported by [flush] and never swallowed silently.
final class LocalAgentMaterialStore {
  LocalAgentMaterialStore._(this._persistence, this._state);

  static Future<LocalAgentMaterialStore> load(
    LocalAgentMaterialPersistence persistence,
  ) async {
    final raw = await persistence.read();
    final state = raw == null
        ? _ArchiveState.empty()
        : _ArchiveState.fromJson(_requireMap(raw, 'localAgentMaterial'));
    final store = LocalAgentMaterialStore._(persistence, state);
    await store._reconcileLoaded();
    return store;
  }

  final LocalAgentMaterialPersistence _persistence;
  final _ArchiveState _state;
  Future<void> _writeTail = Future<void>.value();
  Object? _lastWriteError;

  static String _key(String ownerAccountId, String aiAccountId) =>
      '$ownerAccountId\u0000$aiAccountId';

  // ------------------------------------------------------------------ reads

  LocalAgentProfile? profile(String ownerAccountId, String aiAccountId) =>
      _state.profiles[_key(ownerAccountId, aiAccountId)];

  List<LocalAgentProfile> profilesFor(String ownerAccountId) => [
    for (final profile in _state.profiles.values)
      if (profile.ownerAccountId == ownerAccountId) profile,
  ];

  LocalAgentAuthorization? authorization(
    String ownerAccountId,
    String aiAccountId,
  ) => _state.authorizations[_key(ownerAccountId, aiAccountId)];

  LocalAgentBinding? activeBinding(String ownerAccountId, String aiAccountId) {
    for (final binding in _state.bindings) {
      if (binding.isActive &&
          binding.ownerAccountId == ownerAccountId &&
          binding.aiAccountId == aiAccountId) {
        return binding;
      }
    }
    return null;
  }

  List<LocalAgentBinding> activeBindingsForOwner(String ownerAccountId) => [
    for (final binding in _state.bindings)
      if (binding.isActive && binding.ownerAccountId == ownerAccountId) binding,
  ];

  List<LocalAgentBinding> activeBindings() => [
    for (final binding in _state.bindings)
      if (binding.isActive) binding,
  ];

  List<LocalAgentBinding> bindingsFor(
    String ownerAccountId,
    String aiAccountId,
  ) => [
    for (final binding in _state.bindings)
      if (binding.ownerAccountId == ownerAccountId &&
          binding.aiAccountId == aiAccountId)
        binding,
  ];

  LocalAgentBinding? bindingForGeneration(int authGeneration) {
    for (final binding in _state.bindings) {
      if (binding.authGeneration == authGeneration) return binding;
    }
    return null;
  }

  /// Monotonic counter for the next allocated generation (>= 1).
  int get nextAuthGeneration => _state.nextAuthGeneration;

  // ------------------------------------------------------------------ mutations

  /// Inserts or updates a profile. Returns whether anything changed.
  ///
  /// Changing identity/persona fields (`aiProfileId`, persona version/digest)
  /// or the authorized model pairs in `modelScope` immediately retires that
  /// AI's active binding so its old generation is no longer current; only that
  /// AI's binding is touched. Changing only the selected route (same
  /// authorized pairs) keeps the active binding and its `authGeneration`; the
  /// model router bumps `modelRevision` at the safe turn boundary instead.
  bool upsertProfile(LocalAgentProfile profile, {int? nowMs}) {
    final key = _key(profile.ownerAccountId, profile.aiAccountId);
    final previous = _state.profiles[key];
    if (previous == profile) return false;
    var changed = false;
    final modelAuthorizationChanged =
        previous != null &&
        agentModelAuthorizationDigest(
              agentModelScopeForLocal(previous.modelScope),
            ) !=
            agentModelAuthorizationDigest(
              agentModelScopeForLocal(profile.modelScope),
            );
    if (previous != null &&
        (previous.identityDigest != profile.identityDigest ||
            modelAuthorizationChanged)) {
      changed = _retireActive(
        key,
        LocalAgentRetireReason.evidenceChanged,
        nowMs,
      );
    }
    _state.profiles[key] = profile;
    _schedulePersist();
    return changed || previous != profile;
  }

  /// Inserts or updates the authorization snapshot. Returns whether changed.
  ///
  /// If the effective evidence of an active binding changes (grant/recall/
  /// policy/conversation), that AI's old binding is retired immediately; a
  /// disabled grant retires it as `revoked`.
  bool setAuthorization(LocalAgentAuthorization authorization, {int? nowMs}) {
    final key = _key(authorization.ownerAccountId, authorization.aiAccountId);
    final previous = _state.authorizations[key];
    if (previous == authorization) return false;
    final profile = _state.profiles[key];
    final active = _activeForKey(key);
    if (active != null && profile != null) {
      final LocalBindingEvidence? nextEvidence = authorization.grantEnabled
          ? LocalBindingEvidence.fromAuthorization(
              profile: profile,
              authorization: authorization,
            )
          : null;
      if (nextEvidence == null) {
        _retireActive(key, LocalAgentRetireReason.revoked, nowMs);
      } else if (nextEvidence.bindingDigest != active.bindingDigest) {
        _retireActive(key, LocalAgentRetireReason.evidenceChanged, nowMs);
      }
    }
    _state.authorizations[key] = authorization;
    _schedulePersist();
    return true;
  }

  /// Applies the current evidence for the selected AI binding.
  ///
  /// * Only the binding keyed by `(ownerAccountId, aiAccountId)` is affected.
  ///   Bindings of other AIs stay active; switching between AIs never
  ///   invalidates the other AI's binding.
  /// * Same evidence digest + same generation → the existing active binding is
  ///   returned unchanged (idempotent retries).
  /// * Changed evidence → the old binding of this AI is retired and a new
  ///   generation is allocated.
  /// * `evidence == null` (no profile / no authorization / revoked / mismatch)
  ///   → this AI's active binding is retired with [reason] and null is
  ///   returned. Other AIs are untouched.
  LocalAgentBinding? syncBinding({
    required String ownerAccountId,
    required String? aiAccountId,
    LocalAgentProfile? profile,
    LocalBindingEvidence? evidence,
    LocalAgentRetireReason reason = LocalAgentRetireReason.evidenceChanged,
    int? nowMs,
  }) {
    if (aiAccountId == null) {
      // Nothing selectable: do not retire another AI's binding. An owner-wide
      // revocation/logout uses [retireOwner] instead.
      _schedulePersistIfDirty();
      return null;
    }
    final key = _key(ownerAccountId, aiAccountId);
    final active = _activeForKey(key);
    if (evidence == null ||
        profile == null ||
        evidence.ownerAccountId != ownerAccountId ||
        evidence.aiAccountId != aiAccountId ||
        evidence.aiProfileId != profile.aiProfileId ||
        evidence.personaVersion != profile.persona.version ||
        evidence.personaDigest != profile.persona.digest) {
      final retireReason =
          evidence == null &&
              reason == LocalAgentRetireReason.evidenceChanged &&
              profile != null
          ? LocalAgentRetireReason.revoked
          : reason;
      final changed = _retireActive(key, retireReason, nowMs);
      if (changed) _schedulePersist();
      return null;
    }
    if (active != null &&
        active.evidence.bindingDigest == evidence.bindingDigest) {
      return active;
    }
    var changed = false;
    if (active != null) {
      changed |= _retireActive(
        key,
        LocalAgentRetireReason.evidenceChanged,
        nowMs,
      );
    }
    final generation = _state.nextAuthGeneration;
    _state.nextAuthGeneration = generation + 1;
    final binding = LocalAgentBinding.active(
      authGeneration: generation,
      evidence: evidence,
      createdAtMs: nowMs,
    );
    _state.bindings.add(binding);
    _state.dirty = true;
    _schedulePersist();
    // Return the freshly created binding; `changed` only records side effects.
    assert(changed || active == null);
    return binding;
  }

  /// Retires the active binding of one AI (if any). Returns whether changed.
  bool retireActive(
    String ownerAccountId,
    String aiAccountId, {
    required LocalAgentRetireReason reason,
    int? nowMs,
  }) {
    final changed = _retireActive(
      _key(ownerAccountId, aiAccountId),
      reason,
      nowMs,
    );
    if (changed) _schedulePersist();
    return changed;
  }

  /// Retires every active binding of [ownerAccountId] (account switch, logout,
  /// account-level revocation). Other owners are untouched. Returns count.
  int retireOwner(
    String ownerAccountId, {
    required LocalAgentRetireReason reason,
    int? nowMs,
  }) {
    var count = 0;
    for (var i = 0; i < _state.bindings.length; i++) {
      final binding = _state.bindings[i];
      if (binding.isActive && binding.ownerAccountId == ownerAccountId) {
        _state.bindings[i] = binding.retired(reason: reason, nowMs: nowMs);
        count++;
      }
    }
    if (count > 0) {
      _state.dirty = true;
      _schedulePersist();
    }
    return count;
  }

  /// Retires bindings of [ownerAccountId] whose AI is no longer owned/enabled
  /// (or otherwise not in [availableAiAccounts]). Returns count.
  int retireUnavailable(
    String ownerAccountId,
    Set<String> availableAiAccounts, {
    LocalAgentRetireReason reason = LocalAgentRetireReason.revoked,
    int? nowMs,
  }) {
    var count = 0;
    for (var i = 0; i < _state.bindings.length; i++) {
      final binding = _state.bindings[i];
      if (binding.isActive &&
          binding.ownerAccountId == ownerAccountId &&
          !availableAiAccounts.contains(binding.aiAccountId)) {
        _state.bindings[i] = binding.retired(reason: reason, nowMs: nowMs);
        count++;
      }
    }
    if (count > 0) {
      _state.dirty = true;
      _schedulePersist();
    }
    return count;
  }

  /// Retires all active bindings of every owner (device-wide revocation).
  int retireAll({required LocalAgentRetireReason reason, int? nowMs}) {
    var count = 0;
    for (var i = 0; i < _state.bindings.length; i++) {
      final binding = _state.bindings[i];
      if (binding.isActive) {
        _state.bindings[i] = binding.retired(reason: reason, nowMs: nowMs);
        count++;
      }
    }
    if (count > 0) {
      _state.dirty = true;
      _schedulePersist();
    }
    return count;
  }

  // ------------------------------------------------------------------ persistence

  /// Awaits all pending writes. Throws if the last write failed so a caller can
  /// report that the archive was not persisted. Persistence errors never
  /// include persona text.
  Future<void> flush() async {
    await _writeTail;
    final error = _lastWriteError;
    _lastWriteError = null;
    if (error != null) {
      throw StateError('local agent material was not persisted');
    }
  }

  Map<String, Object?> _serialize() => <String, Object?>{
    'schema': localAgentMaterialSchema,
    'nextAuthGeneration': _state.nextAuthGeneration,
    'profiles': [
      for (final profile in _state.profiles.values) profile.toJson(),
    ],
    'authorizations': [
      for (final authorization in _state.authorizations.values)
        authorization.toJson(),
    ],
    'bindings': [for (final binding in _state.bindings) binding.toJson()],
  };

  void _schedulePersist() {
    _state.dirty = true;
    final snapshot = _serialize();
    _writeTail = _writeTail.then((_) async {
      try {
        await _persistence.write(snapshot);
        _state.dirty = false;
      } catch (error) {
        _lastWriteError = error;
      }
    });
  }

  void _schedulePersistIfDirty() {
    if (_state.dirty) _schedulePersist();
  }

  bool _retireActive(String key, LocalAgentRetireReason reason, int? nowMs) {
    var changed = false;
    for (var i = 0; i < _state.bindings.length; i++) {
      final binding = _state.bindings[i];
      if (!binding.isActive) continue;
      if (_key(binding.ownerAccountId, binding.aiAccountId) != key) continue;
      _state.bindings[i] = binding.retired(reason: reason, nowMs: nowMs);
      changed = true;
    }
    if (changed) _state.dirty = true;
    return changed;
  }

  LocalAgentBinding? _activeForKey(String key) {
    for (final binding in _state.bindings) {
      if (binding.isActive &&
          _key(binding.ownerAccountId, binding.aiAccountId) == key) {
        return binding;
      }
    }
    return null;
  }

  /// Reconciles an archive read from disk so a tampered/stale active binding
  /// never survives: active bindings must match the current profile, the
  /// current authorization evidence, and be unique per (owner, AI).
  Future<void> _reconcileLoaded() async {
    var dirty = false;
    final seenActive = <String>{};
    for (var i = 0; i < _state.bindings.length; i++) {
      final binding = _state.bindings[i];
      if (!binding.isActive) continue;
      final key = _key(binding.ownerAccountId, binding.aiAccountId);
      final profile = _state.profiles[key];
      final authorization = _state.authorizations[key];
      LocalBindingEvidence? expected;
      if (profile != null &&
          authorization != null &&
          authorization.grantEnabled) {
        try {
          expected = LocalBindingEvidence.fromAuthorization(
            profile: profile,
            authorization: authorization,
          );
        } on FormatException {
          expected = null;
        }
      }
      if (expected == null ||
          expected.bindingDigest != binding.bindingDigest ||
          !seenActive.add(key)) {
        _state.bindings[i] = binding.retired(
          reason: expected == null
              ? LocalAgentRetireReason.revoked
              : LocalAgentRetireReason.evidenceChanged,
        );
        dirty = true;
      }
    }
    if (dirty) _schedulePersist();
  }
}

/// Serialized form of the archive (used for load + tests).
final class _ArchiveState {
  _ArchiveState({
    required this.nextAuthGeneration,
    required this.profiles,
    required this.authorizations,
    required this.bindings,
  });

  factory _ArchiveState.empty() => _ArchiveState(
    nextAuthGeneration: 1,
    profiles: <String, LocalAgentProfile>{},
    authorizations: <String, LocalAgentAuthorization>{},
    bindings: <LocalAgentBinding>[],
  );

  factory _ArchiveState.fromJson(Map<String, Object?> json) {
    if (json['schema'] != localAgentMaterialSchema) {
      throw const FormatException('unsupported local agent material schema');
    }
    final next = _requireInt(json['nextAuthGeneration'], 'nextAuthGeneration');
    if (next < 1) {
      throw const FormatException('nextAuthGeneration must be >= 1');
    }
    final rawProfiles = json['profiles'];
    final rawAuthorizations = json['authorizations'];
    final rawBindings = json['bindings'];
    if (rawProfiles is! List ||
        rawAuthorizations is! List ||
        rawBindings is! List) {
      throw const FormatException('local agent material lists are required');
    }
    final profiles = <String, LocalAgentProfile>{};
    for (final raw in rawProfiles) {
      final profile = LocalAgentProfile.fromJson(_requireMap(raw, 'profile'));
      final key = '${profile.ownerAccountId}\u0000${profile.aiAccountId}';
      if (profiles.containsKey(key)) {
        throw const FormatException('duplicate local agent profile');
      }
      profiles[key] = profile;
    }
    final authorizations = <String, LocalAgentAuthorization>{};
    for (final raw in rawAuthorizations) {
      final authorization = LocalAgentAuthorization.fromJson(
        _requireMap(raw, 'authorization'),
      );
      final key =
          '${authorization.ownerAccountId}\u0000${authorization.aiAccountId}';
      if (authorizations.containsKey(key)) {
        throw const FormatException('duplicate local agent authorization');
      }
      authorizations[key] = authorization;
    }
    final bindings = <LocalAgentBinding>[];
    final generations = <int>{};
    var maxGeneration = 0;
    for (final raw in rawBindings) {
      final binding = LocalAgentBinding.fromJson(_requireMap(raw, 'binding'));
      if (!generations.add(binding.authGeneration)) {
        throw const FormatException('duplicate binding generation');
      }
      if (binding.authGeneration > maxGeneration) {
        maxGeneration = binding.authGeneration;
      }
      bindings.add(binding);
    }
    // A generation is never reused: repair a stale counter upward if needed.
    final nextGeneration = next > maxGeneration ? next : maxGeneration + 1;
    return _ArchiveState(
      nextAuthGeneration: nextGeneration,
      profiles: profiles,
      authorizations: authorizations,
      bindings: bindings,
    );
  }

  int nextAuthGeneration;
  final Map<String, LocalAgentProfile> profiles;
  final Map<String, LocalAgentAuthorization> authorizations;
  final List<LocalAgentBinding> bindings;
  bool dirty = false;
}

// ---------------------------------------------------------------------------
// Memory source + request snapshot
// ---------------------------------------------------------------------------

/// Memory source label carried with the local request snapshot.
///
/// * `none`: no recall authorization / nothing provided; never claims memory.
/// * `ownerRecallAuthorized`: the owner's recall authorization is enabled; only
///   the source and authorization revision are labelled, no memory body is
///   read here.
enum LocalMemorySourceKind { none, ownerRecallAuthorized }

final class LocalMemorySource {
  const LocalMemorySource._(
    this.kind, {
    this.recallEnabled,
    this.recallRevision,
  });

  static const LocalMemorySource none = LocalMemorySource._(
    LocalMemorySourceKind.none,
  );

  factory LocalMemorySource.ownerRecallAuthorized({
    required bool recallEnabled,
    required int recallRevision,
  }) {
    if (!recallEnabled || recallRevision < 0) {
      throw const FormatException('invalid recall memory source');
    }
    return LocalMemorySource._(
      LocalMemorySourceKind.ownerRecallAuthorized,
      recallEnabled: true,
      recallRevision: recallRevision,
    );
  }

  /// Derives the memory source from binding evidence: memory may only be
  /// claimed when the evidence says recall is authorized.
  factory LocalMemorySource.fromEvidence(LocalBindingEvidence evidence) =>
      evidence.recallEnabled
      ? LocalMemorySource.ownerRecallAuthorized(
          recallEnabled: true,
          recallRevision: evidence.recallRevision,
        )
      : none;

  final LocalMemorySourceKind kind;
  final bool? recallEnabled;
  final int? recallRevision;

  bool get hasAuthorizedRecall =>
      kind == LocalMemorySourceKind.ownerRecallAuthorized;

  Map<String, Object?> toJson() => <String, Object?>{
    'kind': kind == LocalMemorySourceKind.none
        ? 'none'
        : 'ownerRecallAuthorized',
    if (kind ==
        LocalMemorySourceKind.ownerRecallAuthorized) ...<String, Object?>{
      'recallEnabled': recallEnabled,
      'recallRevision': recallRevision,
    },
  };

  @override
  bool operator ==(Object other) =>
      other is LocalMemorySource &&
      other.kind == kind &&
      other.recallEnabled == recallEnabled &&
      other.recallRevision == recallRevision;

  @override
  int get hashCode => Object.hash(kind, recallEnabled, recallRevision);

  @override
  String toString() =>
      'LocalMemorySource(${kind.name}'
      '${kind == LocalMemorySourceKind.ownerRecallAuthorized ? ', revision: $recallRevision' : ''})';
}

/// One request's local material snapshot: the binding evidence + one T1 time
/// snapshot + the memory source label.
final class LocalAgentRequestSnapshot {
  LocalAgentRequestSnapshot({
    required this.profile,
    required this.binding,
    required this.time,
    required this.memorySource,
  }) {
    if (!binding.isActive) {
      throw ArgumentError('request snapshot requires an active binding');
    }
    if (binding.ownerAccountId != profile.ownerAccountId ||
        binding.aiAccountId != profile.aiAccountId ||
        binding.aiProfileId != profile.aiProfileId ||
        binding.personaVersion != profile.persona.version ||
        binding.personaDigest != profile.persona.digest) {
      throw ArgumentError('request snapshot profile does not match binding');
    }
  }

  final LocalAgentProfile profile;
  final LocalAgentBinding binding;
  final RequestTimeSnapshot time;
  final LocalMemorySource memorySource;

  static const RequestChannel channel = RequestChannel.agent;

  String get scope => time.scope;
  int get authGeneration => binding.authGeneration;
  int get personaVersion => binding.personaVersion;
  String get personaDigest => binding.personaDigest;
  String get bindingDigest => binding.bindingDigest;

  /// The T1 dynamic tail for the Agent channel. [location] is only what the
  /// caller explicitly supplied; it is never derived from the zone.
  String timeTail({String? location}) =>
      renderRequestTimeTail(time, channel: channel, location: location);

  /// Evidence-safe JSON: no persona text, only ids/version/digest/binding/time
  /// evidence and the memory source label.
  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': 1,
    'channel': channel.wire,
    'presetId': profile.presetId,
    'ownerAccountId': profile.ownerAccountId,
    'aiAccountId': profile.aiAccountId,
    'aiProfileId': profile.aiProfileId,
    'aiDisplayName': profile.aiDisplayName,
    'personaVersion': profile.persona.version,
    'personaDigest': profile.persona.digest,
    'binding': binding.toJson(),
    'time': time.toJson(),
    'memorySource': memorySource.toJson(),
  };

  @override
  String toString() =>
      'LocalAgentRequestSnapshot(scope: $scope, request: ${time.requestId}, '
      'snapshot: ${time.snapshotId}, gen: ${binding.authGeneration}, '
      'persona: ${profile.persona.version}, binding: ${binding.bindingDigest.substring(0, 12)}…)';
}

/// Captures (or reuses) the one T1 request-time snapshot for this request and
/// binds it to the active ledger generation.
///
/// * `scope` = canonical conversation id, or `dsh:<aiProfileId>` when no
///   canonical direct conversation exists yet.
/// * `authorizationSource` = [localAgentAuthorizationSource],
///   `authorizationVersion` = the ledger `authGeneration`.
/// * `(scope, requestId)` is idempotent through [clock]: retries reuse the
///   same `snapshotId`, and a new request id captures a new instant.
/// * Local time is derived only from an explicit [utcOffsetMinutes]; missing
///   IANA zone/offset stays unknown and the device time zone is never read.
LocalAgentRequestSnapshot captureLocalAgentRequestSnapshot({
  required LocalAgentProfile profile,
  required LocalAgentBinding binding,
  String? localConversationId,
  required RequestTimeClock clock,
  required String requestId,
  String? ianaZone,
  int? utcOffsetMinutes,
  int? historyCutoffSeq,
  DateTime? lastMessageAtUtc,
  DateTime? lastDeliveredAtUtc,
}) {
  if (!binding.isActive) {
    throw StateError('cannot capture a request for a retired binding');
  }
  // Capture the final local session scope before minting the T1 snapshot.
  // Changing the scope afterwards would invalidate its canonical snapshotId.
  final scope = binding.evidence.conversationId ??
      localConversationId ??
      'dsh:${profile.aiProfileId}';
  final time = clock.capture(
    RequestTimeInputs(
      scope: scope,
      requestId: requestId,
      ianaZone: ianaZone,
      utcOffsetMinutes: utcOffsetMinutes,
      historyCutoffSeq: historyCutoffSeq,
      lastMessageAtUtc: lastMessageAtUtc,
      lastDeliveredAtUtc: lastDeliveredAtUtc,
      authorizationVersion: binding.authGeneration,
      authorizationSource: localAgentAuthorizationSource,
    ),
  );
  return LocalAgentRequestSnapshot(
    profile: profile,
    binding: binding,
    time: time,
    memorySource: LocalMemorySource.fromEvidence(binding.evidence),
  );
}
