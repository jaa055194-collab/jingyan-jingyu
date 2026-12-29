/// R3/G3a PR2 integration layer: PR1 local material -> canonical core
/// `AgentPresetBinding` -> runtime binding delivery
/// (`jingyu/official_runtime` / `bindAgentMaterial` / `revokeAgentBinding`).
///
/// Flow:
///  - [buildOfficialAgentMaterial] mints a canonical core binding from one
///    captured [LocalAgentRequestSnapshot] and maps it into the wire
///    [OfficialAgentMaterial] the private runtime driver receives.
///  - [OfficialAgentBindingSync] resolves the current active local binding for
///    an [OfficialUiExpectation], captures one request snapshot, builds the
///    material and delivers it through the runtime client (or an injected
///    invoker); revocation and change-triggered withdrawal go through
///    `revokeAgentBinding`.
///
/// Security / honesty:
///  - Persona text only travels inside the material JSON sent to the private
///    MethodChannel. Nothing here logs it, emits it on a status stream or puts
///    it into an exception/receipt; errors name a field or a stable code only.
///  - A publish is attempted only while the expectation still names the
///    current active local binding (owner, `aiProfileId`, `authGeneration`,
///    `personaVersion` and, when present, the local evidence `bindingDigest`).
///    Missing, retired or mismatched expectations return `null`; an old
///    generation is never sent.
///  - Native/transport failures never throw to the UI: a failed delivery is a
///    rejected receipt (`accepted=false` + stable reason code), or `null` when
///    there was nothing deliverable. A rejection is never reported as success.
library;

import 'package:jingyu_core/agent_preset.dart';

import 'official_agent_binding_channel.dart';
import 'official_history_source.dart';
import 'official_local_material.dart';
import 'official_local_provider.dart';
import 'official_runtime_client.dart';
import 'official_runtime_models.dart';
import 'official_web_models.dart';

int _systemNowMs() => DateTime.now().millisecondsSinceEpoch;

