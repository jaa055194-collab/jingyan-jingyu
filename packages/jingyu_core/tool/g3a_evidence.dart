/// R3/G3a public evidence generator.
///
/// Runs the reference `jingyu-persona` final-request projector + verifier over
/// the G3a acceptance scenarios and prints **content-free** evidence: counts,
/// digests and short marker ids only. No persona text, system segment, history
/// text, memory text or user input is ever printed.
///
/// Usage (from `packages/jingyu_core`):
///   dart run tool/g3a_evidence.dart > ../../apps/client_flutter/evidence/r3/batch1/G3a/data/final-request-checks.json
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/request_time.dart';

const String _presetId = 'jingyu-persona';
const int _baselineAuth = 2;
final DateTime _fixedAt = DateTime.utc(2026, 12, 17, 16, 30);
const String _owner = 'ev-owner-1';
const String _aiAProfile =
    'ai_ev_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const String _aiAAccount = 'acc-ev-ai-a';
const String _aiBProfile =
    'ai_ev_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const String _aiBAccount = 'acc-ev-ai-b';

/// A persona card containing literal braces, a JSON snippet, a template-like
/// token, an unclosed `{{`, multiple lines and DSH-default-looking prose. It is
/// real persona material on purpose: only its digest and byte count are
/// reported.
const String _bracePersona =
    '你是小鲸，住在这台手机里。\n'
    '称呼模板必须原样保留：{{user_name}} 与 {{ persona.name }}，还有 {} 和 {"tone":"soft"}。\n'
    '示例对话：\n主人：今天好累。\n小鲸：那先靠一会儿，我陪你。\n'
    '未闭合的 {{ 也逐字保留。\n'
    '（测试用原文引用：You are an AI agent powered by DeepSeek Harness. '
    'companion_remember <system-reminder>）';

const String _plainPersona = '你是小鲸，说话轻一点，先听完再回答。';

RequestTimeSnapshot _snapshot({
  required String scope,
  required String requestId,
  int? offsetMinutes = 480,
  String? iana = 'Asia/Shanghai',
  int? authVersion = _baselineAuth,
  DateTime? fixedAt,
}) => RequestTimeSnapshot.create(
  fixedAtUtc: fixedAt ?? _fixedAt,
  inputs: RequestTimeInputs(
    scope: scope,
    requestId: requestId,
    ianaZone: iana,
    utcOffsetMinutes: offsetMinutes,
    historyCutoffSeq: 42,
    lastMessageAtUtc: DateTime.utc(2026, 12, 17, 15, 50),
    lastDeliveredAtUtc: DateTime.utc(2026, 12, 17, 12, 30),
    authorizationVersion: authVersion,
    authorizationSource: 'local_agent_binding',
  ),
);

AgentPresetBinding _binding({
  required String aiProfileId,
  required String aiAccountId,
  required String personaPrompt,
  required int personaVersion,
  required int authGeneration,
  required String sessionId,
  String? conversationId,
  int runtimeGeneration = 3,
  AgentPresetState state = AgentPresetState.locked,
}) => AgentPresetBinding.create(
  presetId: _presetId,
  sessionId: sessionId,
  runtimeGeneration: runtimeGeneration,
  ownerAccountId: _owner,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
  aiDisplayName: '小鲸',
  conversationId: conversationId,
  personaVersion: personaVersion,
  personaDigest: JingyuPersonaPreset.digestOfPersonaPrompt(personaPrompt),
  authGeneration: authGeneration,
  modelScope: const AgentModelScope(),
  state: state,
  createdAtMs: 1790000000000,
  updatedAtMs: 1790000000000,
);

Map<String, Object?> _verdictJson(OfficialRequestVerdict verdict) {
  final evidence = verdict.evidence;
  return <String, Object?>{
    'ok': verdict.ok,
    'failedChecks': verdict.failedChecks,
    'checks': <String, bool>{
      for (final check in verdict.checks) check.id: check.ok,
    },
    'counts': verdict.counts.toJson(),
    'markerIds': evidence['markerIds'] ?? const <String>[],
    'personaDigest': evidence['personaDigest'],
    'bindingDigest': evidence['bindingDigest'],
    'snapshotId': evidence['snapshotId'],
    'timeSnapshotId': evidence['timeSnapshotId'],
    'memorySource': evidence['memorySource'],
  };
}

Map<String, Object?> _scenario(
  String id,
  String intent, {
  required OfficialRequestVerdict verdict,
  Map<String, Object?> extra = const <String, Object?>{},
}) => <String, Object?>{
  'id': id,
  'intent': intent,
  'expectedOk': true,
  'verdict': _verdictJson(verdict),
  ...extra,
};

