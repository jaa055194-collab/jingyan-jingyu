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
    conversationId: binding.evidence.conversationId,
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

/// Last binding this sync delivered successfully for one owner, used by
/// [OfficialAgentBindingSync.revokeIfChanged] to withdraw obsolete material.
class _PublishedBinding {
  const _PublishedBinding({
    required this.aiProfileId,
    required this.aiAccountId,
    required this.authGeneration,
    required this.personaVersion,
  });

  final String aiProfileId;
  final String aiAccountId;
  final int authGeneration;
  final int personaVersion;

  /// Whether [expectation] still names this published binding identity. A
  /// runtime restart (new runtimeGeneration) does not make it obsolete; a
  /// persona/authorization change bumps authGeneration and does.
  bool matchesExpectation(OfficialUiExpectation expectation) =>
      expectation.aiId == aiProfileId &&
      expectation.authGeneration == authGeneration &&
      (expectation.personaVersion == null ||
          expectation.personaVersion == personaVersion);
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

  /// Last accepted publish per owner (in-memory hint for [revokeIfChanged]).
  final Map<String, _PublishedBinding> _published = <String, _PublishedBinding>{};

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
        nowMs: captured.createdAtMs ?? _nowMs(),
      );
      final receipt = await _bind(material);
      if (receipt.accepted) {
        _published[owner] = _PublishedBinding(
          aiProfileId: captured.aiProfileId,
          aiAccountId: captured.aiAccountId,
          authGeneration: generation,
          personaVersion: captured.personaVersion,
        );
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
  /// Returns `null` only for an unexpected non-runtime error; a missing
  /// channel/native `OfficialRuntimeException` is reported as a rejected
  /// receipt (`accepted=false`, reason from the exception code or
  /// `runtime_unavailable`). Never throws.
  Future<OfficialAgentBindingReceipt?> revoke({
    required String account,
    String? aiId,
  }) async {
    final target = account.trim();
    try {
      final receipt = await _revokeRuntime(account: account, aiId: aiId);
      if (receipt.accepted) {
        final published = _published[target];
        if (published != null &&
            (aiId == null ||
                aiId.trim() == published.aiProfileId ||
                aiId.trim() == published.aiAccountId)) {
          _published.remove(target);
        }
      }
      return receipt;
    } on OfficialRuntimeException catch (error) {
      return _rejectedReceipt(
        account: target,
        generation: 0,
        code: error.code,
      );
    } catch (_) {
      return null;
    }
  }

  /// Withdraws the runtime binding this sync published when [expectation] no
  /// longer matches it, or when the expectation is `null` / belongs to another
  /// account (logout, account switch, page closed). A matching expectation is
  /// a no-op. Safe to call on every expectation change; never throws.
  ///
  /// Note: a changed persona/authorization bumps `authGeneration` in the PR1
  /// ledger, so the old expectation no longer matches and its runtime binding
  /// is withdrawn here; a plain runtime restart (new `runtimeGeneration`, same
  /// auth identity) is not treated as a change — the next publish re-delivers
  /// the material.
  Future<void> revokeIfChanged(OfficialUiExpectation? expectation) async {
    try {
      final account = expectation?.accountId.trim() ?? '';
      // Owners that are no longer the expectation's owner (account switch/logout).
      for (final owner in _published.keys.toList()) {
        if (owner == account) continue;
        await revoke(account: owner);
      }
      if (expectation == null || account.isEmpty) {
        for (final owner in _published.keys.toList()) {
          await revoke(account: owner);
        }
        return;
      }
      final published = _published[account];
      if (published == null) return;
      if (published.matchesExpectation(expectation)) return;
      await revoke(account: account, aiId: published.aiProfileId);
    } catch (_) {
      // Never throw to the UI; revocation is idempotent and can be retried.
    }
  }
}
