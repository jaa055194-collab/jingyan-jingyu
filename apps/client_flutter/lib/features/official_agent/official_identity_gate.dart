// ignore_for_file: prefer_initializing_formals

/// R3/G7 PR1 runtime identity/permission gate.
///
/// Every official operation that exposes sessions, data or permissions must
/// re-verify the **current** identity and generation at call time, not only at
/// page load. The gate reads the active identity provider and the G3b
/// [OfficialSessionMappingStore] on every call and refuses (never falls back to
/// "allow") when the identity is missing, belongs to another account/AI, the
/// mapping is revoked/retired/needs-rebuild, or the session/auth/persona
/// generation moved.
///
/// Operations:
///
///  * [sidebar], [recent] — only active mappings of the current
///    `(owner, aiProfile, aiAccount)` with a matching auth/persona/binding
///    stamp and no tombstone; entries of other identities, revoked/retired
///    generations and fenced sessions are filtered out;
///  * [search] — only mapped sessions of the current identity (candidate ids
///    from a foreign account/index are dropped); the public mapping store holds
///    metadata only, so matching is over AI name / conversation / session /
///    workspace ids, never message text (content search needs the private
///    index and still goes through this identity filter);
///  * [exportSession] — requires an active mapping of the current identity,
///    the exact current session generation and an explicit approval;
///  * [forkSession] — the source mapping must be active/current; the returned
///    plan keeps the mapping scope (owner + AI) and allocates a new session
///    generation strictly above the source generation and every tombstone of
///    both the old and the new logical key. The gate never mutates the store:
///    the caller fences the old generation and commits the new mapping after
///    the forked session exists. The old generation is never reactivated;
///  * [subtask] — requires an active/current mapping and may not widen the
///    inherited [OfficialApprovalTier];
///  * [workspace] — the normalized path must be inside one of the approved
///    workspace roots for the current identity (lexical containment: relative
///    paths, `..` traversal and sibling-prefix paths are refused). Resolving
///    symlinks/real paths is the native/private layer's job.
///
/// Refusals carry a stable [OfficialIdentityDenial] code, optional detail and
/// [OfficialIdentityRecovery] hints (re-enter / rebuild / re-approve / choose an
/// approved workspace) so the UI can offer a re-entry/rebuild action. No
/// history or message text is ever returned in a denial.
library;

import 'dart:math' as math;

import 'package:jingyu_core/agent_preset.dart';

import 'official_session_mapping.dart';

/// Operation family re-checked at runtime.
enum OfficialIdentityOperation {
  sidebar,
  recent,
  search,
  export,
  fork,
  subtask,
  workspace,
}

/// Approval tier inherited by a subtask. A subtask may narrow but never widen
/// the parent's tier.
enum OfficialApprovalTier {
  none('none', 0),
  readOnly('read_only', 1),
  readWrite('read_write', 2),
  externalAction('external_action', 3);

  const OfficialApprovalTier(this.wire, this.rank);
  final String wire;
  final int rank;

  static OfficialApprovalTier parse(Object? raw) {
    for (final tier in values) {
      if (tier.wire == raw) return tier;
    }
    throw const FormatException('invalid_field: approvalTier');
  }
}

/// Stable refusal codes. The wire values are machine-readable and contain no
/// user content.
enum OfficialIdentityDenial {
  noActiveIdentity('no_active_identity'),
  identityMismatch('identity_mismatch'),
  mappingMissing('mapping_missing'),
  mappingUnavailable('mapping_unavailable'),
  mappingRevoked('revoked'),
  mappingRetired('retired'),
  mappingNeedsRebuild('needs_rebuild'),
  staleGeneration('stale_generation'),
  staleAuthorization('stale_authorization'),
  approvalRequired('approval_required'),
  permissionWidening('permission_widening'),
  workspaceNotApproved('workspace_not_approved'),
  workspaceOutsideRoot('workspace_outside_root'),
  forkConflict('fork_conflict'),
  invalidRequest('invalid_request');