/// Builds the runtime binding material for one captured local request.
///
/// Mints a canonical core [AgentPresetBinding] with
/// [AgentPresetBinding.create] (`ownerAccountId`/`aiProfileId`/`aiAccountId`/
/// `aiDisplayName` from the local profile, `conversationId` from the binding
/// evidence, persona version/digest from the profile, `authGeneration` from
/// the snapshot, `state: active`, `presetId: jingyu-persona`, the model scope
/// and `runtimeGeneration`/`sessionId` passed in). Its `bindingDigest` is the
/// core canonical digest — NOT the PR1 local evidence digest
/// (`snapshot.bindingDigest`); the two have different semantics and are
/// deliberately not compared.
///
/// Then maps the core binding's `toJson()` into [OfficialAgentBinding] (all
/// non-null optional keys preserved) and fills the persona section with the
/// whitelist-projected text verbatim (braces are never interpolated) and the
/// matching version/digest, the T1 snapshot as `time`, and the mapped
/// memory-source label.
///
/// Invariants validated here (fail closed with [FormatException], never with
/// persona text in the message):
///  - `binding` and `persona` carry the same version/digest from the local
///    profile;
///  - when `time.authorizationSource == 'local_agent_binding'`,
///    `time.authorizationVersion == binding.authGeneration` (the T1/core
///    projector requires the same);
///  - [runtimeGeneration] and [nowMs] are non-negative;
///  - the model scope is restricted (`restricted: true`); it is either the
///    optional [modelScope] override or `profile.modelScope`, defaulting to an
///    empty restricted scope.
///
/// [nowMs] becomes the core binding's `createdAtMs`/`updatedAtMs`.
OfficialAgentMaterial buildOfficialAgentMaterial({
  required LocalAgentRequestSnapshot snapshot,
  required int runtimeGeneration,
  String? sessionId,
  required int nowMs,
  OfficialAgentModelScope? modelScope,
  bool localOnly = false,
}) {
  final profile = snapshot.profile;
  final binding = snapshot.binding;
  if (runtimeGeneration < 0) {
    throw const FormatException(
      'invalid material field: binding.runtimeGeneration',
    );
  }
  if (nowMs < 0) {
    throw const FormatException('invalid material field: binding.createdAtMs');
  }
  if (profile.presetId != OfficialAgentBindingContract.presetId) {
    throw const FormatException('invalid material field: binding.presetId');
  }
  if (binding.ownerAccountId != profile.ownerAccountId ||
      binding.aiProfileId != profile.aiProfileId ||
      binding.aiAccountId != profile.aiAccountId) {
    throw const FormatException('invalid material field: binding.ownerAccountId');
  }
  // The persona section must describe exactly the persona snapshot the binding
  // was minted for.
  if (binding.personaVersion != profile.persona.version ||
      binding.personaDigest != profile.persona.digest) {
    throw const FormatException('invalid material field: persona.digest');
  }
  final time = snapshot.time;
  if (time.authorizationSource == localAgentAuthorizationSource &&
      time.authorizationVersion != binding.authGeneration) {
    throw const FormatException(
      'invalid material field: time.authorizationVersion',
    );
  }

  final coreBinding = AgentPresetBinding.create(
    presetId: OfficialAgentBindingContract.presetId,
    sessionId: sessionId,
    runtimeGeneration: runtimeGeneration,
    ownerAccountId: profile.ownerAccountId,
    aiProfileId: profile.aiProfileId,
    aiAccountId: profile.aiAccountId,
    aiDisplayName: profile.aiDisplayName,
    // The local authorization can predate the first session. Use the exact
    // same logical conversation as the empty local seed, without changing
    // the persisted authorization or inventing a host conversation.
    conversationId: binding.evidence.conversationId ??
        (localOnly && sessionId != null
            ? officialLocalConversationId(profile.aiProfileId)
            : null),
    personaVersion: profile.persona.version,
    personaDigest: profile.persona.digest,
    authGeneration: binding.authGeneration,
    state: AgentPresetState.active,
    createdAtMs: nowMs,
    updatedAtMs: nowMs,
    modelScope: _coreModelScope(modelScope ?? _scopeFromProfile(profile.modelScope)),
  );
  // Mapping through toJson keeps every non-null optional key (sessionId,
  // conversationId, retiredReason) and validates the core output against the
  // wire invariants at the same time.
  final wireBinding = OfficialAgentBinding.fromJson(coreBinding.toJson());
  if (wireBinding.personaVersion != profile.persona.version ||
      wireBinding.personaDigest != profile.persona.digest) {
    throw const FormatException('invalid material field: persona.digest');
  }
  final material = OfficialAgentMaterial(
    schemaVersion: OfficialAgentBindingContract.schemaVersion,
    account: profile.ownerAccountId,
    binding: wireBinding,
    preset: const OfficialAgentPresetRef(
      id: OfficialAgentBindingContract.presetId,
      interpolate: false,
      complete: true,
    ),
    persona: OfficialAgentPersonaMaterial(
      version: profile.persona.version,
      digest: profile.persona.digest,
      prompt: profile.persona.text,
    ),
    time: time,
    memorySource: _wireMemorySource(snapshot.memorySource),
  );
  // Fail closed: throws FormatException if any delivery invariant is broken.
  material.toJson();
  return material;
}

OfficialAgentModelScope _scopeFromProfile(LocalModelScope? scope) {
  if (scope == null) {
    return const OfficialAgentModelScope(
      providers: <String>[],
      models: <String>[],
      restricted: true,
    );
  }
  return OfficialAgentModelScope(
    providers: List<String>.unmodifiable(scope.providers),
    models: List<String>.unmodifiable(scope.models),
    restricted: scope.restricted,
  );
}

AgentModelScope _coreModelScope(OfficialAgentModelScope scope) {
  if (!scope.restricted) {
    throw const FormatException(
      'invalid material field: binding.modelScope.restricted',
    );
  }
  return AgentModelScope(
    providers: List<String>.unmodifiable(scope.providers),
    models: List<String>.unmodifiable(scope.models),
    restricted: true,
  );
}

OfficialAgentMemorySource _wireMemorySource(LocalMemorySource source) {
  switch (source.kind) {
    case LocalMemorySourceKind.none:
      return const OfficialAgentMemorySource(
        kind: OfficialAgentMemoryKind.none,
        revision: 0,
      );
    case LocalMemorySourceKind.ownerRecallAuthorized:
      final revision = source.recallRevision;
      if (revision == null || revision < 0) {
        throw const FormatException(
          'invalid material field: memorySource.revision',
        );
      }
      return OfficialAgentMemorySource(
        kind: OfficialAgentMemoryKind.ownerRecallAuthorized,
        revision: revision,
      );
  }
}

