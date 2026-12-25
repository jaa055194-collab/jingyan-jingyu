// R3/G7 PR1 controller runtime identity-gate wiring tests.
//
// OfficialWebController with an injected OfficialIdentityGate:
//  * open / locate / reveal re-check the current identity + mapping state;
//    refusals stop before openOfficialUi, page load, locate forwarding or the
//    reveal mask removal and produce a structured reason + retry page;
//  * page-originated `identityGuard` bridge requests are re-evaluated on every
//    request (sidebar / recent / search / export / fork / subtask / workspace),
//    stale or malformed ones are ignored, refusals are recorded in
//    OfficialWebState.lastGuardResult and answered with a structured
//    `identityGuardResult` script; allowlisted requests pass;
//  * a fork returns the gate-generated plan (with a new generation) without
//    mutating the mapping store — attaching the plan to a real fence/commit
//    path is outside this controller (recorded gap);
//  * with no gate injected the guard API fails closed; existing flows are
//    unchanged (legacy page tests cover that).
//
// In-memory mapping store + fake runtime/surface only: no host, no driver, no
// network. The gate itself is covered by official_identity_gate_test.dart.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_identity_gate.dart';
import 'package:client_flutter/features/official_agent/official_session_mapping.dart';
import 'package:client_flutter/features/official_agent/official_settings_policy.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

import 'official_web_controller_test.dart'
    show
        FakeRuntime,
        FakeSurface,
        ManualScheduler,
        exp,
        kTestTimings;

const String _owner = 'owner-a';
const String _aiProfile = 'profile-a';
const String _aiAccount = 'ai-account-a';
const String _digest = 'digest-a';
const String _convA = 'conv-a';
const String _convB = 'conv-b';

OfficialIdentity _identity({
  String owner = _owner,
  String profile = _aiProfile,
  String account = _aiAccount,
  int authGeneration = 2,
  int personaVersion = 1,
  String digest = _digest,
}) => OfficialIdentity(
  ownerAccountId: owner,
  aiProfileId: profile,
  aiAccountId: account,
  authGeneration: authGeneration,
  personaVersion: personaVersion,
  bindingDigest: digest,
);

String _key({String conversation = _convA}) =>
    officialSessionLogicalKey(_owner, _aiProfile, conversation);

OfficialSessionMapping _mapping({
  String conversation = _convA,
  String sessionId = 's1',
  int sessionGeneration = 1,
  int authGeneration = 2,
  int personaVersion = 1,
  String digest = _digest,
  int updatedAtMs = 100,
}) => OfficialSessionMapping(
  ownerAccountId: _owner,
  aiProfileId: _aiProfile,
  aiAccountId: _aiAccount,
  aiDisplayName: '小鲸',
  conversationId: conversation,
  workspaceId: 'ws-a',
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
  await add(
    _mapping(
      conversation: _convA,
      sessionId: 's1',
      sessionGeneration: 1,
      updatedAtMs: 100,
    ),
  );
  await add(
    _mapping(
      conversation: _convB,
      sessionId: 's2',
      sessionGeneration: 2,
      updatedAtMs: 200,
    ),
  );
  return store;
}

OfficialIdentityGate _gate(
  OfficialSessionMappingStore store, {
  OfficialIdentity? Function()? identity,
  List<String> Function(OfficialIdentity)? roots,
  Future<OfficialSessionMappingStore> Function()? loader,
}) => OfficialIdentityGate(
  mappingStoreLoader: loader ?? () async => store,
  activeIdentity: identity ?? () => _identity(),
  approvedWorkspaceRoots: roots,
);

class _GateHarness {
  _GateHarness({
    OfficialIdentityGate? gate,
    OfficialSettingsPolicy? policy,
  }) {
    runtime = FakeRuntime();
    scheduler = ManualScheduler();
    controller = OfficialWebController(
      runtime: runtime,
      scheduler: scheduler,
      timings: kTestTimings,
      identityGate: gate,
      settingsPolicy: policy,
    );
    controller.addListener(() => states.add(controller.state));
    surface = FakeSurface();
    controller.attachSurface(surface);
  }

