// R3/G7 PR1 runtime identity/permission gate tests: every operation re-checks
// the active identity (owner + AI profile + AI account), the auth/persona/
// binding stamp and the exact session generation against the G3b mapping
// store. Covers sidebar/recent/search filtering, export approval, fork
// generation bump + tombstone bounds, subtask permission widening, workspace
// containment and fail-closed refusal codes/recovery hints. In-memory mapping
// store only; no host, no driver, no network.

import 'package:client_flutter/features/official_agent/official_identity_gate.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/official_session.dart';

const String _ownerA = 'owner-a';
const String _ownerB = 'owner-b';
const String _profileA = 'profile-a';
const String _aiAccountA = 'ai-account-a';
const String _aiAccountB = 'ai-account-b';
const String _convA = 'conv-a';
const String _convB = 'conv-b';
const String _convRevoked = 'conv-revoked';
const String _convRetired = 'conv-retired';
const String _convBOwner = 'conv-owner-b';
const String _convOtherAi = 'conv-other-ai';
const String _convStaleAuth = 'conv-stale-auth';
const String _convFork = 'conv-fork';
const String _digestA = 'digest-a';
const String _digestB = 'digest-b';
const String _wsA = 'ws-a';

const OfficialIdentity _identityA = OfficialIdentity(
  ownerAccountId: _ownerA,
  aiProfileId: _profileA,
  aiAccountId: _aiAccountA,
  authGeneration: 2,
  personaVersion: 1,
  bindingDigest: _digestA,
);

const OfficialIdentity _identityB = OfficialIdentity(
  ownerAccountId: _ownerB,
  aiProfileId: _profileA,
  aiAccountId: _aiAccountB,
  authGeneration: 3,
  personaVersion: 1,
  bindingDigest: _digestB,
);

/// Same account and AI, but a newer authorization generation: all mappings
/// stamped with auth generation 1/2 are stale.
const OfficialIdentity _identityAStaleAuth = OfficialIdentity(
  ownerAccountId: _ownerA,
  aiProfileId: _profileA,
  aiAccountId: _aiAccountA,
  authGeneration: 3,
  personaVersion: 1,
  bindingDigest: _digestA,
);

const OfficialIdentity _identityOtherAi = OfficialIdentity(
  ownerAccountId: _ownerA,
  aiProfileId: 'profile-other',
  aiAccountId: 'ai-account-other',
  authGeneration: 2,
  personaVersion: 1,
  bindingDigest: _digestA,
);

String _key({
  String owner = _ownerA,
  String profile = _profileA,
  String conversation = _convA,
}) => officialSessionLogicalKey(owner, profile, conversation);

OfficialSessionMapping _mapping({
  String owner = _ownerA,
  String profile = _profileA,
  String account = _aiAccountA,
  String conversation = _convA,
  String sessionId = 'dsh-a-1',
  int sessionGeneration = 1,
  int authGeneration = 2,
  int personaVersion = 1,
  String digest = _digestA,
  String? workspaceId = _wsA,
  int updatedAtMs = 100,
}) => OfficialSessionMapping(
  ownerAccountId: owner,
  aiProfileId: profile,
  aiAccountId: account,
  aiDisplayName: '小鲸',
  conversationId: conversation,
  workspaceId: workspaceId,
  sessionId: sessionId,
  sessionGeneration: sessionGeneration,
  authGeneration: authGeneration,
  personaVersion: personaVersion,
  bindingDigest: digest,
  expectedBoundary: 40,
  sourceCutoffSeq: 4,
  sourceRevision: 1,
  firstVisibleSeq: 1,
  seedDigest: 'seed-$sessionId',
  importBatchId: 'batch-$sessionId',
  state: OfficialSessionMappingState.active,
  createdAtMs: updatedAtMs,
  updatedAtMs: updatedAtMs,
);

OfficialSessionSourceMap _sourceMap(OfficialSessionMapping mapping) =>
    OfficialSessionSourceMap(
      ownerAccountId: mapping.ownerAccountId,
      aiProfileId: mapping.aiProfileId,
      conversationId: mapping.conversationId,
      sources: const <OfficialSessionSourceRecord>[],
      updatedAtMs: mapping.updatedAtMs,
    );