String _reasonForCode(String? code) =>
    code != null && OfficialAgentBindingReason.all.contains(code)
    ? code
    : OfficialAgentBindingReason.runtimeUnavailable;

/// Last binding this sync delivered successfully for one `(owner, aiProfileId)`
/// pair, used by [OfficialAgentBindingSync.revokeIfChanged] to withdraw
/// obsolete material. One owner may hold several published AIs at once
/// (the PR1 ledger and the native coordinator both support that); records are
/// never collapsed to a single per-owner entry.
class _PublishedBinding {
  const _PublishedBinding({
    required this.ownerAccountId,
    required this.aiProfileId,
    required this.aiAccountId,
    required this.authGeneration,
    required this.personaVersion,
    required this.bindingDigest,
    this.pendingRevoke = false,
  });

  final String ownerAccountId;
  final String aiProfileId;
  final String aiAccountId;
  final int authGeneration;
  final int personaVersion;

  /// Local ledger evidence digest of the captured binding (not the canonical
  /// runtime binding digest). Together with [authGeneration]/[personaVersion]
  /// it identifies the exact local evidence that was published.
  final String bindingDigest;

  /// True when a runtime withdrawal for this record was rejected/failed and
  /// must be retried by the next [OfficialAgentBindingSync.revokeIfChanged]
  /// even if no other change happened.
  final bool pendingRevoke;

  String get key => '$ownerAccountId\u0000$aiProfileId';

  _PublishedBinding withPendingRevoke(bool pending) => _PublishedBinding(
    ownerAccountId: ownerAccountId,
    aiProfileId: aiProfileId,
    aiAccountId: aiAccountId,
    authGeneration: authGeneration,
    personaVersion: personaVersion,
    bindingDigest: bindingDigest,
    pendingRevoke: pending,
  );

  bool namesExpectation(OfficialUiExpectation expectation) =>
      expectation.accountId == ownerAccountId &&
      (expectation.aiId == aiProfileId || expectation.aiId == aiAccountId);

  /// Whether [expectation] still names this published binding identity. A
  /// runtime restart (new runtimeGeneration) does not make it obsolete; a
  /// persona/authorization change bumps authGeneration and does.
  bool matchesExpectation(OfficialUiExpectation expectation) =>
      namesExpectation(expectation) &&
      expectation.authGeneration == authGeneration &&
      (expectation.personaVersion == null ||
          expectation.personaVersion == personaVersion) &&
      (expectation.bindingDigest == null ||
          expectation.bindingDigest == bindingDigest);
}

/// Publishes local agent material to the private runtime driver and withdraws
/// it on revocation/change.
///
/// The PR1 local ledger ([OfficialLocalAgentService]) stays the source of
/// truth for profiles, bindings and `authGeneration`; this sync only reads it.
/// It never publishes a retired binding or an expectation that does not match
/// the current active binding, and it never fabricates an accepted receipt.
///
/// Construct with the real [OfficialRuntimeClient] (production), or with
/// [OfficialAgentBindingSync.withInvoker] to wire a test/fake invoker.
class OfficialAgentBindingSync {
  /// Production wiring: [runtime] is the shared `jingyu/official_runtime`
  /// client; [nowMs] is the wall clock used only when the ledger binding has
  /// no `createdAtMs`.
  OfficialAgentBindingSync({
    required this.service,
    required this.runtime,
    int Function()? nowMs,
  }) : _channel = null,
       _nowMs = nowMs ?? _systemNowMs;

  /// Test/callback wiring: one invoker with the same contract as the client's
  /// `MethodChannel` call (`(method, args) -> raw result`).
  OfficialAgentBindingSync.withInvoker({
    required this.service,
    required OfficialRuntimeInvoker invoke,
    int Function()? nowMs,
  }) : runtime = null,
       _channel = OfficialAgentBindingChannel(invoke: invoke),
       _nowMs = nowMs ?? _systemNowMs;

  final OfficialLocalAgentService service;

  /// Shared runtime client (null when constructed [withInvoker]).
  final OfficialRuntimeClient? runtime;
  final OfficialAgentBindingChannel? _channel;
  final int Function() _nowMs;