  const OfficialIdentityDenial(this.wire);
  final String wire;
}

/// Recovery hint offered with a refusal. The gate never retries or allows by
/// itself; the user must re-enter/re-approve/rebuild.
enum OfficialIdentityRecovery {
  reenter('reenter'),
  rebuild('rebuild'),
  reapprove('reapprove'),
  chooseApprovedWorkspace('choose_approved_workspace'),
  selectAnotherSession('select_another_session');

  const OfficialIdentityRecovery(this.wire);
  final String wire;
}

/// Current active identity used for every re-check.
final class OfficialIdentity {
  const OfficialIdentity({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.authGeneration,
    required this.personaVersion,
    required this.bindingDigest,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;

  /// G3a authorization/binding generation.
  final int authGeneration;

  /// Persona version stamped into mappings.
  final int personaVersion;

  /// G3a binding evidence digest stamped into mappings.
  final String bindingDigest;

  bool get isComplete =>
      ownerAccountId.trim().isNotEmpty &&
      aiProfileId.trim().isNotEmpty &&
      aiAccountId.trim().isNotEmpty &&
      authGeneration >= 1 &&
      personaVersion >= 1 &&
      bindingDigest.trim().isNotEmpty;

  /// Builds an identity from an active/locked G3a [AgentPresetBinding]; a
  /// missing, retired or revoked binding yields null (no active identity).
  static OfficialIdentity? fromPresetBinding(AgentPresetBinding? binding) {
    if (binding == null || !binding.isUsable) return null;
    return OfficialIdentity(
      ownerAccountId: binding.ownerAccountId,
      aiProfileId: binding.aiProfileId,
      aiAccountId: binding.aiAccountId,
      authGeneration: binding.authGeneration,
      personaVersion: binding.personaVersion,
      bindingDigest: binding.bindingDigest,
    );
  }
}

/// Result of an export/subtask permission check.
final class OfficialIdentityDecision {
  const OfficialIdentityDecision._({
    required this.allowed,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
    this.logicalKey,
    this.sessionGeneration,
    this.approvalTier,
    this.detail,
  });

  factory OfficialIdentityDecision.allow({
    String? logicalKey,
    int? sessionGeneration,
    OfficialApprovalTier? approvalTier,
  }) => OfficialIdentityDecision._(
    allowed: true,
    logicalKey: logicalKey,
    sessionGeneration: sessionGeneration,
    approvalTier: approvalTier,
  );

  factory OfficialIdentityDecision.deny(
    OfficialIdentityDenial denial, {
    List<OfficialIdentityRecovery> recovery = const <OfficialIdentityRecovery>[],
    String? logicalKey,
    int? sessionGeneration,
    String? detail,
  }) => OfficialIdentityDecision._(
    allowed: false,
    denial: denial,
    recovery: List<OfficialIdentityRecovery>.unmodifiable(recovery),
    logicalKey: logicalKey,
    sessionGeneration: sessionGeneration,
    detail: detail,
  );

  final bool allowed;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;
  final String? logicalKey;
  final int? sessionGeneration;

  /// Effective tier for an allowed subtask; null for other operations.
  final OfficialApprovalTier? approvalTier;
  final String? detail;

  bool get refused => !allowed;
  String get code => allowed ? 'allowed' : denial!.wire;

  Map<String, Object?> toJson() => <String, Object?>{
    'allowed': allowed,
    'code': code,
    if (denial != null) 'denial': denial!.wire,
    'recovery': <Object?>[for (final item in recovery) item.wire],
    if (logicalKey != null) 'logicalKey': logicalKey,
    if (sessionGeneration != null) 'sessionGeneration': sessionGeneration,
    if (approvalTier != null) 'approvalTier': approvalTier!.wire,
    if (detail != null) 'detail': detail,
  };
}

/// Result of sidebar / recent / search: allowed mapped sessions of the current
/// identity, or a refusal with no entries.
final class OfficialIdentityListResult {
  const OfficialIdentityListResult._({
    required this.allowed,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
    this.entries = const <OfficialSessionMapping>[],
    this.detail,
  });

  factory OfficialIdentityListResult.allow(
    List<OfficialSessionMapping> entries,
  ) => OfficialIdentityListResult._(
    allowed: true,
    entries: List<OfficialSessionMapping>.unmodifiable(entries),
  );

  factory OfficialIdentityListResult.deny(
    OfficialIdentityDenial denial, {
    List<OfficialIdentityRecovery> recovery = const <OfficialIdentityRecovery>[],
    String? detail,
  }) => OfficialIdentityListResult._(
    allowed: false,
    denial: denial,
    recovery: List<OfficialIdentityRecovery>.unmodifiable(recovery),
    detail: detail,
  );

  final bool allowed;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;
  final List<OfficialSessionMapping> entries;
  final String? detail;

  bool get refused => !allowed;
  String get code => allowed ? 'allowed' : denial!.wire;

  List<String> get sessionIds => <String>[
    for (final entry in entries) entry.sessionId,
  ];

  Map<String, Object?> toJson() => <String, Object?>{
    'allowed': allowed,
    'code': code,
    if (denial != null) 'denial': denial!.wire,
    'recovery': <Object?>[for (final item in recovery) item.wire],
    'entries': <Object?>[for (final entry in entries) entry.toJson()],
    if (detail != null) 'detail': detail,
  };
}

/// Validated fork plan. The caller creates the new session and commits a new
/// mapping with these values; the source mapping is untouched until fenced.
final class OfficialIdentityForkPlan {
  const OfficialIdentityForkPlan({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.sourceLogicalKey,
    required this.newLogicalKey,
    required this.sourceSessionId,
    required this.sourceSessionGeneration,
    required this.newSessionId,
    required this.newSessionGeneration,
    required this.newConversationId,
    required this.authGeneration,
    required this.personaVersion,
    required this.bindingDigest,
    this.workspaceId,
    required this.createdAtMs,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final String sourceLogicalKey;
  final String newLogicalKey;
  final String sourceSessionId;
  final int sourceSessionGeneration;
  final String newSessionId;

  /// Strictly greater than the source generation and every tombstone of both
  /// the source and the new logical key.
  final int newSessionGeneration;
  final String newConversationId;
  final int authGeneration;
  final int personaVersion;
  final String bindingDigest;
  final String? workspaceId;
  final int createdAtMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiProfileId': aiProfileId,
    'aiAccountId': aiAccountId,
    'sourceLogicalKey': sourceLogicalKey,
    'newLogicalKey': newLogicalKey,
    'sourceSessionId': sourceSessionId,
    'sourceSessionGeneration': sourceSessionGeneration,
    'newSessionId': newSessionId,
    'newSessionGeneration': newSessionGeneration,
    'newConversationId': newConversationId,
    'authGeneration': authGeneration,
    'personaVersion': personaVersion,
    'bindingDigest': bindingDigest,
    if (workspaceId != null) 'workspaceId': workspaceId,
    'createdAtMs': createdAtMs,
  };
}

/// Result of a fork re-check.
final class OfficialIdentityForkResult {
  const OfficialIdentityForkResult._({
    required this.allowed,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
    this.plan,
    this.detail,
  });

  factory OfficialIdentityForkResult.allow(OfficialIdentityForkPlan plan) =>
      OfficialIdentityForkResult._(allowed: true, plan: plan);

  factory OfficialIdentityForkResult.deny(
    OfficialIdentityDenial denial, {
    List<OfficialIdentityRecovery> recovery = const <OfficialIdentityRecovery>[],
    String? detail,
  }) => OfficialIdentityForkResult._(
    allowed: false,
    denial: denial,
    recovery: List<OfficialIdentityRecovery>.unmodifiable(recovery),
    detail: detail,
  );

  final bool allowed;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;
  final OfficialIdentityForkPlan? plan;
  final String? detail;

  bool get refused => !allowed;
  String get code => allowed ? 'allowed' : denial!.wire;

  Map<String, Object?> toJson() => <String, Object?>{
    'allowed': allowed,
    'code': code,
    if (denial != null) 'denial': denial!.wire,
    'recovery': <Object?>[for (final item in recovery) item.wire],
    if (plan != null) 'plan': plan!.toJson(),
    if (detail != null) 'detail': detail,
  };
}

/// Result of a workspace-path re-check.
final class OfficialIdentityWorkspaceResult {
  const OfficialIdentityWorkspaceResult._({
    required this.allowed,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
    this.normalizedPath,
    this.approvedRoot,
    this.detail,
  });

  factory OfficialIdentityWorkspaceResult.allow({
    required String normalizedPath,
    required String approvedRoot,
  }) => OfficialIdentityWorkspaceResult._(
    allowed: true,
    normalizedPath: normalizedPath,
    approvedRoot: approvedRoot,
  );

  factory OfficialIdentityWorkspaceResult.deny(
    OfficialIdentityDenial denial, {
    List<OfficialIdentityRecovery> recovery = const <OfficialIdentityRecovery>[],
    String? normalizedPath,
    String? detail,
  }) => OfficialIdentityWorkspaceResult._(
    allowed: false,
    denial: denial,
    recovery: List<OfficialIdentityRecovery>.unmodifiable(recovery),
    normalizedPath: normalizedPath,
    detail: detail,
  );

  final bool allowed;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;
  final String? normalizedPath;
  final String? approvedRoot;
  final String? detail;

  bool get refused => !allowed;
  String get code => allowed ? 'allowed' : denial!.wire;

  Map<String, Object?> toJson() => <String, Object?>{
    'allowed': allowed,
    'code': code,
    if (denial != null) 'denial': denial!.wire,
    'recovery': <Object?>[for (final item in recovery) item.wire],
    if (normalizedPath != null) 'normalizedPath': normalizedPath,
    if (approvedRoot != null) 'approvedRoot': approvedRoot,
    if (detail != null) 'detail': detail,
  };
}

final class _GateContext {
  const _GateContext._({
    this.identity,
    this.store,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
  });

  final OfficialIdentity? identity;
  final OfficialSessionMappingStore? store;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;

  bool get ok => denial == null;
}

final class _Target {
  const _Target._({
    this.mapping,
    this.denial,
    this.recovery = const <OfficialIdentityRecovery>[],
    this.detail,
  });

  final OfficialSessionMapping? mapping;
  final OfficialIdentityDenial? denial;
  final List<OfficialIdentityRecovery> recovery;
  final String? detail;

  bool get ok => denial == null;
}

final class _PathInfo {
  const _PathInfo(this.value, {required this.caseInsensitive});

  final String value;
  final bool caseInsensitive;
}

/// Runtime identity/permission gate. See the library docs for the operation
/// rules. All methods are safe to call repeatedly; nothing is cached between
/// calls except what the injected providers return.
final class OfficialIdentityGate {
  OfficialIdentityGate({
    required Future<OfficialSessionMappingStore> Function() mappingStoreLoader,
    required OfficialIdentity? Function() activeIdentity,
    List<String> Function(OfficialIdentity identity)? approvedWorkspaceRoots,
    int Function()? nowMs,
  }) : _mappingStoreLoader = mappingStoreLoader,
       _activeIdentity = activeIdentity,
       _approvedWorkspaceRoots =
           approvedWorkspaceRoots ??
           ((OfficialIdentity _) => const <String>[]),
       _nowMs = nowMs ?? _systemNowMs;

  final Future<OfficialSessionMappingStore> Function() _mappingStoreLoader;
  final OfficialIdentity? Function() _activeIdentity;
  final List<String> Function(OfficialIdentity identity) _approvedWorkspaceRoots;
  final int Function() _nowMs;

  static int _systemNowMs() => DateTime.now().toUtc().millisecondsSinceEpoch;

  // ---------------------------------------------------------------- listings

  /// Every active mapped session of the current identity, newest first.
  Future<OfficialIdentityListResult> sidebar() => _list();

  /// The newest [limit] active mapped sessions of the current identity.
  Future<OfficialIdentityListResult> recent({int limit = 20}) async {
    if (limit < 1) {
      return OfficialIdentityListResult.deny(
        OfficialIdentityDenial.invalidRequest,
        detail: 'limit',
      );
    }
    final result = await _list();
    if (!result.allowed) return result;
    return OfficialIdentityListResult.allow(
      result.entries.take(limit).toList(growable: false),
    );
  }

  /// Searches only mapped sessions of the current identity. [candidateSessionIds]
  /// (for example ids returned by an index or a private search) are intersected
  /// with the current identity's mappings, so a foreign-account candidate can
  /// never leak. With no candidates, the current identity's mapping metadata is
  /// searched (AI name, conversation/session/workspace id); message text is not
  /// stored in the public mapping archive.
  Future<OfficialIdentityListResult> search(
    String query, {
    Iterable<String> candidateSessionIds = const <String>[],
  }) async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityListResult.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final identity = ctx.identity!;
    final store = ctx.store!;
    final candidates = <String>{
      for (final id in candidateSessionIds)
        if (id.trim().isNotEmpty) id.trim(),
    };
    final needle = query.trim().toLowerCase();
    final entries = _eligibleMappings(identity, store).where((mapping) {
      if (candidates.isNotEmpty && !candidates.contains(mapping.sessionId)) {
        return false;
      }
      if (needle.isEmpty) return true;
      return mapping.aiDisplayName.toLowerCase().contains(needle) ||
          mapping.conversationId.toLowerCase().contains(needle) ||
          mapping.sessionId.toLowerCase().contains(needle) ||
          (mapping.workspaceId?.toLowerCase().contains(needle) ?? false);
    }).toList()..sort(_newestFirst);
    return OfficialIdentityListResult.allow(entries);
  }

  // -------------------------------------------------------------- operations

  /// Export requires an active mapping of the current identity, the exact
  /// current session generation and an explicit [approved] decision.
  Future<OfficialIdentityDecision> exportSession({
    required String sessionId,
    required int sessionGeneration,
    required bool approved,
  }) async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityDecision.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final target = _resolveTarget(ctx, sessionId, sessionGeneration);
    if (!target.ok) {
      return OfficialIdentityDecision.deny(
        target.denial!,
        recovery: target.recovery,
        detail: target.detail,
      );
    }
    final mapping = target.mapping!;
    if (!approved) {
      return OfficialIdentityDecision.deny(
        OfficialIdentityDenial.approvalRequired,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reapprove,
        ],
        logicalKey: mapping.logicalKey,
        sessionGeneration: mapping.sessionGeneration,
      );
    }
    return OfficialIdentityDecision.allow(
      logicalKey: mapping.logicalKey,
      sessionGeneration: mapping.sessionGeneration,
    );
  }