  late final FakeRuntime runtime;
  late final ManualScheduler scheduler;
  late final OfficialWebController controller;
  late final FakeSurface surface;
  final List<OfficialWebState> states = <OfficialWebState>[];

  List<String> get guardResultScripts => surface.scripts
      .where((s) => s.contains('"kind":"identityGuardResult"'))
      .toList();

  List<String> get openSessionScripts => surface.scripts
      .where((s) => s.contains('ext.openSession(sessionId, requestId)'))
      .toList();

  Future<void> dispose() async {
    await controller.dispose();
    await runtime.close();
  }

  Future<void> settle() async {
    await pumpEventQueue();
    await pumpEventQueue();
    await pumpEventQueue();
  }

  Future<void> open(OfficialUiExpectation expectation) async {
    await controller.open(expectation);
    await settle();
  }

  Future<void> pageFinished() async {
    surface.pageFinished();
    await settle();
  }

  Future<void> sendCaps(OfficialUiExpectation current) async {
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'capabilities',
      'openSession': true,
      'goBridge': false,
      'requestId': current.requestId,
      'pageGeneration': current.pageGeneration,
    });
    await settle();
  }

  Future<void> sendState(
    OfficialUiExpectation current, {
    required String actualSessionId,
    int? sessionGeneration = 1,
    int observedBoundary = 0,
  }) async {
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'state',
      'requestId': current.requestId,
      'pageGeneration': current.pageGeneration,
      'actualSessionId': actualSessionId,
      'sessionGeneration': sessionGeneration,
      'workspaceReady': true,
      'historyReady': true,
      'observedBoundary': observedBoundary,
    });
    await settle();
  }

  Future<void> reachReady({
    OfficialUiExpectation? expectation,
    String actualSessionId = 's1',
    int? sessionGeneration = 1,
  }) async {
    await open(
      expectation ?? exp(sessionId: 's1', sessionGeneration: 1),
    );
    await pageFinished();
    final OfficialUiExpectation current = controller.state.expectation;
    await sendCaps(current);
    await sendState(
      current,
      actualSessionId: actualSessionId,
      sessionGeneration: sessionGeneration,
    );
    expect(controller.state.phase, OfficialWebPhase.ready);
  }

  Future<void> sendGuard(
    Map<String, Object?> fields, {
    String? requestId,
    int? pageGeneration,
    bool withContext = true,
  }) async {
    final OfficialUiExpectation current = controller.state.expectation;
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'identityGuard',
      ...fields,
      if (withContext) 'requestId': requestId ?? current.requestId,
      if (withContext) 'pageGeneration': pageGeneration ?? current.pageGeneration,
    });
    await settle();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('open / locate / reveal identity re-checks', () {
    test('a mapped session of the current identity opens, locates and reveals', () async {
      final store = await _seedStore();
      var identityCalls = 0;
      final gate = _gate(
        store,
        identity: () {
          identityCalls++;
          return _identity();
        },
      );
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.reachReady();
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.runtime.openTargets, <String?>['session:s1']);
      expect(h.surface.loads, hasLength(1));
      expect(h.openSessionScripts, hasLength(1));
      expect(identityCalls, greaterThanOrEqualTo(2));
      expect(h.controller.state.lastGuardResult, isNull);
    });

    test('no active identity refuses open before openOfficialUi or page load', () async {
      final store = await _seedStore();
      final gate = _gate(store, identity: () => null);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(
        h.controller.state.retryReason,
        OfficialWebRetryReason.identityGateRefused,
      );
      expect(h.controller.state.errorDetail, isNotNull);
      expect(h.controller.state.errorDetail, isNot(contains('token')));
      expect(h.runtime.calls, isNot(contains('openOfficialUi')));
      expect(h.runtime.openTargets, isEmpty);
      expect(h.surface.loads, isEmpty);

      final result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'open');
      expect(result.allowed, isFalse);
      expect(result.code, 'no_active_identity');
      expect(result.recovery, <String>['reenter']);
      expect(h.runtime.leaveCount, 0);
    });

    test('a cross-account open is refused with identity_mismatch', () async {
      final store = await _seedStore();
      final gate = _gate(
        store,
        identity: () => _identity(owner: 'owner-b'),
      );
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(
        h.controller.state.retryReason,
        OfficialWebRetryReason.identityGateRefused,
      );
      expect(h.runtime.calls, isNot(contains('openOfficialUi')));
      expect(h.surface.loads, isEmpty);
      final result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'open');
      expect(result.allowed, isFalse);
      expect(result.code, 'identity_mismatch');
      expect(result.recovery, <String>['reenter']);
    });

    test('a stale authorization generation is refused with stale_authorization', () async {
      final store = await _seedStore();
      final gate = _gate(
        store,
        identity: () => _identity(authGeneration: 3),
      );
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(h.runtime.calls, isNot(contains('openOfficialUi')));
      expect(h.surface.loads, isEmpty);
      final result = h.controller.state.lastGuardResult!;
      expect(result.code, 'stale_authorization');
      expect(result.recovery, <String>['reenter', 'rebuild']);
    });

    test('an unmapped session target is refused before load', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.open(exp(sessionId: 's-not-mapped', sessionGeneration: 1));
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(h.runtime.calls, isNot(contains('openOfficialUi')));
      expect(h.surface.loads, isEmpty);
      final result = h.controller.state.lastGuardResult!;
      expect(result.code, 'mapping_missing');
      expect(result.allowed, isFalse);
    });

    test('the home/independent view only needs an active identity', () async {
      final store = await _seedStore();
      final noIdentity = _GateHarness(gate: _gate(store, identity: () => null));
      addTearDown(noIdentity.dispose);
      await noIdentity.open(exp(sessionId: null));
      expect(noIdentity.controller.state.phase, OfficialWebPhase.retry);
      expect(noIdentity.runtime.calls, isNot(contains('openOfficialUi')));
      expect(
        noIdentity.controller.state.lastGuardResult!.code,
        'no_active_identity',
      );

      final withIdentity = _GateHarness(gate: _gate(store));
      addTearDown(withIdentity.dispose);
      await withIdentity.reachReady(
        expectation: exp(sessionId: null),
        actualSessionId: 's-home',
        sessionGeneration: null,
      );
      expect(withIdentity.controller.state.phase, OfficialWebPhase.ready);
      expect(withIdentity.openSessionScripts, isEmpty);
    });

    test('revoking the mapping after page load blocks the locate forward', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      final OfficialUiExpectation expectation = exp(
        sessionId: 's1',
        sessionGeneration: 1,
      );
      await h.open(expectation);
      await h.pageFinished();
      expect(h.controller.state.phase, OfficialWebPhase.locating);
      expect(h.runtime.calls, contains('openOfficialUi'));

      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 5000,
      );
      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendCaps(current);

      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(
        h.controller.state.retryReason,
        OfficialWebRetryReason.identityGateRefused,
      );
      expect(h.openSessionScripts, isEmpty);
      final result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'locate');
      expect(result.allowed, isFalse);
      expect(result.code, 'revoked');
      expect(result.recovery, <String>['reenter']);
    });

    test('revoking the mapping after locate blocks the reveal mask removal', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      final OfficialUiExpectation expectation = exp(
        sessionId: 's1',
        sessionGeneration: 1,
      );
      await h.open(expectation);
      await h.pageFinished();
      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendCaps(current);
      expect(h.openSessionScripts, hasLength(1));
      expect(h.controller.state.phase, OfficialWebPhase.locating);

      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 6000,
      );
      await h.sendState(current, actualSessionId: 's1');

      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(
        h.controller.state.retryReason,
        OfficialWebRetryReason.identityGateRefused,
      );
      expect(h.controller.state.masked, isTrue);
      final result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'reveal');
      expect(result.allowed, isFalse);
      expect(result.code, 'revoked');
    });

    test('a retired mapping blocks reveal with retired', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      await h.pageFinished();
      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendCaps(current);
      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.retired,
        reason: 'retired',
        nowMs: 7000,
      );
      await h.sendState(current, actualSessionId: 's1');
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(h.controller.state.lastGuardResult!.operation, 'reveal');
      expect(h.controller.state.lastGuardResult!.code, 'retired');
      expect(
        h.controller.state.lastGuardResult!.recovery,
        <String>['reenter', 'rebuild'],
      );
    });
  });

  group('page-originated identityGuard requests', () {
    test('sidebar / recent / search are re-checked per request and foreign candidates are dropped', () async {
      final store = await _seedStore();
      OfficialIdentity? current = _identity();
      final gate = _gate(store, identity: () => current);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);
      await h.reachReady();
      final int scriptsBase = h.guardResultScripts.length;
      final int surfaceCallsBase = h.surface.calls.length;
      final int runtimeCallsBase = h.runtime.calls.length;

      await h.sendGuard(<String, Object?>{
        'guardId': 'g-sidebar',
        'operation': 'sidebar',
      });
      var result = h.controller.state.lastGuardResult!;
      expect(result.guardId, 'g-sidebar');
      expect(result.operation, 'sidebar');
      expect(result.allowed, isTrue);
      expect(result.code, 'allowed');
      expect(result.payload, <String, Object?>{
        'sessionIds': <Object?>['s2', 's1'],
      });
      expect(h.guardResultScripts, hasLength(scriptsBase + 1));
      final String sidebarScript = h.guardResultScripts.last;
      expect(sidebarScript, contains('"guardId":"g-sidebar"'));
      expect(sidebarScript, contains('"allowed":true'));
      expect(sidebarScript, contains('"sessionIds":["s2","s1"]'));
      expect(sidebarScript, contains('result.requestId = ctx.requestId'));

      await h.sendGuard(<String, Object?>{
        'guardId': 'g-recent',
        'operation': 'recent',
      });
      result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'recent');
      expect(result.allowed, isTrue);
      expect(result.payload, <String, Object?>{
        'sessionIds': <Object?>['s2', 's1'],
      });

      await h.sendGuard(<String, Object?>{
        'guardId': 'g-search',
        'operation': 'search',
        'query': 's1',
        'candidateSessionIds': <Object?>['s1', 's2', 's-foreign', 's2'],
      });
      result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'search');
      expect(result.allowed, isTrue);
      // Only mapped ids of the current identity survive the intersection.
      expect(result.payload, <String, Object?>{
        'sessionIds': <Object?>['s1'],
      });

      // A different account sees only its own scope (here: nothing) — no leak.
      current = _identity(owner: 'owner-b');
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-sidebar-b',
        'operation': 'sidebar',
      });
      result = h.controller.state.lastGuardResult!;
      expect(result.operation, 'sidebar');
      expect(result.allowed, isTrue);
      expect(result.payload, <String, Object?>{
        'sessionIds': <Object?>[],
      });

      // A foreign-account candidate is dropped for the new identity too.
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-search-b',
        'operation': 'search',
        'query': '',
        'candidateSessionIds': <Object?>['s1', 's2'],
      });
      result = h.controller.state.lastGuardResult!;
      expect(result.allowed, isTrue);
      expect(result.payload, <String, Object?>{
        'sessionIds': <Object?>[],
      });

      // No active identity: every list operation is refused.
      current = null;
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-sidebar-none',
        'operation': 'sidebar',
      });
      result = h.controller.state.lastGuardResult!;
      expect(result.guardId, 'g-sidebar-none');
      expect(result.allowed, isFalse);
      expect(result.code, 'no_active_identity');
      expect(result.recovery, <String>['reenter']);

      // None of these requests loaded a page, opened the runtime or located a
      // session: only the structured result scripts were evaluated.
      expect(h.runtime.calls.length, runtimeCallsBase);
      expect(h.surface.loads, hasLength(1));
      expect(
        h.surface.calls.length,
        surfaceCallsBase + 6,
        reason: 'one identityGuardResult evaluation per handled request',
      );
      expect(h.controller.state.phase, OfficialWebPhase.ready);
    });

    test('export / fork / subtask / workspace refusals are structured, recorded and never forwarded', () async {
      final store = await _seedStore();
      OfficialIdentity? current = _identity();
      final gate = _gate(
        store,
        identity: () => current,
        roots: (_) => const <String>['/approved/workspace'],
      );
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);
      await h.reachReady();

      final int runtimeCallsBase = h.runtime.calls.length;
      final int loadsBase = h.surface.loads.length;
      final int opensBase = h.openSessionScripts.length;
      var expectedScripts = h.guardResultScripts.length;

      Future<OfficialWebGuardResult> guard(Map<String, Object?> fields) async {
        await h.sendGuard(fields);
        expectedScripts++;
        expect(h.guardResultScripts, hasLength(expectedScripts));
        expect(h.controller.state.phase, OfficialWebPhase.ready);
        return h.controller.state.lastGuardResult!;
      }

      // Export needs explicit approval.
      var result = await guard(<String, Object?>{
        'guardId': 'g-export-0',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': false,
      });
      expect(result.operation, 'export');
      expect(result.allowed, isFalse);
      expect(result.code, 'approval_required');
      expect(result.recovery, <String>['reapprove']);

      // Stale generation refused.
      result = await guard(<String, Object?>{
        'guardId': 'g-export-stale',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 2,
        'approved': true,
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'stale_generation');
      expect(result.recovery, <String>['reenter', 'rebuild']);

      // Approved export of the exact generation is allowed.
      result = await guard(<String, Object?>{
        'guardId': 'g-export-1',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': true,
      });
      expect(result.allowed, isTrue);
      expect(result.code, 'allowed');

      // Cross-account export refused.
      current = _identity(owner: 'owner-b');
      result = await guard(<String, Object?>{
        'guardId': 'g-export-b',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': true,
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'identity_mismatch');
      current = _identity();

      // Fork returns the validated plan (new generation) and does not mutate
      // the store; the controller has no fence/commit path of its own.
      result = await guard(<String, Object?>{
        'guardId': 'g-fork',
        'operation': 'fork',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'newSessionId': 'dsh-fork-1',
        'newConversationId': 'conv-fork',
      });
      expect(result.allowed, isTrue);
      expect(result.code, 'allowed');
      final Map<String, Object?> plan = result.payload!;
      expect(plan['sourceSessionId'], 's1');
      expect(plan['newSessionId'], 'dsh-fork-1');
      expect(plan['newSessionGeneration'], 2);
      expect(plan['newConversationId'], 'conv-fork');
      expect(plan['newLogicalKey'], _key(conversation: 'conv-fork'));
      expect(
        store.mappingFor(_key(conversation: 'conv-fork')),
        isNull,
        reason: 'the gate/controller only plans a fork; committing is the '
            'session coordinator/fence owner path',
      );
      final String forkScript = h.guardResultScripts.last;
      expect(forkScript, contains('"newSessionGeneration":2'));
      expect(forkScript, contains('"newSessionId":"dsh-fork-1"'));

      // Fork into an already-mapped conversation is refused; the fork target
      // is never committed.
      result = await guard(<String, Object?>{
        'guardId': 'g-fork-conflict',
        'operation': 'fork',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'newSessionId': 'dsh-fork-x',
        'newConversationId': _convB,
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'fork_conflict');
      expect(result.recovery, <String>['select_another_session']);

      // Subtask narrowing/equal allowed; widening and invalid tiers refused.
      result = await guard(<String, Object?>{
        'guardId': 'g-subtask-narrow',
        'operation': 'subtask',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'inheritedTier': 'read_write',
        'requestedTier': 'read_only',
      });
      expect(result.allowed, isTrue);
      result = await guard(<String, Object?>{
        'guardId': 'g-subtask-equal',
        'operation': 'subtask',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'inheritedTier': 'read_write',
        'requestedTier': 'read_write',
      });
      expect(result.allowed, isTrue);
      result = await guard(<String, Object?>{
        'guardId': 'g-subtask-widen',
        'operation': 'subtask',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'inheritedTier': 'read_only',
        'requestedTier': 'read_write',
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'permission_widening');
      expect(result.recovery, isEmpty);
      result = await guard(<String, Object?>{
        'guardId': 'g-subtask-bad',
        'operation': 'subtask',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'inheritedTier': 'read_only',
        'requestedTier': 'admin',
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'invalid_request');

      // Workspace: inside the approved root allowed; outside/relative refused.
      result = await guard(<String, Object?>{
        'guardId': 'g-ws-ok',
        'operation': 'workspace',
        'path': '/approved/workspace/sub/file.txt',
      });
      expect(result.allowed, isTrue);
      expect(result.payload, <String, Object?>{
        'normalizedPath': '/approved/workspace/sub/file.txt',
        'approvedRoot': '/approved/workspace',
      });
      result = await guard(<String, Object?>{
        'guardId': 'g-ws-out',
        'operation': 'workspace',
        'path': '/approved/workspace/../other',
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'workspace_outside_root');
      expect(result.recovery, <String>['choose_approved_workspace']);
      result = await guard(<String, Object?>{
        'guardId': 'g-ws-rel',
        'operation': 'workspace',
        'path': 'relative/path',
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'invalid_request');

      // None of these requests loaded a page, reopened the runtime route,
      // dispatched a locate script or changed the ready page.
      expect(h.runtime.calls.length, runtimeCallsBase);
      expect(h.surface.loads, hasLength(loadsBase));
      expect(h.openSessionScripts, hasLength(opensBase));

      // Fencing the mapping makes the next export/workspace-independent
      // operation refuse even for the same identity.
      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 8000,
      );
      result = await guard(<String, Object?>{
        'guardId': 'g-export-revoked',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': true,
      });
      expect(result.allowed, isFalse);
      expect(result.code, 'revoked');
    });

    test('stale, unbound and malformed identityGuard requests are ignored', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);
      await h.reachReady();

      final int scriptsBase = h.guardResultScripts.length;
      final OfficialWebGuardResult? before = h.controller.state.lastGuardResult;
      final OfficialUiExpectation current = h.controller.state.expectation;

      // Old request id.
      await h.sendGuard(
        <String, Object?>{'guardId': 'g-stale-1', 'operation': 'sidebar'},
        requestId: 'req-old',
      );
      // Old page generation.
      await h.sendGuard(
        <String, Object?>{'guardId': 'g-stale-2', 'operation': 'sidebar'},
        pageGeneration: current.pageGeneration + 3,
      );
      // Missing page context.
      await h.sendGuard(
        <String, Object?>{'guardId': 'g-unbound', 'operation': 'sidebar'},
        withContext: false,
      );
      // Unknown operation / missing guardId are rejected by strict decoding.
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-unknown',
        'operation': 'delete',
      });
      await h.sendGuard(<String, Object?>{'operation': 'sidebar'});
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-bad-approved',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': 'yes',
      });
      // Wrong-typed fields are rejected by strict decoding; the controller
      // must not answer with a result script for any of these.
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-bad-id',
        'operation': 'sidebar',
        'sessionId': 42,
      });
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-bad-candidates',
        'operation': 'search',
        'query': '',
        'candidateSessionIds': <Object?>['ok', 7],
      });
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-bad-generation',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': '1',
      });
      await h.sendGuard(<String, Object?>{
        'guardId': '   ',
        'operation': 'sidebar',
      });

      expect(h.guardResultScripts, hasLength(scriptsBase));
      expect(h.controller.state.lastGuardResult, same(before));
      expect(h.controller.state.phase, OfficialWebPhase.ready);
    });
  });

  group('guard API and fail-closed defaults', () {
    test('public guard methods return structured results and record refusals', () async {
      final store = await _seedStore();
      final gate = _gate(
        store,
        roots: (_) => const <String>['/approved/workspace'],
      );
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);

      final OfficialIdentityListResult sidebar = await h.controller.guardSidebar();
      expect(sidebar.allowed, isTrue);
      expect(sidebar.sessionIds, <String>['s2', 's1']);

      final OfficialIdentityListResult recent =
          await h.controller.guardRecent(limit: 1);
      expect(recent.sessionIds, <String>['s2']);

      final OfficialIdentityListResult search = await h.controller.guardSearch(
        's2',
        candidateSessionIds: <String>['s2', 's1', 's-foreign'],
      );
      expect(search.sessionIds, <String>['s2']);

      final OfficialIdentityDecision exportDenied =
          await h.controller.guardExport(
            sessionId: 's1',
            sessionGeneration: 1,
            approved: false,
          );
      expect(exportDenied.allowed, isFalse);
      expect(exportDenied.denial, OfficialIdentityDenial.approvalRequired);
      expect(h.controller.state.lastGuardResult!.operation, 'export');
      expect(h.controller.state.lastGuardResult!.code, 'approval_required');
      expect(
        h.controller.state.lastGuardResult!.recovery,
        <String>['reapprove'],
      );

      final OfficialIdentityDecision exportOk =
          await h.controller.guardExport(
            sessionId: 's1',
            sessionGeneration: 1,
            approved: true,
          );
      expect(exportOk.allowed, isTrue);

      final OfficialIdentityForkResult fork = await h.controller.guardFork(
        sessionId: 's1',
        sessionGeneration: 1,
        newSessionId: 'dsh-fork-2',
        newConversationId: 'conv-fork-2',
      );
      expect(fork.allowed, isTrue);
      expect(fork.plan!.newSessionGeneration, 2);
      expect(store.mappingFor(_key(conversation: 'conv-fork-2')), isNull);

      final OfficialIdentityDecision widened = await h.controller.guardSubtask(
        sessionId: 's1',
        sessionGeneration: 1,
        inheritedTier: OfficialApprovalTier.readOnly,
        requestedTier: OfficialApprovalTier.externalAction,
      );
      expect(widened.allowed, isFalse);
      expect(widened.denial, OfficialIdentityDenial.permissionWidening);
      expect(h.controller.state.lastGuardResult!.operation, 'subtask');
      expect(h.controller.state.lastGuardResult!.code, 'permission_widening');

      final OfficialIdentityWorkspaceResult outside =
          await h.controller.guardWorkspace(path: '/approved/other');
      expect(outside.allowed, isFalse);
      expect(outside.denial, OfficialIdentityDenial.workspaceOutsideRoot);
      expect(h.controller.state.lastGuardResult!.operation, 'workspace');
      expect(h.controller.state.lastGuardResult!.code, 'workspace_outside_root');
      expect(
        h.controller.state.lastGuardResult!.recovery,
        <String>['choose_approved_workspace'],
      );

      final OfficialIdentityWorkspaceResult inside =
          await h.controller.guardWorkspace(path: '/approved/workspace/a');
      expect(inside.allowed, isTrue);
      expect(inside.approvedRoot, '/approved/workspace');

      // The guard API never loads a page or opens the runtime by itself.
      expect(h.runtime.calls, isEmpty);
      expect(h.surface.loads, isEmpty);
      expect(h.controller.state.phase, OfficialWebPhase.closed);
    });

    test('with no identity gate injected every guard fails closed', () async {
      final h = _GateHarness(gate: null);
      addTearDown(h.dispose);

      final sidebar = await h.controller.guardSidebar();
      expect(sidebar.allowed, isFalse);
      expect(sidebar.denial, OfficialIdentityDenial.noActiveIdentity);
      expect(h.controller.state.lastGuardResult!.operation, 'sidebar');
      expect(h.controller.state.lastGuardResult!.allowed, isFalse);
      expect(h.controller.state.lastGuardResult!.code, 'no_active_identity');

      final search = await h.controller.guardSearch('s1');
      expect(search.allowed, isFalse);

      final export = await h.controller.guardExport(
        sessionId: 's1',
        sessionGeneration: 1,
        approved: true,
      );
      expect(export.allowed, isFalse);
      expect(export.denial, OfficialIdentityDenial.noActiveIdentity);

      final fork = await h.controller.guardFork(
        sessionId: 's1',
        sessionGeneration: 1,
        newSessionId: 'n',
        newConversationId: 'c',
      );
      expect(fork.allowed, isFalse);

      final subtask = await h.controller.guardSubtask(
        sessionId: 's1',
        sessionGeneration: 1,
        inheritedTier: OfficialApprovalTier.none,
        requestedTier: OfficialApprovalTier.none,
      );
      expect(subtask.allowed, isFalse);

      final workspace = await h.controller.guardWorkspace(path: '/approved/x');
      expect(workspace.allowed, isFalse);

      // A page-originated request is refused with a structured response and
      // does not load anything.
      await h.open(exp(sessionId: null));
      // (Legacy path: no gate means open is not blocked; the page was loaded.)
      await h.pageFinished();
      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendCaps(current);
      final int scriptsBefore = h.guardResultScripts.length;
      await h.sendGuard(<String, Object?>{
        'guardId': 'g-no-gate',
        'operation': 'export',
        'sessionId': 's1',
        'sessionGeneration': 1,
        'approved': true,
      });
      expect(h.guardResultScripts, hasLength(scriptsBefore + 1));
      final result = h.controller.state.lastGuardResult!;
      expect(result.guardId, 'g-no-gate');
      expect(result.allowed, isFalse);
      expect(result.code, 'no_active_identity');
    });

    test('a gate without an unreadable mapping store refuses workspace/open', () async {
      final store = await _seedStore();
      final broken = _gate(
        store,
        loader: () async => throw const FormatException('archive corrupt'),
      );
      final h = _GateHarness(gate: broken);
      addTearDown(h.dispose);
      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(h.runtime.calls, isNot(contains('openOfficialUi')));
      expect(h.controller.state.lastGuardResult!.code, 'mapping_unavailable');
    });

    test('an open of an already-ready page re-verifies the gate', () async {
      final store = await _seedStore();
      final gate = _gate(store);
      final h = _GateHarness(gate: gate);
      addTearDown(h.dispose);
      await h.reachReady();
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.controller.state.lastGuardResult, isNull);

      // Same identity + target: the page is kept, but the gate is re-checked
      // (no reload, no new locate).
      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      await h.settle();
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.surface.loads, hasLength(1));
      expect(h.openSessionScripts, hasLength(1));

      // Revoke while ready: the next open of the same page refuses the reveal.
      await store.fence(
        logicalKey: _key(),
        state: OfficialSessionMappingState.revoked,
        reason: 'revoked',
        nowMs: 9000,
      );
      await h.open(exp(sessionId: 's1', sessionGeneration: 1));
      await h.settle();
      expect(h.controller.state.phase, OfficialWebPhase.retry);
      expect(
        h.controller.state.retryReason,
        OfficialWebRetryReason.identityGateRefused,
      );
      expect(h.controller.state.lastGuardResult!.operation, 'ready-reverify');
      expect(h.controller.state.lastGuardResult!.code, 'revoked');
      expect(h.surface.loads, hasLength(1));
    });
  });

  group('decode strictness for identityGuard payloads', () {
    test('valid payload decodes; malformed fields or unknown operations return null', () {
      OfficialWebPageMessage? decode(Map<String, Object?> payload) =>
          decodeOfficialWebMessage('JingyuOfficialWebState', jsonEncode({
            'kind': 'identityGuard',
            ...payload,
          }));

      final decoded = decode(<String, Object?>{
        'guardId': 'g-1',
        'operation': 'search',
        'query': '周报',
        'candidateSessionIds': <Object?>['s1', ' s2 ', ''],
        'requestId': 'r-1',
        'pageGeneration': 2,
      });
      expect(decoded, isA<OfficialWebIdentityGuardRequest>());
      final r = decoded! as OfficialWebIdentityGuardRequest;
      expect(r.guardId, 'g-1');
      expect(r.operation, 'search');
      expect(r.query, '周报');
      expect(r.candidateSessionIds, <String>['s1', 's2']);
      expect(r.requestId, 'r-1');
      expect(r.pageGeneration, 2);
      expect(r.approved, isFalse);
      expect(r.inheritedTier, 'none');

      for (final Map<String, Object?> bad in <Map<String, Object?>>[
        <String, Object?>{'operation': 'sidebar'},
        <String, Object?>{'guardId': 'g'},
        <String, Object?>{'guardId': 'g', 'operation': 'delete'},
        <String, Object?>{
          'guardId': 'g',
          'operation': 'export',
          'sessionGeneration': '1',
        },
        <String, Object?>{
          'guardId': 'g',
          'operation': 'export',
          'pageGeneration': '2',
        },
        <String, Object?>{
          'guardId': 'g',
          'operation': 'search',
          'candidateSessionIds': <Object?>['ok', 7],
        },
        <String, Object?>{
          'guardId': 'g',
          'operation': 'search',
          'candidateSessionIds': 's1',
        },
        <String, Object?>{
          'guardId': 'g',
          'operation': 'export',
          'approved': 'true',
        },
        <String, Object?>{'guardId': '   ', 'operation': 'sidebar'},
      ]) {
        expect(decode(bad), isNull, reason: jsonEncode(bad));
      }
    });
  });
}