  /// Accepted publishes, keyed by `ownerAccountId\u0000aiProfileId`. Multiple
  /// AIs per owner can be held at once; a rejected/failed withdrawal keeps its
  /// record (marked pending) so the next reconciliation retries it.
  final Map<String, _PublishedBinding> _published = <String, _PublishedBinding>{};

  Iterable<_PublishedBinding> _recordsMatching(String account, String? aiId) {
    final target = account.trim();
    final ai = aiId?.trim();
    return _published.values
        .where((record) {
          if (record.ownerAccountId != target) return false;
          if (aiId == null) return true;
          return record.aiProfileId == ai || record.aiAccountId == ai;
        })
        .toList(growable: false);
  }

  void _markPendingRevoke(Iterable<_PublishedBinding> records) {
    for (final record in records) {
      final current = _published[record.key];
      if (current == null || !identical(current, record)) continue;
      if (!current.pendingRevoke) {
        _published[record.key] = current.withPendingRevoke(true);
      }
    }
  }

  void _removePublished(Iterable<_PublishedBinding> records) {
    for (final record in records) {
      if (identical(_published[record.key], record)) {
        _published.remove(record.key);
      }
    }
  }

  /// True when [record] still has a matching active binding in the local PR1
  /// ledger (same owner/AI/evidence/generation). A retired, revoked or
  /// replaced binding (persona/grant/recall/policy/identity change) is never
  /// current.
  bool _recordIsActive(_PublishedBinding record) {
    final active = service.activeBindingFor(
      record.ownerAccountId,
      record.aiAccountId,
    );
    return active != null &&
        active.isActive &&
        active.ownerAccountId == record.ownerAccountId &&
        active.aiAccountId == record.aiAccountId &&
        active.aiProfileId == record.aiProfileId &&
        active.authGeneration == record.authGeneration &&
        active.personaVersion == record.personaVersion &&
        active.bindingDigest == record.bindingDigest;
  }

  /// Diff decision for one published record: keep it only while it is still a
  /// current active local binding, it is not awaiting a failed revoke, and
  /// (when [expectation] is provided) it belongs to that owner and — if that
  /// expectation names this AI — still matches its generation/persona/digest.
  /// An expectation naming another AI does not by itself make this AI obsolete:
  /// the ledger and the runtime may hold several AIs at once.
  bool _shouldKeep(
    _PublishedBinding record,
    OfficialUiExpectation? expectation,
  ) {
    if (record.pendingRevoke) return false;
    if (expectation != null) {
      if (expectation.accountId != record.ownerAccountId) return false;
      if (record.namesExpectation(expectation) &&
          !record.matchesExpectation(expectation)) {
        return false;
      }
    }
    return _recordIsActive(record);
  }

  Future<OfficialAgentBindingReceipt> _bind(OfficialAgentMaterial material) {
    final client = runtime;
    return client != null
        ? client.bindAgentMaterial(material)
        : _channel!.bindAgentMaterial(material);
  }

  Future<OfficialAgentBindingReceipt> _revokeRuntime({
    required String account,
    String? aiId,
  }) {
    final client = runtime;
    return client != null
        ? client.revokeAgentBinding(account: account, aiId: aiId)
        : _channel!.revokeAgentBinding(account: account, aiId: aiId);
  }

  OfficialAgentBindingReceipt _rejectedReceipt({
    required String account,
    required int generation,
    required String? code,
  }) => OfficialAgentBindingReceipt(
    accepted: false,
    account: account.trim(),
    generation: generation,
    reason: _reasonForCode(code),
  );