Future<OfficialSessionMappingStore> _seedStore() async {
  final store = await OfficialSessionMappingStore.load(
    InMemoryOfficialSessionMappingPersistence(),
  );
  Future<void> add(OfficialSessionMapping mapping) =>
      store.commitCheckpoint(mapping: mapping, sourceMap: _sourceMap(mapping));

  // Current identity's two active mappings (conv-b is newer).
  await add(
    _mapping(
      conversation: _convA,
      sessionId: 'dsh-a-1',
      sessionGeneration: 1,
      updatedAtMs: 100,
    ),
  );
  await add(
    _mapping(
      conversation: _convB,
      sessionId: 'dsh-a-2',
      sessionGeneration: 2,
      updatedAtMs: 200,
    ),
  );

  // Revoked and retired mappings with tombstones.
  final revoked = _mapping(
    conversation: _convRevoked,
    sessionId: 'dsh-a-revoked',
    updatedAtMs: 150,
  );
  await add(revoked);
  await store.fence(
    logicalKey: revoked.logicalKey,
    state: OfficialSessionMappingState.revoked,
    reason: 'revoked',
    nowMs: 1500,
  );
  final retired = _mapping(
    conversation: _convRetired,
    sessionId: 'dsh-a-retired',
    updatedAtMs: 160,
  );
  await add(retired);
  await store.fence(
    logicalKey: retired.logicalKey,
    state: OfficialSessionMappingState.retired,
    reason: 'retired',
    nowMs: 1600,
  );

  // Another account using the same AI profile id must never leak.
  await add(
    _mapping(
      owner: _ownerB,
      profile: _profileA,
      account: _aiAccountB,
      conversation: _convBOwner,
      sessionId: 'dsh-b-1',
      authGeneration: 3,
      digest: _digestB,
      workspaceId: 'ws-b',
      updatedAtMs: 300,
    ),
  );

  // Another AI profile of the same account.
  await add(
    _mapping(
      profile: 'profile-other',
      account: 'ai-account-other',
      conversation: _convOtherAi,
      sessionId: 'dsh-a-other',
      updatedAtMs: 400,
    ),
  );

  // Stale authorization generation (1 vs the identity's 2).
  await add(
    _mapping(
      conversation: _convStaleAuth,
      sessionId: 'dsh-a-stale',
      authGeneration: 1,
      updatedAtMs: 500,
    ),
  );
  return store;
}

OfficialIdentityGate _gate(
  OfficialSessionMappingStore store, {
  OfficialIdentity? Function()? identity,
  List<String> Function(OfficialIdentity identity)? roots,
  Future<OfficialSessionMappingStore> Function()? loader,
}) => OfficialIdentityGate(
  mappingStoreLoader: loader ?? () async => store,
  activeIdentity: identity ?? () => _identityA,
  approvedWorkspaceRoots: roots,
  nowMs: () => 9000,
);