  /// Fork re-check. Returns a validated plan for a new session generation under
  /// the same owner/AI scope; it does not mutate the mapping store.
  Future<OfficialIdentityForkResult> forkSession({
    required String sessionId,
    required int sessionGeneration,
    required String newSessionId,
    required String newConversationId,
    String? workspaceId,
  }) async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityForkResult.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final identity = ctx.identity!;
    final store = ctx.store!;
    final target = _resolveTarget(ctx, sessionId, sessionGeneration);
    if (!target.ok) {
      return OfficialIdentityForkResult.deny(
        target.denial!,
        recovery: target.recovery,
        detail: target.detail,
      );
    }
    final source = target.mapping!;
    final newSession = newSessionId.trim();
    final newConversation = newConversationId.trim();
    if (newSession.isEmpty || newConversation.isEmpty) {
      return OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.invalidRequest,
        detail: 'fork identity',
      );
    }
    if (newSession == source.sessionId) {
      return OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.forkConflict,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.selectAnotherSession,
        ],
        detail: 'new session reuses source',
      );
    }
    // A fork (or any new mapping) may never reuse a session id this store has
    // already seen — live, retired or revoked. That would resurrect an old
    // generation through a different logical key.
    if (store.ownerKeyForSession(newSession) != null) {
      return OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.forkConflict,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.selectAnotherSession,
        ],
        detail: 'new session already known',
      );
    }
    final newKey = officialSessionLogicalKey(
      identity.ownerAccountId,
      identity.aiProfileId,
      newConversation,
    );
    final existingNew = store.mappingFor(newKey);
    final sameKey = newKey == source.logicalKey;
    if (!sameKey && existingNew != null && existingNew.isActive) {
      return OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.forkConflict,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.selectAnotherSession,
        ],
        detail: 'target conversation already mapped',
      );
    }
    if (store.isFenced(source.logicalKey, sessionId: newSession) ||
        store.isFenced(newKey, sessionId: newSession) ||
        (!sameKey &&
            existingNew != null &&
            existingNew.sessionId == newSession)) {
      return OfficialIdentityForkResult.deny(
        OfficialIdentityDenial.forkConflict,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.selectAnotherSession,
        ],
        detail: 'new session is fenced',
      );
    }
    final newGeneration =
        math.max(
          math.max(
            source.sessionGeneration,
            store.latestGenerationFor(source.logicalKey),
          ),
          store.latestGenerationFor(newKey),
        ) +
        1;
    return OfficialIdentityForkResult.allow(
      OfficialIdentityForkPlan(
        ownerAccountId: identity.ownerAccountId,
        aiProfileId: identity.aiProfileId,
        aiAccountId: identity.aiAccountId,
        sourceLogicalKey: source.logicalKey,
        newLogicalKey: newKey,
        sourceSessionId: source.sessionId,
        sourceSessionGeneration: source.sessionGeneration,
        newSessionId: newSession,
        newSessionGeneration: newGeneration,
        newConversationId: newConversation,
        authGeneration: identity.authGeneration,
        personaVersion: identity.personaVersion,
        bindingDigest: identity.bindingDigest,
        workspaceId: workspaceId ?? source.workspaceId,
        createdAtMs: _nowMs(),
      ),
    );
  }

  /// Subtask re-check: inherits the current identity and may narrow but never
  /// widen [inheritedTier].
  Future<OfficialIdentityDecision> subtask({
    required String sessionId,
    required int sessionGeneration,
    required OfficialApprovalTier inheritedTier,
    required OfficialApprovalTier requestedTier,
  }) async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityDecision.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final target = _resolveTarget(ctx, sessionId, sessionGeneration);
    if (!target.ok) {
      return OfficialIdentityDecision.deny(
        target.denial!,
        recovery: target.recovery,
        detail: target.detail,
      );
    }
    if (requestedTier.rank > inheritedTier.rank) {
      return OfficialIdentityDecision.deny(
        OfficialIdentityDenial.permissionWidening,
        logicalKey: target.mapping!.logicalKey,
        sessionGeneration: target.mapping!.sessionGeneration,
        detail: 'requested tier exceeds inherited tier',
      );
    }
    return OfficialIdentityDecision.allow(
      logicalKey: target.mapping!.logicalKey,
      sessionGeneration: target.mapping!.sessionGeneration,
      approvalTier: requestedTier,
    );
  }

  /// Workspace re-check: [path] must be inside an approved root for the
  /// current identity.
  Future<OfficialIdentityWorkspaceResult> workspace({required String path}) async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityWorkspaceResult.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final normalized = _normalizePath(path);
    if (normalized == null) {
      return OfficialIdentityWorkspaceResult.deny(
        OfficialIdentityDenial.invalidRequest,
        detail: 'workspace path',
      );
    }
    List<String> roots;
    try {
      roots = _approvedWorkspaceRoots(ctx.identity!);
    } catch (_) {
      roots = const <String>[];
    }
    if (roots.isEmpty) {
      return OfficialIdentityWorkspaceResult.deny(
        OfficialIdentityDenial.workspaceNotApproved,
        recovery: const <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.chooseApprovedWorkspace,
        ],
        normalizedPath: normalized.value,
      );
    }
    for (final root in roots) {
      final normalizedRoot = _normalizePath(root);
      if (normalizedRoot == null) continue;
      if (_isWithin(normalizedRoot, normalized)) {
        return OfficialIdentityWorkspaceResult.allow(
          normalizedPath: normalized.value,
          approvedRoot: root,
        );
      }
    }
    return OfficialIdentityWorkspaceResult.deny(
      OfficialIdentityDenial.workspaceOutsideRoot,
      recovery: const <OfficialIdentityRecovery>[
        OfficialIdentityRecovery.chooseApprovedWorkspace,
      ],
      normalizedPath: normalized.value,
    );
  }

  // ---------------------------------------------------------------- internals

  Future<OfficialIdentityListResult> _list() async {
    final ctx = await _load();
    if (!ctx.ok) {
      return OfficialIdentityListResult.deny(
        ctx.denial!,
        recovery: ctx.recovery,
      );
    }
    final entries = _eligibleMappings(ctx.identity!, ctx.store!).toList()
      ..sort(_newestFirst);
    return OfficialIdentityListResult.allow(entries);
  }

  Future<_GateContext> _load() async {
    OfficialIdentity? identity;
    try {
      identity = _activeIdentity();
    } catch (_) {
      identity = null;
    }
    if (identity == null || !identity.isComplete) {
      return const _GateContext._(
        denial: OfficialIdentityDenial.noActiveIdentity,
        recovery: <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );
    }
    final OfficialSessionMappingStore store;
    try {
      store = await _mappingStoreLoader();
    } catch (_) {
      return const _GateContext._(
        denial: OfficialIdentityDenial.mappingUnavailable,
        recovery: <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    }
    return _GateContext._(identity: identity, store: store);
  }

  Iterable<OfficialSessionMapping> _eligibleMappings(
    OfficialIdentity identity,
    OfficialSessionMappingStore store,
  ) => store.mappings.where(
    (mapping) =>
        mapping.isActive &&
        _identityMatches(mapping, identity) &&
        _bindingStampMatches(mapping, identity) &&
        !store.isFenced(
          mapping.logicalKey,
          sessionId: mapping.sessionId,
          sessionGeneration: mapping.sessionGeneration,
        ),
  );

  static bool _identityMatches(
    OfficialSessionMapping mapping,
    OfficialIdentity identity,
  ) =>
      mapping.ownerAccountId == identity.ownerAccountId &&
      mapping.aiProfileId == identity.aiProfileId &&
      mapping.aiAccountId == identity.aiAccountId;

  static bool _bindingStampMatches(
    OfficialSessionMapping mapping,
    OfficialIdentity identity,
  ) =>
      mapping.authGeneration == identity.authGeneration &&
      mapping.personaVersion == identity.personaVersion &&
      mapping.bindingDigest == identity.bindingDigest;

  static int _newestFirst(
    OfficialSessionMapping a,
    OfficialSessionMapping b,
  ) {
    final byUpdated = b.updatedAtMs.compareTo(a.updatedAtMs);
    if (byUpdated != 0) return byUpdated;
    final byCreated = b.createdAtMs.compareTo(a.createdAtMs);
    if (byCreated != 0) return byCreated;
    return a.logicalKey.compareTo(b.logicalKey);
  }

  _Target _resolveTarget(
    _GateContext ctx,
    String sessionId,
    int sessionGeneration,
  ) {
    final store = ctx.store!;
    final identity = ctx.identity!;
    final id = sessionId.trim();
    if (id.isEmpty || sessionGeneration < 1) {
      return const _Target._(
        denial: OfficialIdentityDenial.invalidRequest,
        detail: 'session identity',
      );
    }
    final key = store.ownerKeyForSession(id);
    if (key == null) {
      return const _Target._(
        denial: OfficialIdentityDenial.mappingMissing,
        recovery: <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );
    }
    final mapping = store.mappingFor(key);
    if (mapping == null) {
      return const _Target._(
        denial: OfficialIdentityDenial.mappingMissing,
        recovery: <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );
    }
    // Cross-account/AI is refused before any mapping state is revealed.
    if (!_identityMatches(mapping, identity)) {
      return const _Target._(
        denial: OfficialIdentityDenial.identityMismatch,
        recovery: <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );
    }
    switch (mapping.state) {
      case OfficialSessionMappingState.revoked:
        return const _Target._(
          denial: OfficialIdentityDenial.mappingRevoked,
          recovery: <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
        );
      case OfficialSessionMappingState.retired:
        return const _Target._(
          denial: OfficialIdentityDenial.mappingRetired,
          recovery: <OfficialIdentityRecovery>[
            OfficialIdentityRecovery.reenter,
            OfficialIdentityRecovery.rebuild,
          ],
        );
      case OfficialSessionMappingState.needsRebuild:
        return const _Target._(
          denial: OfficialIdentityDenial.mappingNeedsRebuild,
          recovery: <OfficialIdentityRecovery>[
            OfficialIdentityRecovery.reenter,
            OfficialIdentityRecovery.rebuild,
          ],
        );
      case OfficialSessionMappingState.active:
        break;
    }
    if (mapping.sessionId != id ||
        mapping.sessionGeneration != sessionGeneration) {
      return const _Target._(
        denial: OfficialIdentityDenial.staleGeneration,
        recovery: <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    }
    if (store.isFenced(
      key,
      sessionId: id,
      sessionGeneration: sessionGeneration,
    )) {
      return const _Target._(
        denial: OfficialIdentityDenial.staleGeneration,
        recovery: <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    }
    if (!_bindingStampMatches(mapping, identity)) {
      return const _Target._(
        denial: OfficialIdentityDenial.staleAuthorization,
        recovery: <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    }
    return _Target._(mapping: mapping);
  }
}

// ---------------------------------------------------------------------------
// Lexical workspace-path containment (no package:path dependency; works for
// POSIX/Android paths, Windows drive paths and UNC paths).
// ---------------------------------------------------------------------------

_PathInfo? _normalizePath(String raw) {
  if (raw.isEmpty || raw.contains('\u0000')) return null;
  final value = raw.replaceAll('\\', '/');
  final String prefix;
  final String rest;
  final bool caseInsensitive;
  if (RegExp(r'^[A-Za-z]:/').hasMatch(value)) {
    prefix = '${value.substring(0, 2).toLowerCase()}/';
    rest = value.substring(3);
    caseInsensitive = true;
  } else if (value.startsWith('//')) {
    prefix = '//';
    rest = value.substring(2);
    caseInsensitive = true;
  } else if (value.startsWith('/')) {
    prefix = '/';
    rest = value.substring(1);
    caseInsensitive = false;
  } else {
    return null;
  }
  final parts = <String>[];
  for (final segment in rest.split('/')) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
      continue;
    }
    parts.add(segment);
  }
  if (prefix == '//') {
    if (parts.length < 2) return null;
    return _PathInfo('//${parts.join('/')}', caseInsensitive: true);
  }
  if (prefix == '/') {
    return _PathInfo(
      parts.isEmpty ? '/' : '/${parts.join('/')}',
      caseInsensitive: false,
    );
  }
  return _PathInfo('$prefix${parts.join('/')}', caseInsensitive: caseInsensitive);
}

bool _isWithin(_PathInfo root, _PathInfo target) {
  final r = root.caseInsensitive ? root.value.toLowerCase() : root.value;
  final t = target.caseInsensitive ? target.value.toLowerCase() : target.value;
  if (r == '/') return t.startsWith('/');
  if (r.endsWith('/')) return t.startsWith(r);
  return t == r || t.startsWith('$r/');
}