  /// Publishes material for [expectation] and returns the runtime receipt.
  ///
  /// Steps: match [expectation] against the current active local binding
  /// (owner, `aiId == profile.aiProfileId`, `authGeneration`, `personaVersion`
  /// and the local evidence `bindingDigest` when present); capture one request
  /// snapshot with [requestId] (default
  /// `'dsh-open:<authGeneration>:<runtimeGeneration ?? 0>'`); build the
  /// material; deliver it.
  ///
  /// Returns:
  ///  - `null` when nothing was sent — the expectation is stale/mismatched or
  ///    has no active binding (retired, revoked, persona changed, new
  ///    generation, other AI/account), or the local material failed its
  ///    delivery invariants;
  ///  - the runtime receipt otherwise. Rejections (`accepted == false` with a
  ///    stable reason code) are returned as-is; a transport/native
  ///    [OfficialRuntimeException] is reported as a rejected receipt with
  ///    `runtime_unavailable` (or its known reason code). Nothing is thrown.
  ///
  /// Retries with the same expectation reuse the same T1 snapshot
  /// (`time.snapshotId`) and produce the same material: the binding timestamps
  /// come from the ledger binding's `createdAtMs` when known, so a reconnect
  /// is byte-identical for the same binding.
  Future<OfficialAgentBindingReceipt?> publishForExpectation(
    OfficialUiExpectation expectation, {
    String? requestId,
  }) async {
    final owner = expectation.accountId;
    final aiId = expectation.aiId;
    final runtimeGeneration = expectation.runtimeGeneration ?? 0;
    try {
      if (owner.isEmpty || aiId.isEmpty) return null;
      if (expectation.expectedPresetId != localAgentPresetId) return null;
      final generation = expectation.authGeneration;
      if (generation < 1) return null;
      final expectedPersona = expectation.personaVersion;
      final expectedDigest = expectation.bindingDigest;

      // 1) The expectation must still name the current active local binding.
      final byGeneration = service.bindingForGeneration(generation);
      if (byGeneration == null || !byGeneration.isActive) return null;
      if (byGeneration.ownerAccountId != owner ||
          byGeneration.aiProfileId != aiId) {
        return null;
      }
      if (expectedPersona != null &&
          byGeneration.personaVersion != expectedPersona) {
        return null;
      }
      if (expectedDigest != null &&
          byGeneration.bindingDigest != expectedDigest) {
        return null;
      }
      final binding = service.activeBindingFor(
        owner,
        byGeneration.aiAccountId,
      );
      if (binding == null ||
          !binding.isActive ||
          binding.authGeneration != generation ||
          binding.aiProfileId != aiId) {
        return null;
      }
      final profile = service.profileFor(owner, binding.aiAccountId);
      if (profile == null) return null;
      if (profile.ownerAccountId != owner ||
          profile.aiAccountId != binding.aiAccountId ||
          profile.aiProfileId != aiId ||
          profile.presetId != localAgentPresetId ||
          profile.persona.version != binding.personaVersion ||
          profile.persona.digest != binding.personaDigest) {
        return null;
      }

      // 2) Capture the one T1 request snapshot. Re-resolving inside
      //    `captureRequest` can advance/retire the ledger (evidence changed
      //    between the match above and the capture), so re-check the captured
      //    binding before anything is built or sent.
      final effectiveRequestId =
          requestId ?? 'dsh-open:$generation:$runtimeGeneration';
      final snapshot = service.captureRequest(
        requestId: effectiveRequestId,
        aiAccountId: binding.aiAccountId,
        forLocalSession: expectation.sessionId != null,
      );
      if (snapshot == null) return null;
      final captured = snapshot.binding;
      if (!captured.isActive ||
          captured.authGeneration != generation ||
          captured.ownerAccountId != owner ||
          captured.aiProfileId != aiId ||
          captured.aiAccountId != binding.aiAccountId ||
          captured.bindingDigest != binding.bindingDigest) {
        return null;
      }
      if (expectedPersona != null && captured.personaVersion != expectedPersona) {
        return null;
      }
      if (expectedDigest != null && captured.bindingDigest != expectedDigest) {
        return null;
      }

      // 3) Build and deliver. A ledger binding with a creation timestamp keeps
      //    retries of the same binding byte-identical even if the wall clock
      //    moved; the T1 snapshot is reused by `(scope, requestId)`.
      final material = buildOfficialAgentMaterial(
        snapshot: snapshot,
        runtimeGeneration: runtimeGeneration,
        sessionId: expectation.sessionId,
        localOnly: service.localOnly,
        nowMs: captured.createdAtMs ?? _nowMs(),
      );
      final OfficialAgentBindingReceipt receipt;
      try {
        receipt = await _bind(material);
      } on OfficialRuntimeException catch (error) {
        return _rejectedReceipt(
          account: owner,
          generation: runtimeGeneration,
          code: error.code,
        );
      } on FormatException {
        // The native reply could not be verified (malformed receipt or a
        // mismatched bindingDigest). Never report it as success or record it
        // as published; no persona/native text is echoed.
        return _rejectedReceipt(
          account: owner,
          generation: runtimeGeneration,
          code: OfficialAgentBindingReason.invalidMaterial,
        );
      }
      if (receipt.accepted) {
        // Defensive: the channel/client already enforces this, but a custom
        // invoker path must never turn a mismatched acceptance into success.
        if (receipt.bindingDigest != material.binding.bindingDigest) {
          return _rejectedReceipt(
            account: owner,
            generation: runtimeGeneration,
            code: OfficialAgentBindingReason.invalidMaterial,
          );
        }
        final record = _PublishedBinding(
          ownerAccountId: owner,
          aiProfileId: captured.aiProfileId,
          aiAccountId: captured.aiAccountId,
          authGeneration: generation,
          personaVersion: captured.personaVersion,
          bindingDigest: captured.bindingDigest,
        );
        // Replaces any earlier record for the same (owner, AI) — the new
        // accepted material is the one now in effect for that AI.
        _published[record.key] = record;
      }
      return receipt;
    } on OfficialRuntimeException catch (error) {
      return _rejectedReceipt(
        account: owner,
        generation: runtimeGeneration,
        code: error.code,
      );
    } on FormatException {
      // Local material/ledger inconsistency: nothing was sent; honest absence.
      return null;
    } catch (_) {
      return _rejectedReceipt(
        account: owner,
        generation: runtimeGeneration,
        code: OfficialAgentBindingReason.runtimeUnavailable,
      );
    }
  }