void main() {
  group('sidebar / recent / search filter by current identity', () {
    test('sidebar returns only active current-identity mappings, newest first', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final result = await gate.sidebar();
      expect(result.allowed, isTrue);
      expect(result.sessionIds, <String>['dsh-a-2', 'dsh-a-1']);
      expect(result.sessionIds, isNot(contains('dsh-a-revoked')));
      expect(result.sessionIds, isNot(contains('dsh-a-retired')));
      expect(result.sessionIds, isNot(contains('dsh-b-1')));
      expect(result.sessionIds, isNot(contains('dsh-a-other')));
      expect(result.sessionIds, isNot(contains('dsh-a-stale')));
      expect(result.entries.every((m) => m.ownerAccountId == _ownerA), isTrue);
      expect(result.entries.every((m) => m.aiProfileId == _profileA), isTrue);
      expect(result.entries.every((m) => m.aiAccountId == _aiAccountA), isTrue);
    });

    test('recent limits the newest entries and refuses an invalid limit', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final one = await gate.recent(limit: 1);
      expect(one.allowed, isTrue);
      expect(one.sessionIds, <String>['dsh-a-2']);
      final all = await gate.recent(limit: 10);
      expect(all.sessionIds, <String>['dsh-a-2', 'dsh-a-1']);
      final invalid = await gate.recent(limit: 0);
      expect(invalid.allowed, isFalse);
      expect(invalid.denial, OfficialIdentityDenial.invalidRequest);
      expect(invalid.entries, isEmpty);
      expect(invalid.code, 'invalid_request');
    });

    test('search matches mapping metadata only and cannot reach foreign candidates', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      expect((await gate.search('conv-b')).sessionIds, <String>['dsh-a-2']);
      expect((await gate.search('小鲸')).sessionIds, <String>[
        'dsh-a-2',
        'dsh-a-1',
      ]);
      expect((await gate.search('dsh-a-1')).sessionIds, <String>['dsh-a-1']);
      expect((await gate.search('ws-a')).sessionIds, <String>[
        'dsh-a-2',
        'dsh-a-1',
      ]);
      expect((await gate.search('')).sessionIds, <String>['dsh-a-2', 'dsh-a-1']);
      expect((await gate.search('no-such-match')).sessionIds, isEmpty);

      // Candidate ids from another account, a revoked row, a stale binding and
      // another AI are intersected away; only the current identity's mapped
      // sessions survive.
      final candidates = <String>[
        'dsh-a-1',
        'dsh-a-2',
        'dsh-b-1',
        'dsh-a-revoked',
        'dsh-a-retired',
        'dsh-a-stale',
        'dsh-a-other',
        'dsh-unknown',
      ];
      expect(
        (await gate.search('conv', candidateSessionIds: candidates)).sessionIds,
        <String>['dsh-a-2', 'dsh-a-1'],
      );
      expect(
        (await gate.search(
          'conv-owner-b',
          candidateSessionIds: <String>['dsh-b-1'],
        )).sessionIds,
        isEmpty,
      );
      expect(
        (await gate.search(
          'conv-other',
          candidateSessionIds: <String>['dsh-a-other'],
        )).sessionIds,
        isEmpty,
      );
      expect(
        (await gate.search(
          'conv-revoked',
          candidateSessionIds: <String>['dsh-a-revoked'],
        )).sessionIds,
        isEmpty,
      );
    });

    test('identity and generation are re-read on every call', () async {
      final store = await _seedStore();
      OfficialIdentity current = _identityA;
      final gate = _gate(store, identity: () => current);
      expect((await gate.sidebar()).sessionIds, <String>[
        'dsh-a-2',
        'dsh-a-1',
      ]);

      // Account switch: only the new account's mapping remains visible.
      current = _identityB;
      final switched = await gate.sidebar();
      expect(switched.sessionIds, <String>['dsh-b-1']);
      final crossExport = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(crossExport.allowed, isFalse);
      expect(crossExport.denial, OfficialIdentityDenial.identityMismatch);
      expect(
        crossExport.recovery,
        <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );

      // Authorization generation moved: every old mapping is hidden/refused.
      current = _identityAStaleAuth;
      expect((await gate.sidebar()).sessionIds, isEmpty);
      final stale = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(stale.allowed, isFalse);
      expect(stale.denial, OfficialIdentityDenial.staleAuthorization);
      expect(
        stale.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );

      // Back to the current identity: the original rows are visible again.
      current = _identityA;
      expect((await gate.sidebar()).sessionIds, <String>[
        'dsh-a-2',
        'dsh-a-1',
      ]);
    });

    test('missing identity and unreadable mapping store refuse with recovery hints', () async {
      final store = await _seedStore();
      final noIdentity = await _gate(store, identity: () => null).sidebar();
      expect(noIdentity.allowed, isFalse);
      expect(noIdentity.denial, OfficialIdentityDenial.noActiveIdentity);
      expect(noIdentity.entries, isEmpty);
      expect(
        noIdentity.recovery,
        <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );

      final incomplete = await _gate(
        store,
        identity: () => const OfficialIdentity(
          ownerAccountId: _ownerA,
          aiProfileId: _profileA,
          aiAccountId: _aiAccountA,
          authGeneration: 0,
          personaVersion: 1,
          bindingDigest: _digestA,
        ),
      ).sidebar();
      expect(incomplete.denial, OfficialIdentityDenial.noActiveIdentity);

      final throwing = await _gate(
        store,
        identity: () => throw StateError('identity provider failed'),
      ).exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(throwing.allowed, isFalse);
      expect(throwing.denial, OfficialIdentityDenial.noActiveIdentity);

      final unavailable = await _gate(
        store,
        loader: () async => throw const FormatException('archive corrupt'),
      ).sidebar();
      expect(unavailable.allowed, isFalse);
      expect(unavailable.denial, OfficialIdentityDenial.mappingUnavailable);
      expect(
        unavailable.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );
    });
  });

  group('export requires active mapping + explicit approval', () {
    test('allowed only for the current generation with approved=true', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final ok = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(ok.allowed, isTrue);
      expect(ok.logicalKey, _key());
      expect(ok.sessionGeneration, 1);
      expect(ok.code, 'allowed');
      expect(ok.toJson()['allowed'], isTrue);

      final unapproved = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: false,
      );
      expect(unapproved.allowed, isFalse);
      expect(unapproved.denial, OfficialIdentityDenial.approvalRequired);
      expect(
        unapproved.recovery,
        <OfficialIdentityRecovery>[OfficialIdentityRecovery.reapprove],
      );
      expect(unapproved.logicalKey, _key());

      final newer = await gate.exportSession(
        sessionId: 'dsh-a-2',
        sessionGeneration: 2,
        approved: true,
      );
      expect(newer.allowed, isTrue);
      expect(newer.logicalKey, _key(conversation: _convB));
    });

    test('unmapped, stale, retired, revoked and cross-identity exports are refused', () async {
      final store = await _seedStore();
      final gate = _gate(store);

      final missing = await gate.exportSession(
        sessionId: 'dsh-unknown',
        sessionGeneration: 1,
        approved: true,
      );
      expect(missing.denial, OfficialIdentityDenial.mappingMissing);
      expect(
        missing.recovery,
        <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );

      final staleGeneration = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 2,
        approved: true,
      );
      expect(staleGeneration.denial, OfficialIdentityDenial.staleGeneration);
      expect(
        staleGeneration.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );

      final wrongGeneration = await gate.exportSession(
        sessionId: 'dsh-a-2',
        sessionGeneration: 1,
        approved: true,
      );
      expect(wrongGeneration.denial, OfficialIdentityDenial.staleGeneration);

      final invalid = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 0,
        approved: true,
      );
      expect(invalid.denial, OfficialIdentityDenial.invalidRequest);

      final revoked = await gate.exportSession(
        sessionId: 'dsh-a-revoked',
        sessionGeneration: 1,
        approved: true,
      );
      expect(revoked.denial, OfficialIdentityDenial.mappingRevoked);
      expect(revoked.denial!.wire, 'revoked');

      final retired = await gate.exportSession(
        sessionId: 'dsh-a-retired',
        sessionGeneration: 1,
        approved: true,
      );
      expect(retired.denial, OfficialIdentityDenial.mappingRetired);
      expect(
        retired.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.reenter,
          OfficialIdentityRecovery.rebuild,
        ],
      );

      final crossAccount = await _gate(
        store,
        identity: () => _identityB,
      ).exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(crossAccount.denial, OfficialIdentityDenial.identityMismatch);

      final crossAi = await _gate(
        store,
        identity: () => _identityOtherAi,
      ).exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(crossAi.denial, OfficialIdentityDenial.identityMismatch);

      final staleAuth = await _gate(
        store,
        identity: () => _identityAStaleAuth,
      ).exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(staleAuth.denial, OfficialIdentityDenial.staleAuthorization);
    });

    test('a mapping fenced after load is refused on the next call', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      expect(
        (await gate.exportSession(
          sessionId: 'dsh-a-1',
          sessionGeneration: 1,
          approved: true,
        )).allowed,
        isTrue,
      );
      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 9999,
      );
      final afterFence = await gate.exportSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(afterFence.denial, OfficialIdentityDenial.mappingRevoked);
      expect((await gate.sidebar()).sessionIds, <String>['dsh-a-2']);
    });
  });

  group('fork inherits the mapping scope and bumps the generation', () {
    test('returns a plan with a new generation without mutating the store', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final result = await gate.forkSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-1',
        newConversationId: _convFork,
      );
      expect(result.allowed, isTrue);
      final plan = result.plan!;
      expect(plan.ownerAccountId, _ownerA);
      expect(plan.aiProfileId, _profileA);
      expect(plan.aiAccountId, _aiAccountA);
      expect(plan.sourceLogicalKey, _key());
      expect(plan.newLogicalKey, _key(conversation: _convFork));
      expect(plan.sourceSessionId, 'dsh-a-1');
      expect(plan.sourceSessionGeneration, 1);
      expect(plan.newSessionId, 'dsh-fork-1');
      expect(plan.newSessionGeneration, 2);
      expect(plan.newSessionGeneration, greaterThan(plan.sourceSessionGeneration));
      expect(plan.newConversationId, _convFork);
      expect(plan.workspaceId, _wsA);
      expect(plan.authGeneration, 2);
      expect(plan.personaVersion, 1);
      expect(plan.bindingDigest, _digestA);
      expect(plan.createdAtMs, 9000);
      expect(plan.toJson()['newSessionGeneration'], 2);

      // Gate only validates/plans: no mapping was committed or fenced.
      expect(store.mappingFor(plan.newLogicalKey), isNull);
      final source = store.mappingFor(plan.sourceLogicalKey)!;
      expect(source.state, OfficialSessionMappingState.active);
      expect(source.sessionId, 'dsh-a-1');
      expect(source.sessionGeneration, 1);
      expect(
        store.isFenced(
          source.logicalKey,
          sessionId: 'dsh-a-1',
          sessionGeneration: 1,
        ),
        isFalse,
      );
    });

    test('a fork into the same conversation gets a strictly newer generation', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final result = await gate.forkSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-same',
        newConversationId: _convA,
      );
      expect(result.allowed, isTrue);
      final plan = result.plan!;
      expect(plan.newLogicalKey, _key());
      expect(plan.newSessionId, 'dsh-fork-same');
      expect(plan.newSessionGeneration, 2);
      // The source generation is not reactivated or replaced by the gate.
      final source = store.mappingFor(_key())!;
      expect(source.state, OfficialSessionMappingState.active);
      expect(source.sessionId, 'dsh-a-1');
      expect(source.sessionGeneration, 1);
    });

    test('new generation clears existing tombstones for the target conversation', () async {
      final store = await _seedStore();
      final old = _mapping(
        conversation: _convFork,
        sessionId: 'dsh-old-fork',
        sessionGeneration: 3,
        updatedAtMs: 600,
      );
      await store.commitCheckpoint(mapping: old, sourceMap: _sourceMap(old));
      await store.fence(
        logicalKey: old.logicalKey,
        state: OfficialSessionMappingState.retired,
        reason: 'retired',
        nowMs: 6100,
      );
      expect(store.latestGenerationFor(_key(conversation: _convFork)), 3);

      final gate = _gate(store);
      final result = await gate.forkSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-2',
        newConversationId: _convFork,
      );
      expect(result.allowed, isTrue);
      final plan = result.plan!;
      expect(plan.newSessionGeneration, 4);
      expect(
        plan.newSessionGeneration,
        greaterThan(store.latestGenerationFor(plan.newLogicalKey)),
      );
      expect(
        store.isFenced(
          plan.newLogicalKey,
          sessionId: plan.newSessionId,
          sessionGeneration: plan.newSessionGeneration,
        ),
        isFalse,
      );
      // The retired row/tombstone is kept, never reactivated by the check.
      expect(store.mappingFor(plan.newLogicalKey)!.sessionId, 'dsh-old-fork');
      expect(store.mappingFor(plan.newLogicalKey)!.state, OfficialSessionMappingState.retired);
    });

    test('fork refuses revoked/retired/stale sources and reused session ids', () async {
      final store = await _seedStore();
      final gate = _gate(store);

      Future<OfficialIdentityForkResult> fork({
        required String sessionId,
        required int sessionGeneration,
        required String newSessionId,
        required String newConversationId,
      }) => gate.forkSession(
        sessionId: sessionId,
        sessionGeneration: sessionGeneration,
        newSessionId: newSessionId,
        newConversationId: newConversationId,
      );

      final revoked = await fork(
        sessionId: 'dsh-a-revoked',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-r',
        newConversationId: _convFork,
      );
      expect(revoked.denial, OfficialIdentityDenial.mappingRevoked);

      final retired = await fork(
        sessionId: 'dsh-a-retired',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-t',
        newConversationId: _convFork,
      );
      expect(retired.denial, OfficialIdentityDenial.mappingRetired);

      final stale = await fork(
        sessionId: 'dsh-a-1',
        sessionGeneration: 2,
        newSessionId: 'dsh-fork-s',
        newConversationId: _convFork,
      );
      expect(stale.denial, OfficialIdentityDenial.staleGeneration);

      final reuseSource = await fork(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-a-1',
        newConversationId: _convFork,
      );
      expect(reuseSource.denial, OfficialIdentityDenial.forkConflict);
      expect(
        reuseSource.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.selectAnotherSession,
        ],
      );

      for (final reused in <String>[
        'dsh-a-2',
        'dsh-a-retired',
        'dsh-a-revoked',
        'dsh-b-1',
      ]) {
        final result = await fork(
          sessionId: 'dsh-a-1',
          sessionGeneration: 1,
          newSessionId: reused,
          newConversationId: _convFork,
        );
        expect(
          result.denial,
          OfficialIdentityDenial.forkConflict,
          reason: reused,
        );
      }

      final activeTarget = await fork(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-active-target',
        newConversationId: _convB,
      );
      expect(activeTarget.denial, OfficialIdentityDenial.forkConflict);

      final invalidSession = await fork(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: '   ',
        newConversationId: _convFork,
      );
      expect(invalidSession.denial, OfficialIdentityDenial.invalidRequest);

      final invalidConversation = await fork(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-1',
        newConversationId: '  ',
      );
      expect(invalidConversation.denial, OfficialIdentityDenial.invalidRequest);

      final crossAccount = await _gate(
        store,
        identity: () => _identityB,
      ).forkSession(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-x',
        newConversationId: _convFork,
      );
      expect(crossAccount.denial, OfficialIdentityDenial.identityMismatch);
    });
  });

  group('subtask inherits the approval tier and may not widen it', () {
    test('narrowing or equal tiers are allowed, widening is refused', () async {
      final store = await _seedStore();
      final gate = _gate(store);

      Future<OfficialIdentityDecision> subtask(
        OfficialApprovalTier inherited,
        OfficialApprovalTier requested,
      ) => gate.subtask(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        inheritedTier: inherited,
        requestedTier: requested,
      );

      final narrowed = await subtask(
        OfficialApprovalTier.readWrite,
        OfficialApprovalTier.readOnly,
      );
      expect(narrowed.allowed, isTrue);
      expect(narrowed.approvalTier, OfficialApprovalTier.readOnly);
      expect(narrowed.logicalKey, _key());
      expect(narrowed.sessionGeneration, 1);

      final equal = await subtask(
        OfficialApprovalTier.readWrite,
        OfficialApprovalTier.readWrite,
      );
      expect(equal.allowed, isTrue);
      expect(equal.approvalTier, OfficialApprovalTier.readWrite);

      final noneFromReadOnly = await subtask(
        OfficialApprovalTier.readOnly,
        OfficialApprovalTier.none,
      );
      expect(noneFromReadOnly.allowed, isTrue);
      expect(noneFromReadOnly.approvalTier, OfficialApprovalTier.none);

      final widened = await subtask(
        OfficialApprovalTier.readOnly,
        OfficialApprovalTier.readWrite,
      );
      expect(widened.allowed, isFalse);
      expect(widened.denial, OfficialIdentityDenial.permissionWidening);
      expect(widened.recovery, isEmpty);
      expect(widened.approvalTier, isNull);

      final escalated = await subtask(
        OfficialApprovalTier.readWrite,
        OfficialApprovalTier.externalAction,
      );
      expect(escalated.denial, OfficialIdentityDenial.permissionWidening);

      final fromNone = await subtask(
        OfficialApprovalTier.none,
        OfficialApprovalTier.readOnly,
      );
      expect(fromNone.denial, OfficialIdentityDenial.permissionWidening);
    });

    test('subtask re-verifies identity, mapping state and generation', () async {
      final store = await _seedStore();
      final gate = _gate(store);

      final revoked = await gate.subtask(
        sessionId: 'dsh-a-revoked',
        sessionGeneration: 1,
        inheritedTier: OfficialApprovalTier.readWrite,
        requestedTier: OfficialApprovalTier.readOnly,
      );
      expect(revoked.denial, OfficialIdentityDenial.mappingRevoked);

      final stale = await gate.subtask(
        sessionId: 'dsh-a-1',
        sessionGeneration: 9,
        inheritedTier: OfficialApprovalTier.readWrite,
        requestedTier: OfficialApprovalTier.readOnly,
      );
      expect(stale.denial, OfficialIdentityDenial.staleGeneration);

      final crossAccount = await _gate(
        store,
        identity: () => _identityB,
      ).subtask(
        sessionId: 'dsh-a-1',
        sessionGeneration: 1,
        inheritedTier: OfficialApprovalTier.readWrite,
        requestedTier: OfficialApprovalTier.readOnly,
      );
      expect(crossAccount.denial, OfficialIdentityDenial.identityMismatch);
    });

    test('approval tier wire parsing', () {
      expect(OfficialApprovalTier.parse('none'), OfficialApprovalTier.none);
      expect(
        OfficialApprovalTier.parse('read_only'),
        OfficialApprovalTier.readOnly,
      );
      expect(
        OfficialApprovalTier.parse('read_write'),
        OfficialApprovalTier.readWrite,
      );
      expect(
        OfficialApprovalTier.parse('external_action'),
        OfficialApprovalTier.externalAction,
      );
      expect(() => OfficialApprovalTier.parse('admin'), throwsFormatException);
      expect(OfficialApprovalTier.externalAction.rank, greaterThan(OfficialApprovalTier.readWrite.rank));
    });
  });

  group('workspace paths must stay inside an approved root', () {
    Future<OfficialIdentityWorkspaceResult> check(
      String path, {
      List<String> roots = const <String>[
        '/approved/workspace',
        r'C:\Users\me\ws',
        '//server/share/approved',
      ],
      OfficialIdentity? Function()? identity,
      List<String> Function(OfficialIdentity)? rootProvider,
      Future<OfficialSessionMappingStore> Function()? loader,
    }) async {
      final store = await _seedStore();
      return _gate(
        store,
        identity: identity ?? () => _identityA,
        roots: rootProvider ?? (_) => roots,
        loader: loader,
      ).workspace(path: path);
    }

    test('posix containment accepts the root and descendants, normalizing . and ..', () async {
      final root = await check('/approved/workspace');
      expect(root.allowed, isTrue);
      expect(root.normalizedPath, '/approved/workspace');
      expect(root.approvedRoot, '/approved/workspace');

      final nested = await check('/approved/workspace/sub/file.txt');
      expect(nested.allowed, isTrue);
      expect(nested.normalizedPath, '/approved/workspace/sub/file.txt');
      expect(nested.approvedRoot, '/approved/workspace');

      final messy = await check('/approved/workspace//sub/./x');
      expect(messy.allowed, isTrue);
      expect(messy.normalizedPath, '/approved/workspace/sub/x');

      final inRootTraversal = await check('/approved/workspace/sub/../file');
      expect(inRootTraversal.allowed, isTrue);
      expect(inRootTraversal.normalizedPath, '/approved/workspace/file');

      final dotRoot = await check('/approved/workspace/.');
      expect(dotRoot.allowed, isTrue);
      expect(dotRoot.normalizedPath, '/approved/workspace');
    });

    test('sibling prefixes, traversal out and case/relative paths are refused', () async {
      Future<void> outside(String path) async {
        final result = await check(path);
        expect(result.allowed, isFalse, reason: path);
        expect(
          result.denial,
          OfficialIdentityDenial.workspaceOutsideRoot,
          reason: path,
        );
        expect(
          result.recovery,
          <OfficialIdentityRecovery>[
            OfficialIdentityRecovery.chooseApprovedWorkspace,
          ],
          reason: path,
        );
      }

      await outside('/approved/other');
      await outside('/approved/workspace2/file');
      await outside('/approved/workspace/../other');
      await outside('/approved/workspace/../../etc');
      // POSIX paths are case-sensitive.
      await outside('/Approved/workspace/file');

      for (final path in <String>[
        'approved/workspace/file',
        'relative/path',
        '',
        '/../etc/passwd',
        '/approved/workspace/\u0000file',
        '~/file',
      ]) {
        final result = await check(path);
        expect(result.allowed, isFalse, reason: path);
        expect(
          result.denial,
          OfficialIdentityDenial.invalidRequest,
          reason: path,
        );
      }
    });

    test('windows drive paths are case-insensitive and contained lexically', () async {
      final allowed = await check(r'C:\Users\me\ws\file.txt');
      expect(allowed.allowed, isTrue);
      expect(allowed.normalizedPath, 'c:/Users/me/ws/file.txt');
      expect(allowed.approvedRoot, r'C:\Users\me\ws');

      final mixedCase = await check('c:/users/me/ws/File.txt');
      expect(mixedCase.allowed, isTrue);
      expect(mixedCase.normalizedPath, 'c:/users/me/ws/File.txt');

      final sibling = await check(r'C:\Users\me\ws2\file');
      expect(sibling.denial, OfficialIdentityDenial.workspaceOutsideRoot);

      final traversal = await check(r'C:\Users\me\ws\..\other');
      expect(traversal.denial, OfficialIdentityDenial.workspaceOutsideRoot);
      expect(traversal.normalizedPath, 'c:/Users/me/other');

      final driveRelative = await check('C:relative');
      expect(driveRelative.denial, OfficialIdentityDenial.invalidRequest);
    });

    test('UNC roots accept descendants on the same share only', () async {
      final allowed = await check('//server/share/approved/sub');
      expect(allowed.allowed, isTrue);
      expect(allowed.normalizedPath, '//server/share/approved/sub');
      expect(allowed.approvedRoot, '//server/share/approved');

      final otherShare = await check('//server/share/other');
      expect(otherShare.denial, OfficialIdentityDenial.workspaceOutsideRoot);

      final malformed = await check('//server');
      expect(malformed.denial, OfficialIdentityDenial.invalidRequest);
    });

    test('a root path admits any absolute path; no roots refuses as not approved', () async {
      final rootPath = await check('/anything/at/all', roots: const <String>['/']);
      expect(rootPath.allowed, isTrue);
      expect(rootPath.approvedRoot, '/');

      final noRoots = await check(
        '/approved/workspace/file',
        rootProvider: (_) => const <String>[],
      );
      expect(noRoots.allowed, isFalse);
      expect(noRoots.denial, OfficialIdentityDenial.workspaceNotApproved);
      expect(
        noRoots.recovery,
        <OfficialIdentityRecovery>[
          OfficialIdentityRecovery.chooseApprovedWorkspace,
        ],
      );

      final throwingRoots = await check(
        '/approved/workspace/file',
        rootProvider: (_) => throw StateError('no approved workspace'),
      );
      expect(throwingRoots.denial, OfficialIdentityDenial.workspaceNotApproved);

      final invalidRoot = await check(
        '/approved/workspace/file',
        roots: const <String>['relative-root', '/approved/workspace'],
      );
      expect(invalidRoot.allowed, isTrue);
      expect(invalidRoot.approvedRoot, '/approved/workspace');
    });

    test('workspace checks refuse when no identity is active or the store is unreadable', () async {
      final noIdentity = await check(
        '/approved/workspace/file',
        identity: () => null,
      );
      expect(noIdentity.allowed, isFalse);
      expect(noIdentity.denial, OfficialIdentityDenial.noActiveIdentity);
      expect(
        noIdentity.recovery,
        <OfficialIdentityRecovery>[OfficialIdentityRecovery.reenter],
      );

      final unavailable = await check(
        '/approved/workspace/file',
        loader: () async => throw const FormatException('corrupt'),
      );
      expect(unavailable.allowed, isFalse);
      expect(unavailable.denial, OfficialIdentityDenial.mappingUnavailable);
    });
  });

  group('identity construction helper', () {
    test('fromPresetBinding only yields an active/locked binding identity', () {
      final binding = AgentPresetBinding.create(
        runtimeGeneration: 1,
        ownerAccountId: _ownerA,
        aiProfileId: _profileA,
        aiAccountId: _aiAccountA,
        aiDisplayName: '小鲸',
        conversationId: _convA,
        personaVersion: 1,
        personaDigest:
            'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
        authGeneration: 2,
        state: AgentPresetState.active,
        createdAtMs: 1,
        updatedAtMs: 1,
      );
      final identity = OfficialIdentity.fromPresetBinding(binding);
      expect(identity, isNotNull);
      expect(identity!.ownerAccountId, _ownerA);
      expect(identity.aiProfileId, _profileA);
      expect(identity.aiAccountId, _aiAccountA);
      expect(identity.authGeneration, 2);
      expect(identity.personaVersion, 1);
      expect(identity.bindingDigest, binding.bindingDigest);
      expect(identity.isComplete, isTrue);

      final locked = binding.transition(
        state: AgentPresetState.locked,
        updatedAtMs: 2,
      );
      expect(OfficialIdentity.fromPresetBinding(locked), isNotNull);

      final retired = binding.transition(
        state: AgentPresetState.retired,
        updatedAtMs: 3,
      );
      expect(OfficialIdentity.fromPresetBinding(retired), isNull);
      final revoked = binding.transition(
        state: AgentPresetState.revoked,
        updatedAtMs: 4,
      );
      expect(OfficialIdentity.fromPresetBinding(revoked), isNull);
      expect(OfficialIdentity.fromPresetBinding(null), isNull);
    });

    test('denial outputs are serializable and carry no message content', () async {
      final store = await _seedStore();
      final denied = await _gate(store).exportSession(
        sessionId: 'dsh-unknown',
        sessionGeneration: 1,
        approved: true,
      );
      final json = denied.toJson();
      expect(json['allowed'], isFalse);
      expect(json['code'], 'mapping_missing');
      expect(json['denial'], 'mapping_missing');
      expect(json['recovery'], <Object?>['reenter']);
      expect(json.keys, isNot(contains('text')));
      expect(json.keys, isNot(contains('messages')));
    });
  });
}