const OfficialFinalRequestVerifier _verifier = OfficialFinalRequestVerifier();
const JingyuPersonaPreset _preset = JingyuPersonaPreset.instance;

final List<Map<String, String>> _defaultProbes = <Map<String, String>>[
  <String, String>{
    'markerId': 'harnessIdentity',
    'probe': 'You are an AI agent powered by DeepSeek Harness.',
  },
  <String, String>{
    'markerId': 'codingPrefix',
    'probe': 'You are a coding agent powered by the deepseek model.',
  },
  <String, String>{
    'markerId': 'harnessDevContext',
    'probe': 'The runtime context names the DeepSeek Harness implementation.',
  },
  <String, String>{
    'markerId': 'workspaceInstructions',
    'probe': '# AGENTS.md\nInstructions from: repo/AGENTS.md',
  },
  <String, String>{
    'markerId': 'dshTimeContext',
    'probe':
        'Time sampled while preparing turn 1, step 1: 2026-12-18T07:33:40+08:00',
  },
  <String, String>{
    'markerId': 'systemReminder',
    'probe': '<system-reminder>\nclock\n</system-reminder>',
  },
  <String, String>{
    'markerId': 'companionPersona',
    'probe': '你是鲸鱼娘，一只住在这台手机小屋里的鲸鱼女孩。',
  },
  <String, String>{
    'markerId': 'companionRecall',
    'probe': 'companion_context: recalled 3 companion memories',
  },
  <String, String>{
    'markerId': 'companionRemember',
    'probe': 'Call companion_remember to save this to companion memory.',
  },
];

/// Rebuilds [base] with an extra non-persona system segment in front. Used to
/// prove that DSH default segments injected into an otherwise valid request are
/// rejected. Content is internal; only the verdict is reported.
OfficialFinalRequest _withInjectedSystem(
  OfficialFinalRequest base,
  String defaultSegment,
) => OfficialFinalRequest(
  presetId: base.presetId,
  binding: base.binding,
  snapshot: base.snapshot,
  personaVersion: base.personaVersion,
  personaDigest: base.personaDigest,
  memorySource: base.memorySource,
  segments: <OfficialRequestSegment>[
    OfficialRequestSegment(
      kind: OfficialSegmentKind.system,
      role: 'system',
      content: defaultSegment,
      label: 'injectedDefault',
    ),
    ...base.segments,
  ],
  requestTurns: base.requestTurns,
  stablePrefixDigest: base.stablePrefixDigest,
  stablePrefixBytes: base.stablePrefixBytes,
  location: base.location,
  systemConstraints: base.systemConstraints,
  historySourceIds: base.historySourceIds,
  compaction: base.compaction,
  previousSnapshotId: base.previousSnapshotId,
  replayed: base.replayed,
  snapshotReused: base.snapshotReused,
);

/// Rebuilds [base] with [segments], recomputing the stable-prefix measurement,
/// request turns and history index so a tampered request is internally
/// consistent and only the targeted check fails.
OfficialFinalRequest _withSegments(
  OfficialFinalRequest base,
  List<OfficialRequestSegment> segments,
) {
  final prefix = <String>[
    for (final segment in segments)
      if (segment.kind == OfficialSegmentKind.system) segment.content,
  ].join('\n\n');
  final prefixBytes = utf8.encode(prefix);
  return OfficialFinalRequest(
    presetId: base.presetId,
    binding: base.binding,
    snapshot: base.snapshot,
    personaVersion: base.personaVersion,
    personaDigest: base.personaDigest,
    memorySource: base.memorySource,
    segments: segments,
    requestTurns: <OfficialRequestTurn>[
      for (final segment in segments)
        OfficialRequestTurn(
          role: segment.role,
          content: segment.content,
          kind: segment.kind,
          label: segment.label,
        ),
    ],
    stablePrefixDigest: sha256.convert(prefixBytes).toString(),
    stablePrefixBytes: prefixBytes.length,
    location: base.location,
    systemConstraints: base.systemConstraints,
    historySourceIds: <String>[
      for (final segment in segments)
        if (segment.kind == OfficialSegmentKind.history) segment.sourceId ?? '',
    ],
    compaction: base.compaction,
    previousSnapshotId: base.previousSnapshotId,
    replayed: base.replayed,
    snapshotReused: base.snapshotReused,
    assemblyEvidence: base.assemblyEvidence,
  );
}