  /// Withdraws runtime bindings for [account] (only [aiId]'s when given) and
  /// clears derived credentials. This only talks to the runtime; retiring the
  /// local ledger stays with PR1 (`setLocalGrant` / `revokeLocalAccount`).
  ///
  /// B1: a publish record is removed only when the runtime receipt is
  /// `accepted == true`. A rejected receipt (`accepted == false`), a missing
  /// channel/native [OfficialRuntimeException] (reported as a rejected receipt
  /// with a stable reason) or a transport error keeps the matching records
  /// marked pending, so the next [revokeIfChanged] / [revoke] retries them
  /// instead of pretending revocation succeeded. Never throws.
  Future<OfficialAgentBindingReceipt?> revoke({
    required String account,
    String? aiId,
  }) async {
    final target = account.trim();
    final matching = _recordsMatching(account, aiId);
    try {
      final receipt = await _revokeRuntime(account: account, aiId: aiId);
      if (receipt.accepted) {
        _removePublished(matching);
      } else {
        _markPendingRevoke(matching);
      }
      return receipt;
    } on OfficialRuntimeException catch (error) {
      _markPendingRevoke(matching);
      return _rejectedReceipt(
        account: target,
        generation: 0,
        code: error.code,
      );
    } catch (_) {
      _markPendingRevoke(matching);
      return null;
    }
  }

  /// Reconciles the runtime material this sync published against the current
  /// local active bindings for the owner named by [expectation].
  ///
  /// Diff-based and safe to call on every model/binding change (no-op when
  /// nothing became obsolete) and with the same expectation repeatedly:
  ///  - every published record that no longer matches a current active local
  ///    `(owner, ai)` binding (retired/revoked/replaced generation, persona or
  ///    auth change), or that belongs to another owner, or that is pending a
  ///    failed revoke, is withdrawn with one
  ///    `revokeAgentBinding(account, aiId: record.aiProfileId)` per AI;
  ///  - records of another AI that is still active are kept — an owner may
  ///    hold several AIs at once; a changed `nextExpectation` does not by
  ///    itself retire a still-active AI;
  ///  - when [expectation] names a record's AI, that record must also match
  ///    the expectation's generation/persona/digest;
  ///  - a rejected/failed withdrawal stays in the pending set and is retried
  ///    by the next call even without any new change; only an
  ///    `accepted == true` receipt removes a record.
  ///
  /// A plain runtime restart (new `runtimeGeneration`, same auth identity) is
  /// not treated as a change — the next publish re-delivers the material.
  /// Never throws.
  Future<void> revokeIfChanged(OfficialUiExpectation? expectation) async {
    try {
      final snapshot = _published.values.toList(growable: false);
      for (final record in snapshot) {
        if (!identical(_published[record.key], record)) continue;
        if (_shouldKeep(record, expectation)) continue;
        await revoke(
          account: record.ownerAccountId,
          aiId: record.aiProfileId,
        );
      }
    } catch (_) {
      // Never throw to the UI; revocation is idempotent and can be retried.
    }
  }
}