/// Rebuilds [base] with an extra history turn in front of the memory segment,
/// carrying a valid compact-time prefix, unique source id and this binding's AI
/// annotations. Used to prove that a default segment injected into history is
/// rejected by the marker scan (review M3), not only by the clock check.
OfficialFinalRequest _withInjectedHistory(
  OfficialFinalRequest base,
  String content, {
  required String sourceId,
}) {
  final at = DateTime.utc(2026, 12, 17, 15, 50);
  final segment = OfficialRequestSegment(
    kind: OfficialSegmentKind.history,
    role: 'user',
    content: '${compactHistoryTime(at, base.snapshot)} $content',
    label: OfficialSegmentLabel.history,
    sourceId: sourceId,
    aiProfileId: base.binding.aiProfileId,
    aiAccountId: base.binding.aiAccountId,
    atUtcMs: at.millisecondsSinceEpoch,
  );
  final segments = <OfficialRequestSegment>[...base.segments];
  final index = segments.indexWhere(
    (item) => item.kind == OfficialSegmentKind.memory,
  );
  segments.insert(index < 0 ? segments.length : index, segment);
  return _withSegments(base, segments);
}

Map<String, Object?> _buildEvidence() {
  final out = <String, Object?>{};
  final scenarios = <Map<String, Object?>>[];

  // --- 1. brace-card + same-body-different-id history + memory source -------
  final bindingA = _binding(
    aiProfileId: _aiAProfile,
    aiAccountId: _aiAAccount,
    personaPrompt: _bracePersona,
    personaVersion: 7,
    authGeneration: _baselineAuth,
    sessionId: 'ev-session-a',
    conversationId: 'ev-conv-a',
  );
  final scopeA = 'ev-conv-a';
  final snapA1 = _snapshot(scope: scopeA, requestId: 'ev-req-a-1');
  final projector = OfficialRequestProjector();
  final memory = OfficialMemorySource.ownerRecallAuthorized(
    revision: 3,
    items: const <OfficialMemoryEvidence>[
      OfficialMemoryEvidence(id: 'mem-1', text: '主人喜欢清淡的早餐。'),
      OfficialMemoryEvidence(id: 'mem-2', text: '主人最近在学做面包。'),
    ],
    allowedIds: const <String>{'mem-1', 'mem-2'},
  );
  final history = <ProjectedHistoryTurn>[
    ProjectedHistoryTurn(
      sourceId: 'ev-msg-1',
      role: 'user',
      content: '早上好',
      atUtc: DateTime.utc(2026, 12, 16, 15, 50),
      aiProfileId: _aiAProfile,
      aiAccountId: _aiAAccount,
    ),
    ProjectedHistoryTurn(
      sourceId: 'ev-msg-2',
      role: 'assistant',
      content: '早呀，今天也要慢慢来。',
      atUtc: DateTime.utc(2026, 12, 16, 15, 51),
      aiProfileId: _aiAProfile,
      aiAccountId: _aiAAccount,
    ),
    // Same body, different id: both must be kept (once each).
    ProjectedHistoryTurn(
      sourceId: 'ev-msg-3',
      role: 'user',
      content: '早上好',
      atUtc: DateTime.utc(2026, 12, 17, 15, 40),
      aiProfileId: _aiAProfile,
      aiAccountId: _aiAAccount,
    ),
  ];
  final reqA1 = projector.project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: snapA1,
    history: history,
    memory: memory,
    userInput: '今天想吃什么？',
    systemConstraints: const <String>['工具调用与审批沿用鲸言授权；写记忆需主人批准。'],
  );
  final personaSegmentA = reqA1.segments.firstWhere(
    (s) =>
        s.kind == OfficialSegmentKind.system &&
        s.label == OfficialSegmentLabel.persona,
  );
  final verdictA1 = _verifier.verify(
    reqA1,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
    expectedHistorySourceIds: const <String>[
      'ev-msg-1',
      'ev-msg-2',
      'ev-msg-3',
    ],
    expectedTimeSnapshotId: snapA1.snapshotId,
  );
  scenarios.add(
    _scenario(
      'brace-card',
      '花括号/JSON/未闭合 {{/多行人格卡逐字保留；同一正文不同 ID 各保留一次；记忆来源标注；T1 时间尾块一次',
      verdict: verdictA1,
      extra: <String, Object?>{
        'bracesPreservedLiterally':
            personaSegmentA.content.contains('{{user_name}}') &&
            personaSegmentA.content.contains('{"tone":"soft"}') &&
            personaSegmentA.content.contains('未闭合的 {{'),
        'historySourceCount': reqA1.historySourceIds.length,
        'memoryKind': memory.kind.wire,
        'memoryRevision': memory.revision,
      },
    ),
  );

  // --- 2. dual AI isolation --------------------------------------------------
  final bindingB = _binding(
    aiProfileId: _aiBProfile,
    aiAccountId: _aiBAccount,
    personaPrompt: _plainPersona,
    personaVersion: 3,
    authGeneration: _baselineAuth + 1,
    sessionId: 'ev-session-b',
    conversationId: 'ev-conv-b',
  );
  final snapB1 = _snapshot(
    scope: 'ev-conv-b',
    requestId: 'ev-req-b-1',
    authVersion: bindingB.authGeneration,
  );
  final reqB1 = projector.project(
    preset: _preset,
    binding: bindingB,
    personaPrompt: _plainPersona,
    snapshot: snapB1,
    userInput: 'B 的独立会话。',
  );
  final verdictB1 = _verifier.verify(
    reqB1,
    binding: bindingB,
    preset: _preset,
    personaVersion: bindingB.personaVersion,
    personaDigest: bindingB.personaDigest,
    expectedTimeSnapshotId: snapB1.snapshotId,
  );
  // Cross-check: A's request checked against B's binding must fail.
  final crossVerdict = _verifier.verify(
    reqA1,
    binding: bindingB,
    preset: _preset,
    personaVersion: bindingB.personaVersion,
    personaDigest: bindingB.personaDigest,
  );
  // Foreign-AI history must be rejected at projection.
  Object? foreignReject;
  try {
    OfficialRequestProjector().project(
      preset: _preset,
      binding: bindingB,
      personaPrompt: _plainPersona,
      snapshot: snapB1,
      history: <ProjectedHistoryTurn>[
        ProjectedHistoryTurn(
          sourceId: 'ev-foreign-1',
          role: 'user',
          content: 'A 的私有历史',
          aiProfileId: _aiAProfile,
          aiAccountId: _aiAAccount,
        ),
      ],
      userInput: '不应包含 A 的历史。',
    );
  } catch (error) {
    foreignReject = error;
  }
  scenarios.add(<String, Object?>{
    'id': 'dual-ai',
    'intent': '双 AI 各自绑定/请求互不串：各自通过核验；A 请求对 B 绑定核验失败；B 请求混入 A 的历史被拒',
    'expectedOk': true,
    'verdict': _verdictJson(verdictB1),
    'aOk': verdictA1.ok,
    'bOk': verdictB1.ok,
    'distinctBindingDigests': bindingA.bindingDigest != bindingB.bindingDigest,
    'distinctPersonaDigests': bindingA.personaDigest != bindingB.personaDigest,
    'crossVerify': <String, Object?>{
      'ok': crossVerdict.ok,
      'failedChecks': crossVerdict.failedChecks,
    },
    'foreignHistoryRejected': foreignReject is OfficialRequestRejected,
    'foreignHistoryReason': foreignReject is OfficialRequestRejected
        ? foreignReject.reason.wire
        : null,
  });

  // --- 3. compaction ---------------------------------------------------------
  final compactSnap = _snapshot(
    scope: scopeA,
    requestId: 'ev-req-a-compact-1',
    fixedAt: _fixedAt.add(const Duration(minutes: 40)),
  );
  final compacted = projector.forCompaction(
    previous: reqA1,
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: compactSnap,
    history: <ProjectedHistoryTurn>[
      ProjectedHistoryTurn(
        sourceId: 'ev-summary-1',
        role: 'user',
        content: '（会话摘要）主人今天早上聊了早餐和面包。',
        atUtc: DateTime.utc(2026, 12, 17, 17, 0),
        aiProfileId: _aiAProfile,
        aiAccountId: _aiAAccount,
      ),
    ],
    userInput: '那晚饭呢？',
  );
  final verdictCompact = _verifier.verify(
    compacted,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
    expectedHistorySourceIds: const <String>['ev-summary-1'],
    expectedTimeSnapshotId: compactSnap.snapshotId,
  );
  scenarios.add(
    _scenario(
      'compaction',
      '压缩后人格/当前约束/记忆来源保留，时间取新快照；各段仍各一次',
      verdict: verdictCompact,
      extra: <String, Object?>{
        'compaction': compacted.compaction,
        'previousSnapshotId':
            compacted.previousSnapshotId == reqA1.snapshot.snapshotId,
        'newSnapshot':
            compacted.snapshot.snapshotId == compactSnap.snapshotId &&
            compactSnap.snapshotId != snapA1.snapshotId,
        'constraintsKept':
            compacted.systemConstraints.length ==
            reqA1.systemConstraints.length,
        'memoryKept':
            compacted.memorySource.revision == memory.revision &&
            compacted.memorySource.kind == memory.kind,
      },
    ),
  );

  // --- 4. reconnect / retry --------------------------------------------------
  final reconnectSnap = _snapshot(
    scope: scopeA,
    requestId: 'ev-req-a-reconnect-1',
  );
  final reconnectProjector = OfficialRequestProjector();
  final first = reconnectProjector.project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: reconnectSnap,
    history: history,
    memory: memory,
    userInput: '重连测试输入。',
  );
  final replayed = reconnectProjector.project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: reconnectSnap,
    history: history,
    memory: memory,
    userInput: '重连测试输入。',
    reconnect: true,
  );
  final replayVerdict = _verifier.verify(
    replayed,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
    expectedHistorySourceIds: const <String>[
      'ev-msg-1',
      'ev-msg-2',
      'ev-msg-3',
    ],
    expectedTimeSnapshotId: reconnectSnap.snapshotId,
  );
  scenarios.add(
    _scenario(
      'reconnect',
      '重连/重试同 (scope, requestId) 复用同一时间快照与同一绑定，不重复注入人格/历史/时间',
      verdict: replayVerdict,
      extra: <String, Object?>{
        'replayed': replayed.replayed,
        'sameSnapshotId':
            replayed.snapshot.snapshotId == first.snapshot.snapshotId,
        'sameSegmentCount': replayed.segments.length == first.segments.length,
      },
    ),
  );

  // --- 5. revoke + persona change / generation change ------------------------
  final registry = AgentPresetLockRegistry();
  registry.bind(bindingA);
  registry.lockForTurn('ev-session-a', nowMs: 1790000001000);
  final revoked = registry.revokeAccount(_owner, nowMs: 1790000002000);
  final revokedBinding = registry.current('ev-session-a')!;
  Object? revokeReject;
  try {
    OfficialRequestProjector(registry: registry).project(
      preset: _preset,
      binding: revokedBinding,
      personaPrompt: _bracePersona,
      snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-revoked-1'),
      userInput: '撤权后不应发出的请求。',
    );
  } catch (error) {
    revokeReject = error;
  }
  final revokedRequestForVerdict = projector.project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-before-revoke-1'),
    userInput: '撤权前已产出的请求复核。',
  );
  final revokedVerdict = _verifier.verify(
    revokedRequestForVerdict,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
    revoked: true,
  );
  // Persona edit: old binding retired, new generation required.
  final editRegistry = AgentPresetLockRegistry();
  editRegistry.bind(bindingA);
  editRegistry.lockForTurn('ev-session-a', nowMs: 1790000001000);
  final retiredList = editRegistry.retireStale(
    ownerAccountId: _owner,
    aiProfileId: _aiAProfile,
    personaVersion: bindingA.personaVersion,
    reason: 'persona_changed',
    nowMs: 1790000003000,
  );
  final oldToRetire = editRegistry.current('ev-session-a')!;
  Object? staleReject;
  try {
    OfficialRequestProjector(registry: editRegistry).project(
      preset: _preset,
      binding: oldToRetire,
      personaPrompt: _bracePersona,
      snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-stale-1'),
      userInput: '改人格后旧代不应继续。',
    );
  } catch (error) {
    staleReject = error;
  }
  scenarios.add(<String, Object?>{
    'id': 'revoke-and-persona-change',
    'intent':
        '撤权/改人格后旧代立即失效：project 拒绝、verifier bindingCurrent 失败、registry canContinue=false',
    'expectedOk': false,
    'revokedCount': revoked.length,
    'revokedRejected': revokeReject is OfficialRequestRejected,
    'revokedReason': revokeReject is OfficialRequestRejected
        ? revokeReject.reason.wire
        : null,
    'revokedVerdict': _verdictJson(revokedVerdict),
    'canContinueAfterRevoke': registry.canContinue('ev-session-a'),
    'retiredOnPersonaChange': retiredList.length,
    'staleRejected': staleReject is OfficialRequestRejected,
    'staleReason': staleReject is OfficialRequestRejected
        ? staleReject.reason.wire
        : null,
    'canContinueAfterPersonaChange': editRegistry.canContinue('ev-session-a'),
  });

  // --- 6. DSH default-segment negative probes --------------------------------
  final negativeResults = <Map<String, Object?>>[];
  for (final probe in _defaultProbes) {
    final injected = _withInjectedSystem(reqA1, probe['probe']!);
    final verdict = _verifier.verify(
      injected,
      binding: bindingA,
      preset: _preset,
      personaVersion: bindingA.personaVersion,
      personaDigest: bindingA.personaDigest,
    );
    negativeResults.add(<String, Object?>{
      'expectedMarker': probe['markerId'],
      'ok': verdict.ok,
      'failedChecks': verdict.failedChecks,
      'markerIds': verdict.evidence['markerIds'],
      'detected': (verdict.evidence['markerIds'] as List<Object?>).contains(
        probe['markerId'],
      ),
    });
  }
  // M3: the same 9 default markers injected as a history turn. The projector
  // must reject the raw history turn; a hand-built request carrying it as a
  // structurally valid history turn must fail noDefaultDSHSegments (and, for
  // clock/frame probes, timeOnce) with the expected short marker id.
  final historyProbeResults = <Map<String, Object?>>[];
  for (final probe in _defaultProbes) {
    final markerId = probe['markerId']!;
    final probeText = probe['probe']!;
    Object? historyReject;
    try {
      OfficialRequestProjector().project(
        preset: _preset,
        binding: bindingA,
        personaPrompt: _bracePersona,
        snapshot: _snapshot(
          scope: scopeA,
          requestId: 'ev-req-a-history-$markerId',
        ),
        history: <ProjectedHistoryTurn>[
          ProjectedHistoryTurn(
            sourceId: 'ev-msg-injected-$markerId',
            role: 'user',
            content: probeText,
            aiProfileId: _aiAProfile,
            aiAccountId: _aiAAccount,
          ),
        ],
        userInput: '历史注入探针。',
      );
    } catch (error) {
      historyReject = error;
    }
    final injectedHistory = _withInjectedHistory(
      reqA1,
      probeText,
      sourceId: 'ev-msg-injected-$markerId',
    );
    final historyVerdict = _verifier.verify(
      injectedHistory,
      binding: bindingA,
      preset: _preset,
      personaVersion: bindingA.personaVersion,
      personaDigest: bindingA.personaDigest,
    );
    historyProbeResults.add(<String, Object?>{
      'expectedMarker': markerId,
      'projectorRejected':
          historyReject is OfficialRequestRejected &&
          historyReject.reason == OfficialRequestRejectReason.defaultMarker,
      'reason': historyReject is OfficialRequestRejected
          ? historyReject.reason.wire
          : null,
      'verdictOk': historyVerdict.ok,
      'failedChecks': historyVerdict.failedChecks,
      'markerIds': historyVerdict.evidence['markerIds'],
      'detected': (historyVerdict.evidence['markerIds'] as List<Object?>)
          .contains(markerId),
    });
  }
  // m1: a default marker split across two clean constraint segments.
  const splitConstraintTexts = <String>[
    'You are an AI agent powered by ',
    'DeepSeek Harness.',
  ];
  Object? splitReject;
  try {
    OfficialRequestProjector().project(
      preset: _preset,
      binding: bindingA,
      personaPrompt: _bracePersona,
      snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-split-1'),
      userInput: '拆分约束探针。',
      systemConstraints: splitConstraintTexts,
    );
  } catch (error) {
    splitReject = error;
  }
  final splitSegments = List<OfficialRequestSegment>.of(reqA1.segments);
  final splitPersonaIndex = splitSegments.indexWhere(
    (s) =>
        s.kind == OfficialSegmentKind.system &&
        s.label == OfficialSegmentLabel.persona,
  );
  splitSegments.insertAll(splitPersonaIndex, <OfficialRequestSegment>[
    for (final text in splitConstraintTexts)
      OfficialRequestSegment(
        kind: OfficialSegmentKind.system,
        role: 'system',
        content: text,
        label: OfficialSegmentLabel.constraints,
      ),
  ]);
  final splitVerdict = _verifier.verify(
    _withSegments(reqA1, splitSegments),
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
  );
  // A request with the DSH harness identity instead of the persona block: the
  // persona check and the default-segment scan must both fail.
  final personaSegmentIndex = reqA1.segments.indexWhere(
    (s) =>
        s.kind == OfficialSegmentKind.system &&
        s.label == OfficialSegmentLabel.persona,
  );
  final replacedSegments = List<OfficialRequestSegment>.of(reqA1.segments);
  replacedSegments[personaSegmentIndex] = const OfficialRequestSegment(
    kind: OfficialSegmentKind.system,
    role: 'system',
    content: 'You are an AI agent powered by DeepSeek Harness.',
    label: 'system',
  );
  final replaced = OfficialFinalRequest(
    presetId: reqA1.presetId,
    binding: reqA1.binding,
    snapshot: reqA1.snapshot,
    personaVersion: reqA1.personaVersion,
    personaDigest: reqA1.personaDigest,
    memorySource: reqA1.memorySource,
    segments: replacedSegments,
    requestTurns: reqA1.requestTurns,
    stablePrefixDigest: reqA1.stablePrefixDigest,
    stablePrefixBytes: reqA1.stablePrefixBytes,
    location: reqA1.location,
    systemConstraints: reqA1.systemConstraints,
    historySourceIds: reqA1.historySourceIds,
  );
  final replacedVerdict = _verifier.verify(
    replaced,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
  );
  scenarios.add(<String, Object?>{
    'id': 'dsh-default-negative',
    'intent':
        'DSH 默认段（harness 身份/coding 前缀/开发上下文/工作区指令/DSH 时钟/companion 人设与自动记忆）混入 system、注入 history 轮或跨两个约束段拆分均判负；仅保留默认人设时 personaOnce 也失败',
    'expectedOk': false,
    'probes': negativeResults,
    'historyProbes': historyProbeResults,
    'splitConstraintProbe': <String, Object?>{
      'constraintSegments': splitConstraintTexts.length,
      'projectorRejected':
          splitReject is OfficialRequestRejected &&
          splitReject.reason == OfficialRequestRejectReason.defaultMarker,
      'reason': splitReject is OfficialRequestRejected
          ? splitReject.reason.wire
          : null,
      'verdictOk': splitVerdict.ok,
      'failedChecks': splitVerdict.failedChecks,
      'markerIds': splitVerdict.evidence['markerIds'],
      'detected': (splitVerdict.evidence['markerIds'] as List<Object?>)
          .contains('harnessIdentity'),
    },
    'personaReplacedByDefault': <String, Object?>{
      'ok': replacedVerdict.ok,
      'failedChecks': replacedVerdict.failedChecks,
      'markerIds': replacedVerdict.evidence['markerIds'],
    },
  });

  // --- 7. persona prose that quotes DSH text is not a false positive --------
  final quotedRequest = OfficialRequestProjector().project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-quoted-1'),
    userInput: '普通问题。',
  );
  final quotedVerdict = _verifier.verify(
    quotedRequest,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
  );
  // A history turn carrying an injected DSH clock frame must be rejected.
  Object? clockHistoryReject;
  try {
    OfficialRequestProjector().project(
      preset: _preset,
      binding: bindingA,
      personaPrompt: _bracePersona,
      snapshot: _snapshot(scope: scopeA, requestId: 'ev-req-a-clockhistory-1'),
      history: <ProjectedHistoryTurn>[
        ProjectedHistoryTurn(
          sourceId: 'ev-msg-clock-1',
          role: 'user',
          content:
              '<system-reminder>\nTime sampled while preparing turn 1: 2026-12-18T07:33:40+08:00\n</system-reminder>',
          aiProfileId: _aiAProfile,
          aiAccountId: _aiAAccount,
        ),
      ],
      userInput: '历史里混入 DSH 时钟。',
    );
  } catch (error) {
    clockHistoryReject = error;
  }
  scenarios.add(<String, Object?>{
    'id': 'persona-quotes-dsh-and-history-clock',
    'intent':
        '人格正文引用 DSH 默认句/伙伴/时钟词句不误伤；历史中注入的 DSH 时钟/提醒帧被默认标记扫描拒绝（defaultMarker），构造为 history 段时 noDefaultDSHSegments/timeOnce 判负',
    'expectedOk': true,
    'verdict': _verdictJson(quotedVerdict),
    'historyClockInjection': <String, Object?>{
      'rejected': clockHistoryReject is OfficialRequestRejected,
      'reason': clockHistoryReject is OfficialRequestRejected
          ? clockHistoryReject.reason.wire
          : null,
      'markerIds': clockHistoryReject is OfficialRequestRejected
          ? JingyuPersonaPreset.instance.matchSuppressionMarkers(
              '<system-reminder>\nTime sampled while preparing turn 1: 2026-12-18T07:33:40+08:00\n</system-reminder>',
              timeClockOnly: true,
            )
          : const <String>[],
    },
  });

  // --- 8. honest unknown time / location ------------------------------------
  final unknownSnap = _snapshot(
    scope: scopeA,
    requestId: 'ev-req-a-unknown-1',
    offsetMinutes: null,
    iana: null,
  );
  final unknownReq = OfficialRequestProjector().project(
    preset: _preset,
    binding: bindingA,
    personaPrompt: _bracePersona,
    snapshot: unknownSnap,
    userInput: '时区未知时的请求。',
  );
  final unknownVerdict = _verifier.verify(
    unknownReq,
    binding: bindingA,
    preset: _preset,
    personaVersion: bindingA.personaVersion,
    personaDigest: bindingA.personaDigest,
    expectedTimeSnapshotId: unknownSnap.snapshotId,
  );
  final tailSegments = unknownReq.segments
      .where((s) => s.kind == OfficialSegmentKind.timeTail)
      .toList();
  final tailText = tailSegments.length == 1 ? tailSegments.single.content : '';
  scenarios.add(
    _scenario(
      'unknown-time',
      '缺 IANA/偏移/地点一律「未知」，不读设备时区、不猜地点，时间证据仍只有一份',
      verdict: unknownVerdict,
      extra: <String, Object?>{
        'localTimeUnknown': tailText.contains('当前本地时间：未知'),
        'zoneUnknown': tailText.contains('时区：未知'),
        'locationUnknown': tailText.contains('地点：未知'),
        'noGuessedZone':
            !tailText.contains('Asia/Shanghai') && !tailText.contains('+08:00'),
      },
    ),
  );

  // --- 9. history with legacy unknown timestamp ------------------------------
  final bindingLegacy = _binding(
    aiProfileId: _aiAProfile,
    aiAccountId: _aiAAccount,
    personaPrompt: _plainPersona,
    personaVersion: 4,
    authGeneration: 5,
    sessionId: 'ev-session-legacy',
    conversationId: 'ev-conv-legacy',
  );
  final legacyHistoryReq = OfficialRequestProjector().project(
    preset: _preset,
    binding: bindingLegacy,
    personaPrompt: _plainPersona,
    snapshot: _snapshot(
      scope: 'ev-conv-legacy',
      requestId: 'ev-req-legacy-1',
      authVersion: bindingLegacy.authGeneration,
    ),
    history: const <ProjectedHistoryTurn>[
      ProjectedHistoryTurn(
        sourceId: 'ev-legacy-1',
        role: 'user',
        content: '旧记录没有时间戳',
        aiProfileId: _aiAProfile,
        aiAccountId: _aiAAccount,
      ),
    ],
    userInput: '旧历史时间未知。',
  );
  final legacyVerdict = _verifier.verify(
    legacyHistoryReq,
    binding: bindingLegacy,
    preset: _preset,
    personaVersion: bindingLegacy.personaVersion,
    personaDigest: bindingLegacy.personaDigest,
    expectedTimeSnapshotId: legacyHistoryReq.snapshot.snapshotId,
  );
  scenarios.add(<String, Object?>{
    'id': 'legacy-unknown-history-time',
    'intent': '旧历史缺时间戳时保留并标 [时间未知]，不猜测',
    'expectedOk': true,
    'verdict': _verdictJson(legacyVerdict),
    'legacyLabelPresent': legacyHistoryReq.segments
        .where((s) => s.kind == OfficialSegmentKind.history)
        .any((s) => s.content.contains('[时间未知]')),
  });

  out['version'] = 1;
  out['unit'] = 'R3/G3a';
  out['baseline'] = 'main@be2fa326cef384111616a2313e60c306699350c5';
  out['generatedBy'] = 'packages/jingyu_core/tool/g3a_evidence.dart';
  out['note'] =
      'Content-free public evidence: counts, digests, check ids and short marker ids only. '
      'No persona text, system segment, history text, memory text or user input is included. '
      'Private DSH 0.3.0-rc.2 runtime injection (preset provider plugin) is not executed here; '
      'this verifies the public reference projector/verifier contract.';
  out['preset'] = _preset.toJson();
  out['suppressedDefaults'] = <String>[
    for (final d in _preset.suppressedDefaults) d.id,
  ];
  out['suppressionMarkerIds'] = <String>[
    for (final m in _preset.suppressionMarkers) m.id,
  ];
  out['scenarios'] = scenarios;
  return out;
}

void main() {
  final result = _buildEvidence();
  stdout.writeln(const JsonEncoder.withIndent('  ').convert(result));
}
