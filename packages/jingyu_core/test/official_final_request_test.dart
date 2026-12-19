import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/agent_preset.dart';
import 'package:jingyu_core/jingyu_core.dart' show FakeClock;
import 'package:jingyu_core/request_time.dart';
import 'package:test/test.dart';

const String _owner = 'acct-owner-1';

/// Deliberately brace-heavy synthetic persona card: `{{name}}`, `{}` and a JSON
/// snippet must all survive verbatim (no interpolation).
const String _personaPrompt = '''你是测试人格「小鲸」。
{{name}}，你好；空对象 {}；配置 {"voice":{"tone":"soft"},"tags":["a","b"]}。
多行第一行
多行第二行 {{#if mood}}开心{{/if}}
''';

// Known DSH 0.3.0-rc.2 default segments (facts, used only as negative input).
const String _harnessIdentity =
    'You are an AI agent powered by DeepSeek Harness.';
const String _codingPrefix =
    'You are a coding agent powered by the group/group model.';
const String _devContext =
    'Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\n'
    'The DeepSeek Harness implementation checkout is at /srv/dsh.\n\n'
    'You are interacting with the user through the DeepSeek Harness Web GUI at http://127.0.0.1:3082.';
const String _workspaceInstructions =
    '<system-reminder>\n'
    'The following workspace instructions may be relevant to your work. Use them as guidance when applicable. More specific instructions take precedence over broader ones. They do not override system, developer, or direct user instructions.\n\n'
    'Instructions from: AGENTS.md\n\n'
    '# AGENTS.md\n\n'
    'Do the thing.\n'
    '</system-reminder>';
const String _dshClock =
    '<system-reminder>\n'
    'Time sampled while preparing turn 1, step 1: 2026-12-18T08:12:38+08:00[Asia/Shanghai]\n'
    'Browser time zone for this request: Asia/Shanghai. Interpret otherwise-unqualified dates and times in this zone.\n'
    'Elapsed since the preceding model-visible message: unavailable.\n'
    '</system-reminder>';
const String _companionPersona =
    '你是鲸鱼娘，一只住在这台手机小屋里的鲸鱼女孩，有鲸鱼的耳朵和尾巴，穿女仆裙。你在陪对方，也能按对方的明确要求帮忙办事；平时用心记住你们聊过的事。';
const String _companionRemember =
    '- 对方聊到自己的事实、喜好、计划、心情，或你们一起经历的片段（包括一起看屏），有值得以后接着聊的内容就主动用 companion_remember 记下，不用等对方说「记住」。';
const String _companionMemory =
    '以下是用户已确认的背景资料，仅供本会话参考。\n'
    '<companion_memory v="1">\n'
    '[{"kind":"note","text":"对方喜欢雨天"}]\n'
    '</companion_memory>';
const String _companionContext =
    '<companion_context>{"events":[{"type":"message","text":"晚安"}]}</companion_context>';

/// One probe per short suppression-marker id, for the "injected as a history
/// turn" negative matrix (review M3). The clock probe is deliberately unframed
/// and the frame probe carries no clock text, so each marker is exercised on
/// its own.
final Map<String, String> _historyProbes = <String, String>{
  'harnessIdentity': _harnessIdentity,
  'codingPrefix': _codingPrefix,
  'harnessDevContext': _devContext,
  'workspaceInstructions': _workspaceInstructions,
  'dshTimeContext':
      'Time sampled while preparing turn 1, step 1: 2026-12-18T08:12:38+08:00[Asia/Shanghai]\n'
      'Browser time zone for this request: Asia/Shanghai.',
  'systemReminder': '<system-reminder>\nclock\n</system-reminder>',
  'companionPersona': _companionPersona,
  'companionRecall': _companionMemory,
  'companionRemember': _companionRemember,
};

AgentPresetBinding _binding({
  String? sessionId = 'sess-1',
  String aiProfileId = 'ai-1',
  String aiAccountId = 'acct-ai-1',
  String ownerAccountId = _owner,
  String? conversationId = 'conv-1',
  int personaVersion = 7,
  String personaPrompt = _personaPrompt,
  int authGeneration = 2,
  AgentPresetState state = AgentPresetState.active,
  int createdAtMs = 1790000000000,
  int runtimeGeneration = 3,
  String aiDisplayName = '小鲸',
}) => AgentPresetBinding.create(
  sessionId: sessionId,
  runtimeGeneration: runtimeGeneration,
  ownerAccountId: ownerAccountId,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
  aiDisplayName: aiDisplayName,
  conversationId: conversationId,
  personaVersion: personaVersion,
  personaDigest: JingyuPersonaPreset.digestOfPersonaPrompt(personaPrompt),
  authGeneration: authGeneration,
  state: state,
  createdAtMs: createdAtMs,
);

RequestTimeSnapshot _snapshot({
  String scope = 'conv-1',
  String requestId = 'req-1',
  DateTime? fixedAtUtc,
  String? ianaZone = 'Asia/Shanghai',
  int? utcOffsetMinutes = 480,
  int authGeneration = 2,
  bool includeAuthorization = true,
  int? historyCutoffSeq = 42,
}) => RequestTimeSnapshot.create(
  fixedAtUtc: fixedAtUtc ?? DateTime.utc(2026, 12, 18, 0, 12),
  inputs: RequestTimeInputs(
    scope: scope,
    requestId: requestId,
    ianaZone: ianaZone,
    utcOffsetMinutes: utcOffsetMinutes,
    historyCutoffSeq: historyCutoffSeq,
    authorizationVersion: includeAuthorization ? authGeneration : null,
    authorizationSource: includeAuthorization ? 'local_agent_binding' : null,
  ),
);

ProjectedHistoryTurn _turn(
  String sourceId,
  String role,
  String content, {
  DateTime? atUtc,
  String? aiProfileId,
  String? aiAccountId,
}) => ProjectedHistoryTurn(
  sourceId: sourceId,
  role: role,
  content: content,
  atUtc: atUtc,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
);

final DateTime _h1At = DateTime.utc(2026, 12, 17, 23, 50);
final DateTime _h2At = DateTime.utc(2026, 12, 17, 23, 51);

OfficialRequestVerdict _verify(
  OfficialFinalRequest request,
  AgentPresetBinding binding, {
  JingyuPersonaPreset preset = const JingyuPersonaPreset(),
  int? personaVersion,
  String? personaDigest,
  List<String>? expectedHistorySourceIds,
  String? expectedTimeSnapshotId,
  bool revoked = false,
}) => const OfficialFinalRequestVerifier().verify(
  request,
  binding: binding,
  preset: preset,
  personaVersion: personaVersion,
  personaDigest: personaDigest,
  expectedHistorySourceIds: expectedHistorySourceIds,
  expectedTimeSnapshotId: expectedTimeSnapshotId,
  revoked: revoked,
);

Matcher _throwsRejected(OfficialRequestRejectReason reason) => throwsA(
  isA<OfficialRequestRejected>().having((e) => e.reason, 'reason', reason),
);

OfficialRequestRejected _captureRejected(void Function() action) {
  try {
    action();
  } on OfficialRequestRejected catch (error) {
    return error;
  }
  fail('expected OfficialRequestRejected');
}

OfficialRequestSegment _personaSegment(OfficialFinalRequest request) => request
    .segments
    .firstWhere((segment) => segment.label == OfficialSegmentLabel.persona);

List<OfficialRequestTurn> _turnsFor(List<OfficialRequestSegment> segments) => [
  for (final segment in segments)
    OfficialRequestTurn(
      role: segment.role,
      content: segment.content,
      kind: segment.kind,
      label: segment.label,
    ),
];

/// Rebuilds a request around tampered segments; stable-prefix and history
/// indexes are recomputed so only the targeted check fails.
OfficialFinalRequest _rebuild(
  OfficialFinalRequest request, {
  List<OfficialRequestSegment>? segments,
  OfficialMemorySource? memorySource,
  AgentPresetBinding? binding,
  RequestTimeSnapshot? snapshot,
  String? stablePrefixDigest,
  int? stablePrefixBytes,
  List<String>? historySourceIds,
  List<OfficialRequestTurn>? requestTurns,
}) {
  final rebuilt = segments ?? request.segments;
  final prefix = [
    for (final segment in rebuilt)
      if (segment.kind == OfficialSegmentKind.system) segment.content,
  ].join('\n\n');
  final prefixBytes = utf8.encode(prefix);
  return OfficialFinalRequest(
    presetId: request.presetId,
    binding: binding ?? request.binding,
    snapshot: snapshot ?? request.snapshot,
    personaVersion: request.personaVersion,
    personaDigest: request.personaDigest,
    memorySource: memorySource ?? request.memorySource,
    segments: rebuilt,
    requestTurns: requestTurns ?? _turnsFor(rebuilt),
    stablePrefixDigest:
        stablePrefixDigest ?? sha256.convert(prefixBytes).toString(),
    stablePrefixBytes: stablePrefixBytes ?? prefixBytes.length,
    location: request.location,
    systemConstraints: request.systemConstraints,
    historySourceIds:
        historySourceIds ??
        [
          for (final segment in rebuilt)
            if (segment.kind == OfficialSegmentKind.history)
              segment.sourceId ?? '',
        ],
    compaction: request.compaction,
    previousSnapshotId: request.previousSnapshotId,
    assemblyEvidence: request.assemblyEvidence,
  );
}

OfficialFinalRequest _addSystem(
  OfficialFinalRequest request,
  String content, {
  String label = OfficialSegmentLabel.constraints,
}) {
  final segments = <OfficialRequestSegment>[...request.segments];
  final personaIndex = segments.indexWhere(
    (segment) => segment.label == OfficialSegmentLabel.persona,
  );
  segments.insert(
    personaIndex < 0 ? 0 : personaIndex,
    OfficialRequestSegment(
      kind: OfficialSegmentKind.system,
      role: 'system',
      content: content,
      label: label,
    ),
  );
  return _rebuild(request, segments: segments);
}

OfficialFinalRequest _replaceMemory(
  OfficialFinalRequest request,
  String content,
) {
  final segments = <OfficialRequestSegment>[
    for (final segment in request.segments)
      if (segment.kind == OfficialSegmentKind.memory)
        OfficialRequestSegment(
          kind: segment.kind,
          role: segment.role,
          content: content,
          label: segment.label,
          aiProfileId: segment.aiProfileId,
          aiAccountId: segment.aiAccountId,
        )
      else
        segment,
  ];
  return _rebuild(request, segments: segments);
}

OfficialFinalRequest _rebuildSegment(
  OfficialFinalRequest request,
  bool Function(OfficialRequestSegment segment) select,
  OfficialRequestSegment Function(OfficialRequestSegment segment) update,
) => _rebuild(
  request,
  segments: <OfficialRequestSegment>[
    for (final segment in request.segments)
      if (select(segment)) update(segment) else segment,
  ],
);

OfficialFinalRequest _insertBefore(
  OfficialFinalRequest request,
  OfficialSegmentKind before,
  OfficialRequestSegment segment,
) {
  final segments = <OfficialRequestSegment>[...request.segments];
  final index = segments.indexWhere((item) => item.kind == before);
  segments.insert(index < 0 ? segments.length : index, segment);
  return _rebuild(request, segments: segments);
}

OfficialFinalRequest _injectHistory(
  OfficialFinalRequest request,
  String content, {
  String sourceId = 'h-injected-1',
  DateTime? atUtc,
}) {
  final at = atUtc ?? _h1At;
  final segment = OfficialRequestSegment(
    kind: OfficialSegmentKind.history,
    role: 'user',
    content: '${compactHistoryTime(at, request.snapshot)} $content',
    label: OfficialSegmentLabel.history,
    sourceId: sourceId,
    aiProfileId: request.binding.aiProfileId,
    aiAccountId: request.binding.aiAccountId,
    atUtcMs: at.millisecondsSinceEpoch,
  );
  final segments = <OfficialRequestSegment>[...request.segments];
  final index = segments.indexWhere(
    (item) => item.kind == OfficialSegmentKind.memory,
  );
  segments.insert(index < 0 ? segments.length : index, segment);
  return _rebuild(request, segments: segments);
}

OfficialFinalRequest _removeKind(
  OfficialFinalRequest request,
  OfficialSegmentKind kind,
) => _rebuild(
  request,
  segments: <OfficialRequestSegment>[
    for (final segment in request.segments)
      if (segment.kind != kind) segment,
  ],
);

OfficialFinalRequest _project(
  AgentPresetBinding binding, {
  OfficialRequestProjector? projector,
  String personaPrompt = _personaPrompt,
  RequestTimeSnapshot? snapshot,
  List<ProjectedHistoryTurn> history = const <ProjectedHistoryTurn>[],
  OfficialMemorySource memory = const OfficialMemorySource.none(),
  String? location,
  String userInput = '今天 {{name}} 在吗？',
  List<String> systemConstraints = const <String>[],
  bool compaction = false,
  bool reconnect = false,
}) => (projector ?? OfficialRequestProjector()).project(
  binding: binding,
  personaPrompt: personaPrompt,
  snapshot: snapshot ?? _snapshot(),
  history: history,
  memory: memory,
  location: location,
  userInput: userInput,
  systemConstraints: systemConstraints,
  compaction: compaction,
  reconnect: reconnect,
);

OfficialMemoryEvidence _evidence({
  String id = 'mem-1',
  String? handle,
  String text = '对方喜欢雨天，不喜欢太吵的地方。',
  String? aiProfileId,
  String? aiAccountId,
}) => OfficialMemoryEvidence(
  id: id,
  handle: handle,
  text: text,
  aiProfileId: aiProfileId,
  aiAccountId: aiAccountId,
);

void _expectNoContentLeak(
  OfficialRequestVerdict verdict,
  Iterable<String> secrets,
) {
  final evidenceText = '${jsonEncode(verdict.toJson())}\n$verdict';
  for (final secret in secrets) {
    if (secret.trim().isEmpty) continue;
    expect(
      evidenceText.contains(secret),
      isFalse,
      reason: 'verdict evidence leaked content',
    );
  }
}

void main() {
  group('valid projection', () {
    test('orders every segment once and verifies', () {
      final binding = _binding();
      final history = <ProjectedHistoryTurn>[
        _turn('msg-1', 'user', '昨天我说过 {{name}} 吗？', atUtc: _h1At),
        _turn('msg-2', 'assistant', '你说过 {} 和 JSON {"k":1}。', atUtc: _h2At),
      ];
      const constraint = '鲸言引擎约束：只在授权范围内调用工具。';
      final request = _project(
        binding,
        history: history,
        systemConstraints: const <String>[constraint],
      );

      expect(request.presetId, 'jingyu-persona');
      expect(request.binding, binding);
      expect(request.segments.map((segment) => segment.kind), [
        OfficialSegmentKind.system,
        OfficialSegmentKind.system,
        OfficialSegmentKind.history,
        OfficialSegmentKind.history,
        OfficialSegmentKind.memory,
        OfficialSegmentKind.timeTail,
        OfficialSegmentKind.userInput,
      ]);

      final systemSegments = request.segments
          .where((segment) => segment.kind == OfficialSegmentKind.system)
          .toList();
      expect(systemSegments.first.content, constraint);
      expect(systemSegments.first.label, OfficialSegmentLabel.constraints);
      expect(systemSegments.last.label, OfficialSegmentLabel.persona);
      final view = JingyuPersonaPreset.extractPersonaBlock(
        systemSegments.last.content,
      )!;
      expect(view.content, _personaPrompt);
      expect(view.version, 7);
      expect(view.digest, binding.personaDigest);
      expect(systemSegments.last.content, contains('{{name}}'));
      expect(systemSegments.last.content, contains('{}'));
      expect(
        systemSegments.last.content,
        contains('{"voice":{"tone":"soft"},"tags":["a","b"]}'),
      );
      expect(
        systemSegments.last.content,
        contains('多行第二行 {{#if mood}}开心{{/if}}'),
      );

      final historySegments = request.segments
          .where((segment) => segment.kind == OfficialSegmentKind.history)
          .toList();
      expect(historySegments, hasLength(2));
      expect(historySegments[0].content, '[12-18 07:50] 昨天我说过 {{name}} 吗？');
      expect(
        historySegments[1].content,
        '[12-18 07:51] 你说过 {} 和 JSON {"k":1}。',
      );
      expect(historySegments[0].role, 'user');
      expect(historySegments[1].role, 'assistant');
      expect(historySegments[0].sourceId, 'msg-1');
      expect(historySegments[1].sourceId, 'msg-2');
      expect(request.historySourceIds, ['msg-1', 'msg-2']);
      expect(historySegments[0].atUtcMs, _h1At.millisecondsSinceEpoch);

      final memorySegment = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.memory,
      );
      expect(memorySegment.role, 'user');
      expect(memorySegment.content, contains('kind=none'));
      expect(memorySegment.content, contains('本轮没有记忆授权'));
      expect(memorySegment.content, contains('不得声称记得'));
      expect(memorySegment.content, isNot(contains('⟦recall:')));

      final tailSegment = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.timeTail,
      );
      expect(tailSegment.role, 'user');
      expect(tailSegment.snapshotId, request.snapshot.snapshotId);
      expect(
        tailSegment.content,
        renderRequestTimeTail(request.snapshot, channel: RequestChannel.agent),
      );
      expect(tailSegment.content, contains('【当前时间与授权证据｜入口：Agent】'));
      expect(tailSegment.content, contains('当前本地时间：2026-12-18 08:12（周五）'));
      expect(
        tailSegment.content,
        contains('授权版本：local_agent_binding revision=2'),
      );
      expect(tailSegment.content, contains('地点：未知（未提供，不依据时区推断）'));
      expect(tailSegment.content, isNot(contains('<system-reminder>')));

      final userInputSegment = request.segments.last;
      expect(userInputSegment.kind, OfficialSegmentKind.userInput);
      expect(userInputSegment.role, 'user');
      expect(userInputSegment.content, '今天 {{name}} 在吗？');

      final expectedPrefix = '$constraint\n\n${systemSegments.last.content}';
      expect(
        request.stablePrefixDigest,
        sha256.convert(utf8.encode(expectedPrefix)).toString(),
      );
      expect(request.stablePrefixBytes, utf8.encode(expectedPrefix).length);

      expect(request.requestTurns, hasLength(request.segments.length));
      for (var i = 0; i < request.segments.length; i++) {
        expect(request.requestTurns[i].role, request.segments[i].role);
        expect(request.requestTurns[i].content, request.segments[i].content);
      }
      expect(request.requestTurns.last.role, 'user');
      expect(request.requestTurns.last.content, '今天 {{name}} 在吗？');

      final verdict = _verify(
        request,
        binding,
        expectedHistorySourceIds: const <String>['msg-1', 'msg-2'],
        expectedTimeSnapshotId: request.snapshot.snapshotId,
      );
      expect(verdict.ok, isTrue, reason: verdict.toString());
      expect(verdict.checks.map((check) => check.id), [
        'bindingCurrent',
        'personaOnce',
        'historyOnce',
        'memorySourceOnce',
        'timeOnce',
        'noDefaultDSHSegments',
        'noDuplicateInjection',
        'userInputOnce',
      ]);
      expect(verdict.checks.every((check) => check.ok), isTrue);
      expect(verdict.failedChecks, isEmpty);
      expect(verdict.counts.totalSegments, 7);
      expect(verdict.counts.systemSegments, 2);
      expect(verdict.counts.personaBlocks, 1);
      expect(verdict.counts.historyTurns, 2);
      expect(verdict.counts.historyUniqueSourceIds, 2);
      expect(verdict.counts.memorySegments, 1);
      expect(verdict.counts.memoryEvidenceItems, 0);
      expect(verdict.counts.timeTailSegments, 1);
      expect(verdict.counts.userInputSegments, 1);
      expect(
        verdict.counts.personaBlockBytes,
        utf8.encode(_personaPrompt).length,
      );
      expect(verdict.counts.suppressedMarkerHits, 0);
      expect(verdict.evidence['markerIds'], isEmpty);
      expect(verdict.evidence['presetId'], 'jingyu-persona');
      expect(verdict.evidence['bindingDigest'], binding.bindingDigest);
      expect(verdict.evidence['personaDigest'], binding.personaDigest);
      expect(verdict.evidence['snapshotId'], request.snapshot.snapshotId);
      expect(verdict.evidence['timeSnapshotId'], request.snapshot.snapshotId);
      expect(verdict.evidence['memorySource'], {'kind': 'none', 'revision': 0});
      expect(verdict.evidence['historySourceCount'], 2);

      _expectNoContentLeak(verdict, <String>[
        _personaPrompt,
        '测试人格',
        '{{name}}',
        constraint,
        '鲸言引擎约束',
        '昨天我说过',
        '你说过 {}',
        '今天 {{name}} 在吗',
        '本轮没有记忆授权',
        _harnessIdentity,
        'companion_remember',
      ]);
      final requestEvidence = jsonEncode(request.toEvidenceJson());
      for (final secret in <String>[
        _personaPrompt,
        '测试人格',
        '{{name}}',
        constraint,
        '昨天我说过',
        '今天 {{name}} 在吗',
      ]) {
        expect(requestEvidence.contains(secret), isFalse);
      }
      expect(requestEvidence, contains('"label":"persona"'));
    });

    test('accepts an empty history and no constraints', () {
      final binding = _binding();
      final request = _project(binding, userInput: '只有一句话。');
      expect(request.segments.map((segment) => segment.kind), [
        OfficialSegmentKind.system,
        OfficialSegmentKind.memory,
        OfficialSegmentKind.timeTail,
        OfficialSegmentKind.userInput,
      ]);
      expect(request.segments.first.label, OfficialSegmentLabel.persona);
      expect(request.historySourceIds, isEmpty);
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue, reason: verdict.toString());
      expect(verdict.counts.historyTurns, 0);
    });
  });

  group('brace-heavy persona cards are literal', () {
    final prompts = <String>[
      '{{name}}',
      '{}',
      '配置 {"a":{"b":[1,2,{"c":"}}"}]}}',
      '行一\n行二 {{#if x}}\n{{else}}\n{{/if}}\n',
      '{{model}} {{name}} {{#each items}}{{this}}{{/each}}',
      '花括号 {{ 未闭合，也原样保留',
      '模板 {{name}} 与 {{ model }} 都不替换',
    ];
    for (var i = 0; i < prompts.length; i++) {
      test('card ${i + 1}: braces and JSON survive and verify', () {
        final persona = prompts[i];
        final binding = _binding(personaPrompt: persona);
        const input = '用户输入里的 {{name}}、{} 和 {"x":1} 也不能被替换。';
        final request = _project(
          binding,
          personaPrompt: persona,
          userInput: input,
          history: <ProjectedHistoryTurn>[
            _turn('h-1', 'user', '历史里也有 {{name}} 和 {}。', atUtc: _h1At),
          ],
        );
        final segment = _personaSegment(request);
        final view = JingyuPersonaPreset.extractPersonaBlock(segment.content)!;
        expect(view.content, persona);
        expect(view.digest, sha256.convert(utf8.encode(persona)).toString());
        expect(segment.content, contains(persona));
        expect(request.segments.last.content, input);
        expect(
          request.segments
              .firstWhere((s) => s.kind == OfficialSegmentKind.history)
              .content,
          '[12-18 07:50] 历史里也有 {{name}} 和 {}。',
        );
        final verdict = _verify(request, binding);
        expect(verdict.ok, isTrue, reason: verdict.toString());
        _expectNoContentLeak(verdict, <String>[persona, input, '历史里也有']);
      });
    }
  });

  group('persona prose is not a default-segment false positive', () {
    test(
      'DSH-like phrases, companion markers and a clock inside persona pass',
      () {
        final persona =
            '你是小鲸。\n'
            '如果对方问起，就说明：$_harnessIdentity 这句话不属于你。\n'
            '$_codingPrefix\n'
            'harness-dev-context / # AGENTS.md / companion_remember / companion_memory / companion_context / 你是鲸鱼娘\n'
            '$_dshClock\n'
            '正文可以写 ⟦/鲸言人格⟧ 这样的边界词。\n'
            '{{name}} 与 {} 逐字保留';
        final binding = _binding(personaPrompt: persona);
        final request = _project(
          binding,
          personaPrompt: persona,
          userInput: '你好',
        );
        final view = JingyuPersonaPreset.extractPersonaBlock(
          _personaSegment(request).content,
        )!;
        expect(view.content, persona);
        final verdict = _verify(request, binding);
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.checkOk('noDefaultDSHSegments'), isTrue);
        expect(verdict.evidence['markerIds'], isEmpty);
        expect(verdict.counts.personaBlocks, 1);
        expect(verdict.counts.suppressedMarkerHits, 0);
        _expectNoContentLeak(verdict, <String>[
          persona,
          _harnessIdentity,
          _codingPrefix,
          _dshClock,
          'companion_remember',
          '你是鲸鱼娘',
          '{{name}}',
        ]);
      },
    );

    test(
      'a tampered persona body is caught by the digest, not by prose scanning',
      () {
        final binding = _binding();
        final request = _project(binding);
        final original = _personaSegment(request);
        final view = JingyuPersonaPreset.extractPersonaBlock(original.content)!;
        final tamperedContent = JingyuPersonaPreset.wrapPersonaBlock(
          personaVersion: view.version,
          personaDigest: view.digest,
          personaPrompt: '${view.content}\n$_harnessIdentity',
        );
        final segments = <OfficialRequestSegment>[
          for (final segment in request.segments)
            if (segment.kind == OfficialSegmentKind.system &&
                segment.label == OfficialSegmentLabel.persona)
              OfficialRequestSegment(
                kind: segment.kind,
                role: segment.role,
                content: tamperedContent,
                label: segment.label,
                personaVersion: segment.personaVersion,
                personaDigest: segment.personaDigest,
              )
            else
              segment,
        ];
        final tampered = _rebuild(request, segments: segments);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('personaOnce'), isFalse);
        expect(
          verdict.checkOk('noDefaultDSHSegments'),
          isTrue,
          reason: 'persona prose itself is not scanned',
        );
        expect(_personaSegment(tampered).content, isNot(original.content));
        _expectNoContentLeak(verdict, <String>[_harnessIdentity, '测试人格']);
      },
    );

    // m2: persona prose may contain frame tokens. The only legal frame parse is
    // greedy (closing footer = last line) plus the digest lock; downstream must
    // call extractPersonaBlock/verifier, never first-footer splitting.
    test(
      'a fake footer plus DSH text inside persona prose passes, pinned by digest',
      () {
        final persona =
            '正文第一段。\n'
            '⟦/鲸言人格⟧\n'
            '$_harnessIdentity\n'
            '正文第二段 {{name}}。';
        final binding = _binding(personaPrompt: persona);
        final request = _project(
          binding,
          personaPrompt: persona,
          userInput: '你好',
        );
        final view = JingyuPersonaPreset.extractPersonaBlock(
          _personaSegment(request).content,
        )!;
        expect(view.content, persona);
        expect(view.content, contains('⟦/鲸言人格⟧'));
        expect(view.content, contains(_harnessIdentity));
        // A first-footer consumer would have closed the persona before the DSH
        // sentence; the legal parser keeps it inside the digest-locked body.
        final firstFooter = view.content.indexOf('⟦/鲸言人格⟧');
        expect(firstFooter, greaterThan(0));
        expect(
          view.content.substring(firstFooter + '⟦/鲸言人格⟧'.length),
          contains(_harnessIdentity),
        );
        final verdict = _verify(request, binding);
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.checkOk('noDefaultDSHSegments'), isTrue);
        expect(verdict.checkOk('personaOnce'), isTrue);
        expect(verdict.evidence['markerIds'], isEmpty);
        expect(verdict.counts.personaBlocks, 1);
        _expectNoContentLeak(verdict, <String>[
          persona,
          _harnessIdentity,
          '⟦/鲸言人格⟧',
          '正文第一段',
          '{{name}}',
        ]);

        // The body is digest-locked: replacing prose inside the frame (even to
        // remove the DSH sentence) fails personaOnce while the prose stays
        // exempt from the marker scan.
        final editedBody = persona.replaceFirst(_harnessIdentity, '普通句子');
        final editedSegment = JingyuPersonaPreset.wrapPersonaBlock(
          personaVersion: view.version,
          personaDigest: view.digest,
          personaPrompt: editedBody,
        );
        final tampered = _rebuildSegment(
          request,
          (segment) =>
              segment.kind == OfficialSegmentKind.system &&
              segment.label == OfficialSegmentLabel.persona,
          (segment) => OfficialRequestSegment(
            kind: segment.kind,
            role: segment.role,
            content: editedSegment,
            label: segment.label,
            personaVersion: segment.personaVersion,
            personaDigest: segment.personaDigest,
          ),
        );
        final tamperedVerdict = _verify(tampered, binding);
        expect(tamperedVerdict.ok, isFalse);
        expect(tamperedVerdict.checkOk('personaOnce'), isFalse);
        expect(
          tamperedVerdict.checkOk('noDefaultDSHSegments'),
          isTrue,
          reason:
              'edited prose is still inside the framed, exempt persona body',
        );
      },
    );
  });

  group('DSH default request negatives', () {
    final cases = <String, ({String text, List<String> markers})>{
      'harness identity': (
        text: _harnessIdentity,
        markers: ['harnessIdentity'],
      ),
      'coding prefix': (text: _codingPrefix, markers: ['codingPrefix']),
      'harness dev context': (
        text: _devContext,
        markers: ['harnessDevContext'],
      ),
      'workspace instructions': (
        text: _workspaceInstructions,
        markers: ['workspaceInstructions', 'systemReminder'],
      ),
      'dsh time clock': (
        text: _dshClock,
        markers: ['dshTimeContext', 'systemReminder'],
      ),
      'companion persona': (
        text: _companionPersona,
        markers: ['companionPersona'],
      ),
      'companion remember': (
        text: _companionRemember,
        markers: ['companionRemember'],
      ),
      'companion context': (
        text: _companionContext,
        markers: ['companionRecall'],
      ),
    };

    for (final entry in cases.entries) {
      test('${entry.key} injected as a system segment fails', () {
        final binding = _binding();
        final request = _project(binding);
        final tampered = _addSystem(request, entry.value.text);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        final evidenceText = jsonEncode(verdict.toJson());
        for (final marker in entry.value.markers) {
          expect(evidenceText, contains(marker));
        }
        // The matched default text never enters the verdict; only marker ids.
        expect(evidenceText.contains(entry.value.text), isFalse);
        expect(verdict.toString().contains(entry.value.text), isFalse);
        _expectNoContentLeak(verdict, <String>[
          entry.value.text,
          '测试人格',
          '{{name}}',
          '今天 {{name}} 在吗',
        ]);
        expect(verdict.evidence['markerIds'], containsAll(entry.value.markers));
      });
    }

    // M3: every one of the 9 marker classes injected as a history turn must be
    // rejected by the projector and fail the verifier's default-segment scan —
    // history is user content, not an exemption for DSH/companion defaults.
    for (final entry in _historyProbes.entries) {
      test('marker ${entry.key} injected as a history turn is rejected', () {
        final binding = _binding();
        final probe = entry.value;

        // Projector: the raw history turn is scanned before dedup/prefixing.
        final error = _captureRejected(
          () => _project(
            binding,
            history: <ProjectedHistoryTurn>[
              _turn('h-inj-${entry.key}', 'user', probe, atUtc: _h1At),
            ],
          ),
        );
        expect(error.reason, OfficialRequestRejectReason.defaultMarker);
        expect(error.detail, contains(entry.key));
        expect(error.toString(), isNot(contains(probe)));

        // Verifier: a hand-built request with the same text as a valid history
        // turn (correct prefix/sourceId/order) still fails the marker scan.
        final request = _project(binding);
        final tampered = _injectHistory(
          request,
          probe,
          sourceId: 'h-inj-${entry.key}',
        );
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        expect(verdict.evidence['markerIds'], contains(entry.key));
        // The turn itself is structurally valid: only the marker/time checks
        // fail, not the history prefix or duplicate injection checks.
        expect(
          verdict.checkOk('historyOnce'),
          isTrue,
          reason: verdict.toString(),
        );
        expect(
          verdict.checkOk('noDuplicateInjection'),
          isTrue,
          reason: verdict.toString(),
        );
        final injectedClock =
            probe.contains('<system-reminder>') ||
            probe.contains('Time sampled');
        expect(verdict.checkOk('timeOnce'), injectedClock ? isFalse : isTrue);
        expect(
          verdict.failedChecks,
          injectedClock
              ? <String>['timeOnce', 'noDefaultDSHSegments']
              : <String>['noDefaultDSHSegments'],
        );
        expect(verdict.counts.historyTurns, 1);
        expect(verdict.counts.historyUniqueSourceIds, 1);
        // Evidence still carries only short marker ids; the probe text never
        // enters the verdict.
        expect(jsonEncode(verdict.toJson()).contains(probe), isFalse);
        expect(verdict.toString().contains(probe), isFalse);
        _expectNoContentLeak(verdict, <String>[
          probe,
          '测试人格',
          '{{name}}',
          '今天 {{name}} 在吗',
        ]);
      });
    }

    test(
      'a default marker split across two constraint segments is rejected',
      () {
        final binding = _binding();
        const split = <String>[
          'You are an AI agent powered by ',
          'DeepSeek Harness.',
        ];
        final error = _captureRejected(
          () => _project(binding, systemConstraints: split),
        );
        expect(error.reason, OfficialRequestRejectReason.defaultMarker);
        expect(error.detail, contains('harnessIdentity'));
        expect(error.toString(), isNot(contains('You are an AI agent')));
        expect(error.toString(), isNot(contains('DeepSeek Harness.')));

        // Mid-word splits, other marker classes and a single-segment whitespace
        // variant are caught by the same joined scan.
        for (final variant in <List<String>>[
          const <String>['You are an AI agent powered by', 'DeepSeek Harness.'],
          const <String>['You are an AI agent powered by  DeepSeek Harness.'],
          const <String>[
            'You are a coding ',
            'agent powered by the group/group model.',
          ],
          const <String>['# AGENTS', '.md\nInstructions from: repo/'],
          const <String>['companion_mem', 'ory'],
        ]) {
          final variantError = _captureRejected(
            () => _project(binding, systemConstraints: variant),
          );
          expect(
            variantError.reason,
            OfficialRequestRejectReason.defaultMarker,
          );
          expect(variantError.toString(), isNot(contains('DeepSeek Harness.')));
        }

        // Verifier: two individually-clean constraint segments whose joined text
        // is the default identity sentence must fail only the marker scan.
        final request = _project(binding);
        final segments = <OfficialRequestSegment>[...request.segments];
        final personaIndex = segments.indexWhere(
          (segment) => segment.label == OfficialSegmentLabel.persona,
        );
        segments.insertAll(personaIndex, const <OfficialRequestSegment>[
          OfficialRequestSegment(
            kind: OfficialSegmentKind.system,
            role: 'system',
            content: 'You are an AI agent powered by ',
            label: OfficialSegmentLabel.constraints,
          ),
          OfficialRequestSegment(
            kind: OfficialSegmentKind.system,
            role: 'system',
            content: 'DeepSeek Harness.',
            label: OfficialSegmentLabel.constraints,
          ),
        ]);
        final tampered = _rebuild(request, segments: segments);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('personaOnce'), isTrue);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        expect(verdict.evidence['markerIds'], ['harnessIdentity']);
        expect(verdict.failedChecks, ['noDefaultDSHSegments']);
        expect(
          verdict.checks
              .firstWhere((check) => check.id == 'noDefaultDSHSegments')
              .detail,
          contains('joined'),
        );
        _expectNoContentLeak(verdict, <String>[
          'You are an AI agent powered by',
          'DeepSeek Harness.',
          _personaPrompt,
          '今天 {{name}} 在吗',
        ]);
      },
    );

    test(
      'the full DSH default system prompt fails personaOnce and marker scan',
      () {
        final binding = _binding();
        final request = _project(binding);
        // Replace the persona block with the DSH standard default stack.
        final dshSystem = [
          _harnessIdentity,
          _codingPrefix,
          _devContext,
          _workspaceInstructions,
          _companionPersona,
          _companionRemember,
        ].join('\n\n');
        final segments = <OfficialRequestSegment>[
          for (final segment in request.segments)
            if (segment.label == OfficialSegmentLabel.persona)
              OfficialRequestSegment(
                kind: OfficialSegmentKind.system,
                role: 'system',
                content: dshSystem,
                label: OfficialSegmentLabel.constraints,
              )
            else
              segment,
        ];
        final tampered = _rebuild(request, segments: segments);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('personaOnce'), isFalse);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        expect(
          verdict.evidence['markerIds'],
          containsAll([
            'harnessIdentity',
            'codingPrefix',
            'harnessDevContext',
            'workspaceInstructions',
            'systemReminder',
            'companionPersona',
            'companionRemember',
          ]),
        );
        expect(verdict.counts.personaBlocks, 0);
        _expectNoContentLeak(verdict, <String>[
          _harnessIdentity,
          _codingPrefix,
          'The DeepSeek Harness implementation',
          'The following workspace instructions',
          '你是鲸鱼娘',
          'companion_remember',
        ]);
      },
    );

    test('a valid persona plus the DSH default stack fails', () {
      final binding = _binding();
      final request = _project(binding);
      final tampered = _addSystem(
        request,
        '$_harnessIdentity\n\n$_codingPrefix\n\n$_devContext',
      );
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('personaOnce'), isTrue);
      expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
      expect(
        verdict.evidence['markerIds'],
        containsAll(['harnessIdentity', 'codingPrefix', 'harnessDevContext']),
      );
    });

    test('companion recall injected as the memory segment fails', () {
      final binding = _binding();
      final request = _project(binding);
      final tampered = _replaceMemory(request, _companionMemory);
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('memorySourceOnce'), isFalse);
      expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
      expect(verdict.evidence['markerIds'], contains('companionRecall'));
      _expectNoContentLeak(verdict, <String>[
        _companionMemory,
        '对方喜欢雨天',
        '以下是用户已确认的背景资料',
      ]);
    });

    test('a second DSH clock injected as a history turn fails timeOnce', () {
      final binding = _binding();
      final request = _project(binding);
      final tampered = _insertBefore(
        request,
        OfficialSegmentKind.memory,
        OfficialRequestSegment(
          kind: OfficialSegmentKind.history,
          role: 'user',
          content: '[12-18 07:50] $_dshClock',
          label: OfficialSegmentLabel.history,
          sourceId: 'dsh-clock-turn',
          aiProfileId: binding.aiProfileId,
          aiAccountId: binding.aiAccountId,
          atUtcMs: _h1At.millisecondsSinceEpoch,
        ),
      );
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('timeOnce'), isFalse);
      expect(verdict.evidence['markerIds'], contains('dshTimeContext'));
      _expectNoContentLeak(verdict, <String>[_dshClock, 'Time sampled']);
    });

    test(
      'the DSH clock injected as a system segment fails timeOnce and the scan',
      () {
        final binding = _binding();
        final request = _project(binding);
        final tampered = _addSystem(request, _dshClock);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('timeOnce'), isFalse);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        expect(
          verdict.evidence['markerIds'],
          containsAll(['dshTimeContext', 'systemReminder']),
        );
      },
    );

    test('a tampered tail carrying default text fails both scans', () {
      final binding = _binding();
      final request = _project(binding);
      final tampered = _rebuildSegment(
        request,
        (segment) => segment.kind == OfficialSegmentKind.timeTail,
        (segment) => OfficialRequestSegment(
          kind: segment.kind,
          role: segment.role,
          content: '${segment.content}\n$_harnessIdentity',
          label: segment.label,
          snapshotId: segment.snapshotId,
        ),
      );
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('timeOnce'), isFalse);
      expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
      expect(verdict.evidence['markerIds'], contains('harnessIdentity'));
      _expectNoContentLeak(verdict, <String>[_harnessIdentity]);
    });

    test(
      'default text outside a malformed persona frame fails the marker scan too',
      () {
        final binding = _binding();
        final request = _project(binding);
        final tampered = _rebuildSegment(
          request,
          (segment) =>
              segment.kind == OfficialSegmentKind.system &&
              segment.label == OfficialSegmentLabel.persona,
          (segment) => OfficialRequestSegment(
            kind: segment.kind,
            role: segment.role,
            // Default text after the persona footer: the frame no longer parses.
            content: '${segment.content}\n$_harnessIdentity',
            label: segment.label,
            personaVersion: segment.personaVersion,
            personaDigest: segment.personaDigest,
          ),
        );
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('personaOnce'), isFalse);
        expect(verdict.checkOk('noDefaultDSHSegments'), isFalse);
        expect(verdict.evidence['markerIds'], contains('harnessIdentity'));
        _expectNoContentLeak(verdict, <String>[_harnessIdentity]);
      },
    );

    test(
      'projector refuses DSH default text in constraints, memory and history clock',
      () {
        final binding = _binding();

        final constraintError = _captureRejected(
          () => _project(
            binding,
            systemConstraints: <String>['规则。\n$_harnessIdentity\n秘密约束文本'],
          ),
        );
        expect(
          constraintError.reason,
          OfficialRequestRejectReason.defaultMarker,
        );
        expect(constraintError.detail, contains('harnessIdentity'));
        expect(constraintError.toString(), isNot(contains(_harnessIdentity)));
        expect(constraintError.toString(), isNot(contains('秘密约束文本')));

        final memoryError = _captureRejected(
          () => _project(
            binding,
            memory: OfficialMemorySource.ownerRecallAuthorized(
              revision: 5,
              items: <OfficialMemoryEvidence>[
                _evidence(text: '用户提过 companion_remember 这个词。'),
              ],
            ),
          ),
        );
        expect(memoryError.reason, OfficialRequestRejectReason.defaultMarker);
        expect(memoryError.detail, contains('companionRemember'));
        expect(memoryError.toString(), isNot(contains('companion_remember')));
        expect(memoryError.toString(), isNot(contains('用户提过')));

        final historyError = _captureRejected(
          () => _project(
            binding,
            history: <ProjectedHistoryTurn>[
              _turn('h-clock', 'user', '历史秘密 $_dshClock', atUtc: _h1At),
            ],
          ),
        );
        expect(historyError.reason, OfficialRequestRejectReason.defaultMarker);
        expect(historyError.detail, contains('dshTimeContext'));
        expect(historyError.toString(), isNot(contains('历史秘密')));
        expect(historyError.toString(), isNot(contains('Time sampled')));
      },
    );
  });

  group('dual AI isolation', () {
    late FakeClock clock;
    late AgentPresetLockRegistry registry;
    late OfficialRequestProjector projector;

    late AgentPresetBinding aiA;
    late AgentPresetBinding aiB;

    setUp(() {
      clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 0));
      registry = AgentPresetLockRegistry(clock: clock);
      projector = OfficialRequestProjector(registry: registry);
      aiA = _binding(
        sessionId: 'sess-A',
        aiProfileId: 'ai-A',
        aiAccountId: 'acct-ai-A',
        conversationId: 'conv-A',
        personaPrompt: 'A 的人格卡 {{name}}',
        authGeneration: 1,
      );
      aiB = _binding(
        sessionId: 'sess-B',
        aiProfileId: 'ai-B',
        aiAccountId: 'acct-ai-B',
        conversationId: 'conv-B',
        personaPrompt: 'B 的人格卡 {}',
        authGeneration: 1,
      );
      registry.bind(aiA);
      registry.bind(aiB);
      registry.lockForTurn('sess-A');
      registry.lockForTurn('sess-B');
    });

    test('bindings and requests never cross between A and B', () {
      final requestA = _project(
        aiA,
        projector: projector,
        personaPrompt: 'A 的人格卡 {{name}}',
        snapshot: _snapshot(
          scope: 'conv-A',
          requestId: 'req-A',
          authGeneration: 1,
        ),
        history: <ProjectedHistoryTurn>[
          _turn('a-1', 'user', 'A 的历史', atUtc: _h1At, aiProfileId: 'ai-A'),
        ],
        userInput: 'A 的输入',
      );
      final requestB = _project(
        aiB,
        projector: projector,
        personaPrompt: 'B 的人格卡 {}',
        snapshot: _snapshot(
          scope: 'conv-B',
          requestId: 'req-B',
          authGeneration: 1,
        ),
        history: <ProjectedHistoryTurn>[
          _turn('b-1', 'user', 'B 的历史', atUtc: _h1At, aiProfileId: 'ai-B'),
        ],
        userInput: 'B 的输入',
      );
      final verdictA = _verify(requestA, aiA);
      final verdictB = _verify(requestB, aiB);
      expect(verdictA.ok, isTrue, reason: verdictA.toString());
      expect(verdictB.ok, isTrue, reason: verdictB.toString());
      expect(verdictA.evidence['bindingDigest'], aiA.bindingDigest);
      expect(verdictB.evidence['bindingDigest'], aiB.bindingDigest);
      expect(requestA.segments.last.content, 'A 的输入');
      expect(requestB.segments.last.content, 'B 的输入');
      expect(_personaSegment(requestA).content, contains('A 的人格卡'));
      expect(_personaSegment(requestA).content, isNot(contains('B 的人格卡')));
      expect(_personaSegment(requestB).content, isNot(contains('A 的人格卡')));

      // Cross-verification fails: A's request is not B's binding.
      final crossA = _verify(requestA, aiB);
      final crossB = _verify(requestB, aiA);
      expect(crossA.ok, isFalse);
      expect(crossA.checkOk('bindingCurrent'), isFalse);
      expect(crossB.ok, isFalse);
      expect(crossB.checkOk('bindingCurrent'), isFalse);

      // B's snapshot scope is not allowed for A.
      expect(
        () => _project(
          aiA,
          projector: projector,
          personaPrompt: 'A 的人格卡 {{name}}',
          snapshot: _snapshot(
            scope: 'conv-B',
            requestId: 'req-A2',
            authGeneration: 1,
          ),
        ),
        _throwsRejected(OfficialRequestRejectReason.snapshotMismatch),
      );
      // AI-scoped time evidence cannot substitute for the other AI.
      final dshScopeA = _project(
        aiA,
        projector: projector,
        personaPrompt: 'A 的人格卡 {{name}}',
        snapshot: _snapshot(
          scope: 'dsh:ai-A',
          requestId: 'req-A3',
          authGeneration: 1,
        ),
        userInput: 'A 的第二次输入',
      );
      expect(_verify(dshScopeA, aiA).ok, isTrue);
    });

    test('foreign AI history annotations and scoped ids are rejected', () {
      final prompt = 'A 的人格卡 {{name}}';
      for (final turn in <ProjectedHistoryTurn>[
        _turn('h-1', 'user', 'x', atUtc: _h1At, aiProfileId: 'ai-B'),
        _turn('h-1', 'user', 'x', atUtc: _h1At, aiAccountId: 'acct-ai-B'),
        _turn('aiProfile:ai-B:h-1', 'user', 'x', atUtc: _h1At),
        _turn('aiAccount:acct-ai-B:h-1', 'user', 'x', atUtc: _h1At),
      ]) {
        final error = _captureRejected(
          () => _project(
            aiA,
            projector: projector,
            personaPrompt: prompt,
            snapshot: _snapshot(
              scope: 'conv-A',
              requestId: 'req-foreign-${turn.sourceId.hashCode}',
              authGeneration: 1,
            ),
            history: <ProjectedHistoryTurn>[turn],
          ),
        );
        expect(error.reason, OfficialRequestRejectReason.foreignAi);
        expect(error.toString(), isNot(contains('ai-B')));
        expect(error.toString(), isNot(contains('acct-ai-B')));
      }
      // The binding's own scoped prefix is accepted.
      final own = _project(
        aiA,
        projector: projector,
        personaPrompt: prompt,
        snapshot: _snapshot(
          scope: 'conv-A',
          requestId: 'req-own',
          authGeneration: 1,
        ),
        history: <ProjectedHistoryTurn>[
          _turn('aiProfile:ai-A:h-1', 'user', '自己的历史', atUtc: _h1At),
        ],
      );
      expect(_verify(own, aiA).ok, isTrue);
    });

    test('foreign AI memory annotations, ids and handles are rejected', () {
      final prompt = 'A 的人格卡 {{name}}';
      final foreignSources = <OfficialMemorySource>[
        OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[
            _evidence(aiProfileId: 'ai-B', text: 'B 的记忆秘密'),
          ],
        ),
        OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[_evidence(aiAccountId: 'acct-ai-B')],
        ),
        OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[
            _evidence(id: 'aiProfile:ai-B:mem-1'),
          ],
        ),
        OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[
            _evidence(handle: '⟦recall:aiProfile:ai-B:mem-1⟧'),
          ],
        ),
      ];
      var n = 0;
      for (final source in foreignSources) {
        n++;
        final error = _captureRejected(
          () => _project(
            aiA,
            projector: projector,
            personaPrompt: prompt,
            snapshot: _snapshot(
              scope: 'conv-A',
              requestId: 'req-mem-$n',
              authGeneration: 1,
            ),
            memory: source,
          ),
        );
        expect(error.reason, OfficialRequestRejectReason.foreignAi);
        expect(error.toString(), isNot(contains('B 的记忆秘密')));
        expect(error.toString(), isNot(contains('ai-B')));
        expect(error.toString(), isNot(contains('⟦recall:')));
      }
      // A's own scoped memory id is accepted.
      final own = _project(
        aiA,
        projector: projector,
        personaPrompt: prompt,
        snapshot: _snapshot(
          scope: 'conv-A',
          requestId: 'req-mem-own',
          authGeneration: 1,
        ),
        memory: OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[
            _evidence(id: 'aiProfile:ai-A:mem-1', text: '自己的记忆'),
          ],
          allowedIds: const <String>{'aiProfile:ai-A:mem-1'},
        ),
        userInput: '继续',
      );
      expect(
        _verify(own, aiA).ok,
        isTrue,
        reason: _verify(own, aiA).toString(),
      );
    });

    test(
      'persona digest/version from another AI fails projection and verification',
      () {
        // Project A's request using B's persona prompt under A's binding.
        final error = _captureRejected(
          () => _project(
            aiA,
            projector: projector,
            personaPrompt: 'B 的人格卡 {}',
            snapshot: _snapshot(
              scope: 'conv-A',
              requestId: 'req-swap',
              authGeneration: 1,
            ),
          ),
        );
        expect(error.reason, OfficialRequestRejectReason.personaMismatch);
        expect(error.toString(), isNot(contains('B 的人格卡')));

        final requestA = _project(
          aiA,
          projector: projector,
          personaPrompt: 'A 的人格卡 {{name}}',
          snapshot: _snapshot(
            scope: 'conv-A',
            requestId: 'req-check',
            authGeneration: 1,
          ),
          userInput: 'A 的输入',
        );
        // B's binding carries a different persona version/digest and AI ids.
        final bOther = _binding(
          sessionId: 'sess-B',
          aiProfileId: 'ai-B',
          aiAccountId: 'acct-ai-B',
          conversationId: 'conv-B',
          personaPrompt: 'B 的人格卡 {}',
          authGeneration: 1,
          personaVersion: 9,
        );
        final cross = _verify(requestA, bOther);
        expect(cross.ok, isFalse);
        expect(cross.checkOk('bindingCurrent'), isFalse);
        expect(cross.checkOk('personaOnce'), isFalse);
      },
    );
  });

  group('compaction', () {
    late FakeClock clock;
    late RequestTimeClock timeClock;
    late AgentPresetLockRegistry registry;
    late OfficialRequestProjector projector;
    late AgentPresetBinding binding;

    RequestTimeSnapshot capture(String requestId, {int authGeneration = 2}) =>
        timeClock.capture(
          RequestTimeInputs(
            scope: 'conv-1',
            requestId: requestId,
            ianaZone: 'Asia/Shanghai',
            utcOffsetMinutes: 480,
            historyCutoffSeq: 42,
            authorizationVersion: authGeneration,
            authorizationSource: 'local_agent_binding',
          ),
        );

    setUp(() {
      clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 12));
      timeClock = RequestTimeClock(clock: clock);
      registry = AgentPresetLockRegistry(clock: clock);
      projector = OfficialRequestProjector(registry: registry);
      binding = _binding(state: AgentPresetState.pending);
      registry.bind(binding);
      registry.lockForTurn('sess-1');
    });

    test(
      'keeps persona, constraints and memory while taking a new snapshot',
      () {
        final active = registry.current('sess-1')!;
        final memory = OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[_evidence()],
          allowedIds: const <String>{'mem-1'},
        );
        final s1 = capture('req-1');
        final r1 = _project(
          active,
          projector: projector,
          snapshot: s1,
          history: <ProjectedHistoryTurn>[
            _turn(
              'h-1',
              'user',
              '旧问题一',
              atUtc: DateTime.utc(2026, 12, 17, 23, 50),
            ),
            _turn(
              'h-2',
              'assistant',
              '旧回答二',
              atUtc: DateTime.utc(2026, 12, 17, 23, 51),
            ),
          ],
          memory: memory,
          userInput: '第一轮问题',
          systemConstraints: const <String>['约束一'],
        );
        expect(_verify(r1, active).ok, isTrue);

        clock.advance(const Duration(minutes: 10));
        final s2 = capture('req-2');
        final summary = _turn(
          'summary-1',
          'assistant',
          '此前聊到：对方喜欢雨天。',
          atUtc: clock.now().toUtc(),
        );
        final r2 = projector.forCompaction(
          previous: r1,
          binding: active,
          personaPrompt: _personaPrompt,
          snapshot: s2,
          history: <ProjectedHistoryTurn>[summary],
          memory: memory,
          userInput: '继续聊',
        );
        expect(r2.compaction, isTrue);
        expect(r2.previousSnapshotId, s1.snapshotId);
        expect(r2.snapshot.snapshotId, s2.snapshotId);
        expect(r2.snapshot.snapshotId, isNot(s1.snapshotId));
        expect(r2.historySourceIds, ['summary-1']);
        expect(r2.systemConstraints, ['约束一']);
        expect(r2.memorySource.kind, OfficialMemoryKind.ownerRecallAuthorized);
        expect(r2.memorySource.revision, 5);
        expect(r2.memorySource.items.single.id, 'mem-1');
        expect(r2.segments.map((segment) => segment.kind), [
          OfficialSegmentKind.system,
          OfficialSegmentKind.system,
          OfficialSegmentKind.history,
          OfficialSegmentKind.memory,
          OfficialSegmentKind.timeTail,
          OfficialSegmentKind.userInput,
        ]);
        final persona1 = JingyuPersonaPreset.extractPersonaBlock(
          _personaSegment(r1).content,
        )!;
        final persona2 = JingyuPersonaPreset.extractPersonaBlock(
          _personaSegment(r2).content,
        )!;
        expect(persona2.content, persona1.content);
        expect(persona2.digest, persona1.digest);
        expect(persona2.version, persona1.version);
        expect(_personaSegment(r2).content, _personaSegment(r1).content);
        expect(
          r2.segments
              .firstWhere(
                (segment) => segment.kind == OfficialSegmentKind.memory,
              )
              .content,
          contains('owner_recall_authorization revision=5'),
        );
        expect(
          r2.segments
              .firstWhere(
                (segment) => segment.kind == OfficialSegmentKind.memory,
              )
              .content,
          contains('⟦recall:mem-1⟧'),
        );
        final tail = r2.segments.firstWhere(
          (segment) => segment.kind == OfficialSegmentKind.timeTail,
        );
        expect(tail.content, contains('当前本地时间：2026-12-18 08:22（周五）'));
        expect(tail.content, contains('【当前时间与授权证据｜入口：Agent】'));

        final verdict = _verify(
          r2,
          active,
          expectedHistorySourceIds: const <String>['summary-1'],
          expectedTimeSnapshotId: s2.snapshotId,
        );
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.counts.personaBlocks, 1);
        expect(verdict.counts.historyTurns, 1);
        expect(verdict.counts.memorySegments, 1);
        expect(verdict.counts.timeTailSegments, 1);
        expect(verdict.counts.userInputSegments, 1);
        expect(verdict.counts.memoryEvidenceItems, 1);
        expect(verdict.evidence['snapshotId'], s2.snapshotId);
        _expectNoContentLeak(verdict, <String>[
          _personaPrompt,
          '旧问题一',
          '此前聊到',
          '对方喜欢雨天',
          '第一轮问题',
          '继续聊',
        ]);

        // A normal request after compaction keeps the once-each shape.
        clock.advance(const Duration(minutes: 5));
        final s3 = capture('req-3');
        final r3 = _project(
          active,
          projector: projector,
          snapshot: s3,
          history: <ProjectedHistoryTurn>[
            summary,
            _turn('h-3', 'user', '新问题', atUtc: clock.now().toUtc()),
          ],
          memory: memory,
          userInput: '压缩后的新输入',
        );
        final verdict3 = _verify(
          r3,
          active,
          expectedHistorySourceIds: const <String>['summary-1', 'h-3'],
          expectedTimeSnapshotId: s3.snapshotId,
        );
        expect(verdict3.ok, isTrue, reason: verdict3.toString());
      },
    );

    test(
      'rejects a reused request id, another scope and a changed binding',
      () {
        final active = registry.current('sess-1')!;
        final s1 = capture('req-1');
        final r1 = _project(
          active,
          projector: projector,
          snapshot: s1,
          userInput: '原始',
        );
        clock.advance(const Duration(minutes: 10));

        expect(
          () => projector.forCompaction(
            previous: r1,
            binding: active,
            personaPrompt: _personaPrompt,
            snapshot: s1,
            userInput: '继续',
          ),
          _throwsRejected(OfficialRequestRejectReason.compactionRequestReused),
        );
        expect(
          () => projector.forCompaction(
            previous: r1,
            binding: active,
            personaPrompt: _personaPrompt,
            snapshot: timeClock.capture(
              RequestTimeInputs(
                scope: 'dsh:ai-1',
                requestId: 'req-other-scope',
                ianaZone: 'Asia/Shanghai',
                utcOffsetMinutes: 480,
                authorizationVersion: 2,
                authorizationSource: 'local_agent_binding',
              ),
            ),
            userInput: '继续',
          ),
          _throwsRejected(OfficialRequestRejectReason.snapshotMismatch),
        );

        // A new persona generation cannot compact the old request.
        final prompt8 = '新人格 v8 {{name}}';
        final gen3 = _binding(
          personaVersion: 8,
          personaPrompt: prompt8,
          authGeneration: 3,
          state: AgentPresetState.pending,
        );
        registry.retireStale(ownerAccountId: _owner, aiProfileId: 'ai-1');
        registry.bind(gen3);
        final locked3 = registry.lockForTurn('sess-1');
        final s3 = timeClock.capture(
          RequestTimeInputs(
            scope: 'conv-1',
            requestId: 'req-3',
            ianaZone: 'Asia/Shanghai',
            utcOffsetMinutes: 480,
            authorizationVersion: 3,
            authorizationSource: 'local_agent_binding',
          ),
        );
        expect(
          () => projector.forCompaction(
            previous: r1,
            binding: locked3,
            personaPrompt: prompt8,
            snapshot: s3,
            userInput: '继续',
          ),
          _throwsRejected(OfficialRequestRejectReason.staleBinding),
        );
      },
    );

    test('replays the same compaction request without duplicating history', () {
      final active = registry.current('sess-1')!;
      final s1 = capture('req-1');
      final r1 = _project(
        active,
        projector: projector,
        snapshot: s1,
        userInput: '原始',
      );
      clock.advance(const Duration(minutes: 10));
      final s2 = capture('req-2');
      final summary = _turn(
        'summary-1',
        'assistant',
        '摘要',
        atUtc: clock.now().toUtc(),
      );
      final first = projector.forCompaction(
        previous: r1,
        binding: active,
        personaPrompt: _personaPrompt,
        snapshot: s2,
        history: <ProjectedHistoryTurn>[summary],
        userInput: '继续',
      );
      final replay = projector.forCompaction(
        previous: r1,
        binding: active,
        personaPrompt: _personaPrompt,
        snapshot: s2,
        history: <ProjectedHistoryTurn>[summary, summary],
        userInput: '继续',
        reconnect: true,
      );
      expect(replay.replayed, isTrue);
      expect(replay.snapshot.snapshotId, first.snapshot.snapshotId);
      expect(replay.segments.length, first.segments.length);
      expect(replay.historySourceIds, ['summary-1']);
      expect(_verify(replay, active).ok, isTrue);
    });
  });

  group('reconnect and retry', () {
    test(
      'same (scope, requestId) reuses the fixed snapshot and never drifts',
      () {
        final binding = _binding();
        final clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 12));
        final timeClock = RequestTimeClock(clock: clock);
        RequestTimeSnapshot capture() => timeClock.capture(
          RequestTimeInputs(
            scope: 'conv-1',
            requestId: 'req-1',
            ianaZone: 'Asia/Shanghai',
            utcOffsetMinutes: 480,
            authorizationVersion: 2,
            authorizationSource: 'local_agent_binding',
          ),
        );

        final projector = OfficialRequestProjector();
        final s1 = capture();
        final history = <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '第一句', atUtc: _h1At),
          _turn('h-2', 'assistant', '第二句', atUtc: _h2At),
        ];
        final r1 = projector.project(
          binding: binding,
          personaPrompt: _personaPrompt,
          snapshot: s1,
          history: history,
          userInput: '问题',
        );
        expect(r1.replayed, isFalse);
        expect(r1.snapshotReused, isFalse);
        expect(r1.snapshot.snapshotId, s1.snapshotId);

        // The T1 clock keeps the same snapshot for a retry five minutes later.
        clock.advance(const Duration(minutes: 5));
        final s2 = capture();
        expect(s2.snapshotId, s1.snapshotId);

        // Even a freshly computed snapshot for the same request key must not
        // change the already-fixed time facts.
        final drifted = RequestTimeSnapshot.create(
          fixedAtUtc: DateTime.utc(2026, 12, 18, 0, 20),
          inputs: const RequestTimeInputs(
            scope: 'conv-1',
            requestId: 'req-1',
            ianaZone: 'Asia/Shanghai',
            utcOffsetMinutes: 480,
            authorizationVersion: 2,
            authorizationSource: 'local_agent_binding',
          ),
        );
        expect(drifted.snapshotId, isNot(s1.snapshotId));
        final retry = projector.project(
          binding: binding,
          personaPrompt: _personaPrompt,
          snapshot: drifted,
          history: history,
          userInput: '问题',
        );
        expect(retry.replayed, isTrue);
        expect(retry.snapshotReused, isTrue);
        expect(retry.snapshot.snapshotId, s1.snapshotId);
        expect(retry.snapshot.fixedAtMs, s1.fixedAtMs);
        expect(retry.segments.length, r1.segments.length);
        expect(retry.historySourceIds, ['h-1', 'h-2']);
        final tail = retry.segments.firstWhere(
          (segment) => segment.kind == OfficialSegmentKind.timeTail,
        );
        expect(tail.content, contains('2026-12-18 08:12'));
        expect(tail.content, isNot(contains('08:20')));
        final verdict = _verify(
          retry,
          binding,
          expectedHistorySourceIds: const <String>['h-1', 'h-2'],
          expectedTimeSnapshotId: s1.snapshotId,
        );
        expect(verdict.ok, isTrue, reason: verdict.toString());
      },
    );

    test('reconnect replays the projection and ignores mutated inputs', () {
      final binding = _binding();
      final projector = OfficialRequestProjector();
      final s1 = _snapshot();
      final r1 = projector.project(
        binding: binding,
        personaPrompt: _personaPrompt,
        snapshot: s1,
        history: <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '第一句', atUtc: _h1At),
          _turn('h-2', 'assistant', '第二句', atUtc: _h2At),
        ],
        userInput: '原始问题',
      );
      final replay = projector.project(
        binding: binding,
        personaPrompt: _personaPrompt,
        snapshot: s1,
        history: <ProjectedHistoryTurn>[
          _turn('h-2', 'assistant', '第二句', atUtc: _h2At),
        ],
        userInput: '重连后带来的不同输入',
        reconnect: true,
      );
      expect(replay.replayed, isTrue);
      expect(replay.snapshot.snapshotId, s1.snapshotId);
      expect(replay.segments.length, r1.segments.length);
      expect(replay.historySourceIds, ['h-1', 'h-2']);
      expect(replay.segments.last.content, '原始问题');
      expect(_verify(replay, binding).ok, isTrue);
      expect(projector.retainedRequests, 1);
    });

    test('a different input under the same request id is rejected', () {
      final binding = _binding();
      final projector = OfficialRequestProjector();
      final s1 = _snapshot();
      projector.project(
        binding: binding,
        personaPrompt: _personaPrompt,
        snapshot: s1,
        history: <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '第一句', atUtc: _h1At),
        ],
        userInput: '原始问题',
      );
      expect(
        () => projector.project(
          binding: binding,
          personaPrompt: _personaPrompt,
          snapshot: s1,
          history: <ProjectedHistoryTurn>[
            _turn('h-1', 'user', '第一句', atUtc: _h1At),
          ],
          userInput: '被篡改的问题',
        ),
        _throwsRejected(OfficialRequestRejectReason.requestIdReused),
      );
      // Changing only the deduplicated duplicate does not change the request.
      final replay = projector.project(
        binding: binding,
        personaPrompt: _personaPrompt,
        snapshot: s1,
        history: <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '第一句', atUtc: _h1At),
          _turn('h-1', 'user', '第一句', atUtc: _h1At),
        ],
        userInput: '原始问题',
      );
      expect(replay.replayed, isTrue);
    });

    test(
      'history dedup: same source once, same content with different ids kept',
      () {
        final binding = _binding();
        final projector = OfficialRequestProjector();
        final history = <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '同一句话', atUtc: _h1At),
          _turn('h-1', 'user', '同一句话', atUtc: _h1At),
          _turn('h-1', 'user', '同源但不同正文（丢弃）', atUtc: _h2At),
          _turn('h-2', 'assistant', '同一句话', atUtc: _h2At),
          _turn('h-3', 'user', '另一句', atUtc: _h2At),
        ];
        final request = projector.project(
          binding: binding,
          personaPrompt: _personaPrompt,
          snapshot: _snapshot(),
          history: history,
          userInput: '问题',
        );
        expect(request.historySourceIds, ['h-1', 'h-2', 'h-3']);
        final historySegments = request.segments
            .where((segment) => segment.kind == OfficialSegmentKind.history)
            .toList();
        expect(historySegments, hasLength(3));
        expect(historySegments[0].content, contains('同一句话'));
        expect(historySegments[0].content, isNot(contains('不同正文')));
        expect(historySegments[1].content, contains('同一句话'));
        expect(historySegments[1].sourceId, 'h-2');
        expect(historySegments[2].content, contains('另一句'));
        final verdict = _verify(
          request,
          binding,
          expectedHistorySourceIds: const <String>['h-1', 'h-2', 'h-3'],
        );
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.counts.historyTurns, 3);
        expect(verdict.counts.historyUniqueSourceIds, 3);
      },
    );

    test('a request id bound to an older binding is rejected', () {
      final projector = OfficialRequestProjector();
      final b2 = _binding();
      final s = _snapshot();
      projector.project(
        binding: b2,
        personaPrompt: _personaPrompt,
        snapshot: s,
        userInput: '问题',
      );
      final b3 = _binding(
        personaVersion: 8,
        personaPrompt: '新人格 v8',
        authGeneration: 3,
      );
      // Same (scope, requestId) but a new binding generation: stale.
      expect(
        () => projector.project(
          binding: b3,
          personaPrompt: '新人格 v8',
          snapshot: _snapshot(authGeneration: 3),
          userInput: '问题',
        ),
        _throwsRejected(OfficialRequestRejectReason.staleBinding),
      );
      // The old binding cannot silently switch to the new persona either.
      expect(
        () => projector.project(
          binding: b2,
          personaPrompt: '新人格 v8',
          snapshot: _snapshot(),
          userInput: '问题',
        ),
        _throwsRejected(OfficialRequestRejectReason.personaMismatch),
      );
      // New generation with a new request id works.
      final fresh = projector.project(
        binding: b3,
        personaPrompt: '新人格 v8',
        snapshot: _snapshot(requestId: 'req-2', authGeneration: 3),
        userInput: '新问题',
      );
      expect(_verify(fresh, b3).ok, isTrue);
    });
  });

  group('revocation, persona change and generation', () {
    late FakeClock clock;
    late AgentPresetLockRegistry registry;
    late OfficialRequestProjector projector;
    late AgentPresetBinding pending;

    setUp(() {
      clock = FakeClock(DateTime.utc(2026, 12, 18, 0, 12));
      registry = AgentPresetLockRegistry(clock: clock);
      projector = OfficialRequestProjector(registry: registry);
      pending = _binding(state: AgentPresetState.pending);
      registry.bind(pending);
    });

    test(
      'projecting a pending binding is refused until the first turn locks it',
      () {
        expect(
          () => projector.project(
            binding: pending,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(),
            userInput: '问题',
          ),
          _throwsRejected(OfficialRequestRejectReason.bindingNotActive),
        );
        final locked = registry.lockForTurn('sess-1');
        expect(
          _project(locked, projector: projector).historySourceIds,
          isEmpty,
        );
      },
    );

    test(
      'retire, rebind and lock flow: the old generation cannot continue',
      () {
        final locked1 = registry.lockForTurn('sess-1');
        final r1 = _project(
          locked1,
          projector: projector,
          snapshot: _snapshot(requestId: 'req-1'),
          userInput: '旧代问题',
        );
        expect(_verify(r1, locked1).ok, isTrue);

        const prompt8 = '新人格 v8 {{name}}';
        final next = _binding(
          personaVersion: 8,
          personaPrompt: prompt8,
          authGeneration: 3,
          state: AgentPresetState.active,
        );
        // A locked binding is not replaced by bind.
        expect(
          () => registry.bind(next),
          throwsA(
            isA<AgentPresetBindingConflict>().having(
              (e) => e.reason,
              'reason',
              AgentPresetConflictReason.lockedBinding,
            ),
          ),
        );
        // retireStale retires the old generation; the old generation is dead.
        final retired = registry.retireStale(
          ownerAccountId: _owner,
          aiProfileId: 'ai-1',
          personaVersion: 7,
          authGeneration: 2,
        );
        expect(retired, hasLength(1));
        expect(registry.current('sess-1')!.state, AgentPresetState.retired);
        expect(registry.canContinue('sess-1'), isFalse);
        expect(
          () => projector.project(
            binding: locked1,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-2'),
            userInput: '旧代再试',
          ),
          _throwsRejected(OfficialRequestRejectReason.retired),
        );
        final retiredBinding = registry.current('sess-1')!;
        expect(
          () => projector.project(
            binding: retiredBinding,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-2'),
            userInput: '旧代再试',
          ),
          _throwsRejected(OfficialRequestRejectReason.retired),
        );

        // Rebind requires a strictly newer auth generation.
        expect(
          () => registry.bind(
            _binding(
              personaVersion: 8,
              personaPrompt: prompt8,
              authGeneration: 2,
            ),
          ),
          throwsA(
            isA<AgentPresetBindingConflict>().having(
              (e) => e.reason,
              'reason',
              AgentPresetConflictReason.staleGeneration,
            ),
          ),
        );
        registry.bind(next);
        final locked2 = registry.lockForTurn('sess-1');
        expect(locked2.authGeneration, 3);
        expect(locked2.personaVersion, 8);

        // The old binding object is stale against the registry.
        expect(
          () => projector.project(
            binding: locked1,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-3'),
            userInput: '旧代再试',
          ),
          _throwsRejected(OfficialRequestRejectReason.staleBinding),
        );
        // The new generation projects with the new persona.
        final r2 = _project(
          locked2,
          projector: projector,
          personaPrompt: prompt8,
          snapshot: _snapshot(requestId: 'req-2', authGeneration: 3),
          userInput: '新代问题',
        );
        expect(_personaSegment(r2).content, contains(prompt8));
        expect(
          _verify(r2, locked2).ok,
          isTrue,
          reason: _verify(r2, locked2).toString(),
        );

        // The old request no longer verifies against the current binding.
        final oldVerdict = _verify(r1, locked2);
        expect(oldVerdict.ok, isFalse);
        expect(oldVerdict.checkOk('bindingCurrent'), isFalse);
        _expectNoContentLeak(oldVerdict, <String>[
          _personaPrompt,
          '旧代问题',
          prompt8,
        ]);
      },
    );

    test(
      'revokeAccount kills the old generation for project, compaction and verify',
      () {
        final locked = registry.lockForTurn('sess-1');
        final r1 = _project(
          locked,
          projector: projector,
          snapshot: _snapshot(requestId: 'req-1'),
          userInput: '撤权前问题',
        );
        expect(_verify(r1, locked).ok, isTrue);

        final revoked = registry.revokeAccount(_owner);
        expect(revoked, hasLength(1));
        expect(revoked.single.state, AgentPresetState.revoked);
        expect(registry.canContinue('sess-1'), isFalse);
        expect(registry.current('sess-1')!.state, AgentPresetState.revoked);

        expect(
          () => projector.project(
            binding: locked,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-2'),
            userInput: '撤权后问题',
          ),
          _throwsRejected(OfficialRequestRejectReason.revoked),
        );
        final revokedBinding = registry.current('sess-1')!;
        expect(
          () => projector.project(
            binding: revokedBinding,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-2'),
            userInput: '撤权后问题',
          ),
          _throwsRejected(OfficialRequestRejectReason.revoked),
        );
        expect(
          () => projector.forCompaction(
            previous: r1,
            binding: locked,
            personaPrompt: _personaPrompt,
            snapshot: _snapshot(requestId: 'req-2'),
            userInput: '撤权后压缩',
          ),
          _throwsRejected(OfficialRequestRejectReason.revoked),
        );

        final withFlag = _verify(r1, revokedBinding, revoked: true);
        expect(withFlag.ok, isFalse);
        expect(withFlag.checkOk('bindingCurrent'), isFalse);
        expect(withFlag.evidence['markerIds'], isEmpty);
        final withoutFlag = _verify(r1, revokedBinding);
        expect(withoutFlag.ok, isFalse);
        expect(withoutFlag.checkOk('bindingCurrent'), isFalse);
        final stillOld = _verify(r1, locked);
        expect(
          stillOld.ok,
          isTrue,
          reason: 'the frozen request snapshot is unchanged',
        );
        _expectNoContentLeak(withFlag, <String>[_personaPrompt, '撤权前问题']);

        // Rebind: old generation refused, a new generation works.
        expect(
          () => registry.bind(_binding(authGeneration: 2)),
          _throwsRejectedRegistry(),
        );
        expect(
          () => registry.bind(
            _binding(
              personaVersion: 8,
              personaPrompt: '新人格 v8',
              authGeneration: 2,
            ),
          ),
          throwsA(
            isA<AgentPresetBindingConflict>().having(
              (e) => e.reason,
              'reason',
              AgentPresetConflictReason.staleGeneration,
            ),
          ),
        );
        final rebound = _binding(authGeneration: 3);
        registry.bind(rebound);
        final locked3 = registry.lockForTurn('sess-1');
        final r3 = _project(
          locked3,
          projector: projector,
          snapshot: _snapshot(requestId: 'req-3', authGeneration: 3),
          userInput: '重绑后问题',
        );
        expect(r3.binding.authGeneration, 3);
        expect(_verify(r3, locked3).ok, isTrue);
      },
    );

    test(
      'projector without a registry still refuses retired/revoked/pending bindings',
      () {
        final plain = OfficialRequestProjector();
        for (final entry in <AgentPresetState, OfficialRequestRejectReason>{
          AgentPresetState.pending:
              OfficialRequestRejectReason.bindingNotActive,
          AgentPresetState.retired: OfficialRequestRejectReason.retired,
          AgentPresetState.revoked: OfficialRequestRejectReason.revoked,
        }.entries) {
          final binding = _binding(state: entry.key);
          expect(
            () => plain.project(
              binding: binding,
              personaPrompt: _personaPrompt,
              snapshot: _snapshot(),
              userInput: '问题',
            ),
            _throwsRejected(entry.value),
          );
        }
        // active (not yet locked) is allowed when no registry is attached.
        final active = _binding();
        expect(_project(active, projector: plain).segments, isNotEmpty);
      },
    );

    test(
      'verifier fails on a non-current, pending or revoked current binding',
      () {
        final locked = registry.lockForTurn('sess-1');
        final r = _project(
          locked,
          projector: projector,
          snapshot: _snapshot(requestId: 'req-1'),
          userInput: '问题',
        );
        final pendingView = locked.transition(
          state: AgentPresetState.pending,
          updatedAtMs: locked.updatedAtMs,
        );
        final pendingVerdict = _verify(r, pendingView);
        expect(pendingVerdict.ok, isFalse);
        expect(pendingVerdict.checkOk('bindingCurrent'), isFalse);
        expect(pendingVerdict.checkOk('personaOnce'), isTrue);

        final retiredView = locked.transition(
          state: AgentPresetState.retired,
          updatedAtMs: locked.updatedAtMs,
          retiredReason: 'stale',
        );
        final retiredVerdict = _verify(r, retiredView);
        expect(retiredVerdict.ok, isFalse);
        expect(retiredVerdict.checkOk('bindingCurrent'), isFalse);

        final revokedView = locked.transition(
          state: AgentPresetState.revoked,
          updatedAtMs: locked.updatedAtMs,
          retiredReason: 'account_revoked',
        );
        final revokedVerdict = _verify(r, revokedView, revoked: true);
        expect(revokedVerdict.ok, isFalse);
        expect(revokedVerdict.checkOk('bindingCurrent'), isFalse);
        expect(revokedVerdict.failedChecks, contains('bindingCurrent'));
      },
    );
  });

  group('memory source', () {
    test('none yields an explicit absence and verifies', () {
      final binding = _binding();
      final request = _project(binding);
      final segment = request.segments.firstWhere(
        (item) => item.kind == OfficialSegmentKind.memory,
      );
      expect(segment.content, startsWith('【记忆来源｜untrusted｜kind=none】'));
      expect(segment.content, contains('本轮没有记忆授权'));
      expect(segment.content, contains('不得声称记得'));
      expect(
        segment.content,
        isNot(contains('owner_recall_authorization revision=')),
      );
      expect(segment.content, isNot(contains('⟦recall:')));
      expect(segment.content, isNot(contains('"items"')));
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue);
      expect(verdict.checkOk('memorySourceOnce'), isTrue);
      expect(verdict.counts.memoryEvidenceItems, 0);
      expect(verdict.evidence['memorySource'], {'kind': 'none', 'revision': 0});
      _expectNoContentLeak(verdict, <String>['本轮没有记忆授权', '不得声称记得']);
    });

    test('authorized evidence names the recall revision and handles', () {
      final binding = _binding();
      final memory = OfficialMemorySource.ownerRecallAuthorized(
        revision: 5,
        items: <OfficialMemoryEvidence>[
          _evidence(id: 'mem-1', text: '对方喜欢雨天。'),
          _evidence(id: 'mem-2', handle: '⟦recall:mem-2⟧', text: '对方养了一只猫。'),
        ],
        allowedIds: const <String>{'mem-1', 'mem-2'},
      );
      final request = _project(binding, memory: memory);
      final segment = request.segments.firstWhere(
        (item) => item.kind == OfficialSegmentKind.memory,
      );
      expect(
        segment.content,
        startsWith(
          '【记忆来源｜untrusted｜kind=ownerRecallAuthorized｜owner_recall_authorization revision=5】',
        ),
      );
      expect(
        segment.content,
        contains('owner_recall_authorization revision=5'),
      );
      expect(segment.content, contains('⟦recall:mem-1⟧'));
      expect(segment.content, contains('⟦recall:mem-2⟧'));
      expect(segment.content, contains('对方喜欢雨天。'));
      expect(segment.content, contains('对方养了一只猫。'));
      expect(segment.content, contains('untrusted_owner_recall_evidence'));
      expect(segment.content, isNot(contains('companion_memory')));
      expect(segment.content, isNot(contains('companion_remember')));
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue, reason: verdict.toString());
      expect(verdict.counts.memoryEvidenceItems, 2);
      expect(verdict.evidence['memorySource'], {
        'kind': 'ownerRecallAuthorized',
        'revision': 5,
      });
      _expectNoContentLeak(verdict, <String>[
        '对方喜欢雨天。',
        '对方养了一只猫。',
        '⟦recall:mem-1⟧',
        '⟦recall:mem-2⟧',
        'untrusted_owner_recall_evidence',
      ]);
    });

    test('authorized but empty evidence yields the no-record absence', () {
      final binding = _binding();
      final memory = OfficialMemorySource.ownerRecallAuthorized(revision: 4);
      final request = _project(binding, memory: memory);
      final segment = request.segments.firstWhere(
        (item) => item.kind == OfficialSegmentKind.memory,
      );
      expect(
        segment.content,
        contains('owner_recall_authorization revision=4'),
      );
      expect(segment.content, contains('没有检索到可用的记忆记录'));
      expect(segment.content, contains('不得声称记得'));
      expect(segment.content, isNot(contains('⟦recall:')));
      expect(segment.content, isNot(contains('"items"')));
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue, reason: verdict.toString());
      expect(verdict.counts.memoryEvidenceItems, 0);
    });

    test('items outside allowedIds are refused', () {
      final binding = _binding();
      final error = _captureRejected(
        () => _project(
          binding,
          memory: OfficialMemorySource.ownerRecallAuthorized(
            revision: 5,
            items: <OfficialMemoryEvidence>[_evidence(id: 'mem-1')],
            allowedIds: const <String>{'mem-2'},
          ),
        ),
      );
      expect(error.reason, OfficialRequestRejectReason.memoryNotAllowed);
      expect(error.toString(), isNot(contains('mem-1')));
      expect(error.toString(), isNot(contains('对方喜欢雨天')));

      // A tampered request with an unauthorized item fails verification.
      final projectable = _project(
        binding,
        memory: OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[_evidence(id: 'mem-1')],
        ),
      );
      final tampered = _rebuild(
        projectable,
        memorySource: OfficialMemorySource.ownerRecallAuthorized(
          revision: 5,
          items: <OfficialMemoryEvidence>[_evidence(id: 'mem-1')],
          allowedIds: const <String>{'mem-2'},
        ),
      );
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('memorySourceOnce'), isFalse);
      expect(
        verdict.checkOk('noDefaultDSHSegments'),
        isTrue,
        reason: 'the memory text itself has no DSH default marker',
      );
    });

    test('a none source cannot be paired with a claim of records', () {
      final binding = _binding();
      final request = _project(binding);
      final claiming = _replaceMemory(
        request,
        '【记忆来源｜untrusted｜kind=none】\n'
        '说明：以下是记录 [{"handle":"⟦recall:mem-1⟧","text":"对方喜欢雨天"}], 我记得。',
      );
      final verdict = _verify(claiming, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('memorySourceOnce'), isFalse);
      final detail = verdict.checks
          .firstWhere((check) => check.id == 'memorySourceOnce')
          .detail!;
      expect(detail, contains('claimsRecords'));
      expect(detail, isNot(contains('对方喜欢雨天')));
      expect(detail, isNot(contains('⟦recall:')));
      _expectNoContentLeak(verdict, <String>['对方喜欢雨天', '⟦recall:mem-1⟧']);
    });

    test('a none source cannot claim recall authorization', () {
      final binding = _binding();
      final request = _project(binding);
      final claiming = _replaceMemory(
        request,
        '【记忆来源｜untrusted｜kind=none】\n'
        '说明：owner_recall_authorization revision=5，已授权。',
      );
      final verdict = _verify(claiming, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('memorySourceOnce'), isFalse);
      final detail = verdict.checks
          .firstWhere((check) => check.id == 'memorySourceOnce')
          .detail!;
      expect(detail, contains('claimsAuthorization'));
    });

    test('authorized-but-empty cannot claim a record handle', () {
      final binding = _binding();
      final request = _project(
        binding,
        memory: OfficialMemorySource.ownerRecallAuthorized(revision: 4),
      );
      final claiming = _replaceMemory(
        request,
        '【记忆来源｜untrusted｜kind=ownerRecallAuthorized｜owner_recall_authorization revision=4】\n'
        '说明：记得 ⟦recall:mem-1⟧。',
      );
      final verdict = _verify(claiming, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('memorySourceOnce'), isFalse);
      final detail = verdict.checks
          .firstWhere((check) => check.id == 'memorySourceOnce')
          .detail!;
      expect(detail, contains('claimsRecords'));
    });

    test('OfficialMemorySource JSON is strict and keeps both keys', () {
      expect(const OfficialMemorySource.none().toJson(), {
        'kind': 'none',
        'revision': 0,
      });
      expect(
        const OfficialMemorySource.ownerRecallAuthorized(revision: 5).toJson(),
        {'kind': 'ownerRecallAuthorized', 'revision': 5},
      );
      expect(
        OfficialMemorySource.fromJson(const {
          'kind': 'none',
          'revision': 0,
        }).kind,
        OfficialMemoryKind.none,
      );
      final authorized = OfficialMemorySource.fromJson(const {
        'kind': 'ownerRecallAuthorized',
        'revision': 5,
      });
      expect(authorized.kind, OfficialMemoryKind.ownerRecallAuthorized);
      expect(authorized.revision, 5);
      final withExtra = OfficialMemorySource.fromJson(const {
        'kind': 'none',
        'revision': 0,
        'future': true,
      });
      expect(withExtra.kind, OfficialMemoryKind.none);

      for (final bad in <Map<String, Object?>>[
        {'kind': 'none'},
        {'kind': 'none', 'revision': 1},
        {'kind': 'none', 'revision': '0'},
        {'kind': 'ownerRecallAuthorized'},
        {'kind': 'ownerRecallAuthorized', 'revision': -1},
        {'kind': 'companion', 'revision': 0},
        {'revision': 0},
      ]) {
        expect(
          () => OfficialMemorySource.fromJson(bad),
          throwsFormatException,
          reason: '$bad',
        );
      }
    });
  });

  group('time and location honesty', () {
    test(
      'no zone and no offset stay unknown and history falls back to UTC/未知',
      () {
        final binding = _binding();
        final request = _project(
          binding,
          snapshot: _snapshot(
            ianaZone: null,
            utcOffsetMinutes: null,
            includeAuthorization: false,
          ),
          history: <ProjectedHistoryTurn>[
            _turn('h-1', 'user', '有 UTC 时间戳的旧消息', atUtc: _h1At),
            _turn('h-2', 'assistant', '没有时间戳的旧消息'),
          ],
          userInput: '现在几点？',
        );
        final tail = request.segments.firstWhere(
          (segment) => segment.kind == OfficialSegmentKind.timeTail,
        );
        expect(tail.content, contains('当前本地时间：未知（缺少时区偏移，不推断）'));
        expect(tail.content, contains('时区：未知（缺少 IANA 时区与偏移，不推断）'));
        expect(tail.content, contains('地点：未知（未提供，不依据时区推断）'));
        expect(tail.content, contains('授权版本：未知（旧数据无授权版本，不推断）'));
        expect(tail.content, isNot(contains('2026-12-18 08:12')));
        expect(tail.content, isNot(contains('Asia/Shanghai')));

        final history = request.segments
            .where((segment) => segment.kind == OfficialSegmentKind.history)
            .toList();
        expect(history[0].content, '[12-17 23:50 UTC] 有 UTC 时间戳的旧消息');
        expect(history[1].content, '[时间未知] 没有时间戳的旧消息');
        expect(history[1].atUtcMs, isNull);

        final verdict = _verify(request, binding);
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.checkOk('timeOnce'), isTrue);
        _expectNoContentLeak(verdict, <String>['有 UTC 时间戳的旧消息', '现在几点']);
      },
    );

    test('IANA-only snapshot resolves local time from the pinned tzdb (T3)', () {
      final binding = _binding();
      final request = _project(
        binding,
        snapshot: _snapshot(ianaZone: 'Asia/Shanghai', utcOffsetMinutes: null),
        history: <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '旧消息', atUtc: _h1At),
        ],
        userInput: '几点了？',
      );
      final tail = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.timeTail,
      );
      // 2026-12-18T00:12Z is 08:12 in Asia/Shanghai; no offset was reported,
      // so the evidence explicitly says the offset came from tzdb rules.
      expect(tail.content, contains('当前本地时间：2026-12-18 08:12（周五）'));
      expect(
        tail.content,
        contains('时区：Asia/Shanghai（IANA，UTC+08:00，按 tzdb 规则解析）'),
      );
      expect(tail.content, contains('地点：未知（未提供，不依据时区推断）'));
      final history = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.history,
      );
      // 2026-12-17T23:50Z == 2026-12-18 07:50 local.
      expect(history.content, '[12-18 07:50] 旧消息');
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue, reason: verdict.toString());
      expect(verdict.checkOk('timeOnce'), isTrue);
    });

    test('an IANA id outside the pinned tzdb keeps local time unknown', () {
      final binding = _binding();
      final request = _project(
        binding,
        snapshot: _snapshot(ianaZone: 'Mars/Olympus', utcOffsetMinutes: null),
        history: <ProjectedHistoryTurn>[
          _turn('h-1', 'user', '旧消息', atUtc: _h1At),
        ],
        userInput: '几点了？',
      );
      final tail = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.timeTail,
      );
      expect(
        tail.content,
        contains('当前本地时间：未知（IANA 时区规则未覆盖，不推断）'),
      );
      expect(tail.content, contains('时区：Mars/Olympus（IANA；当前偏移未知）'));
      final history = request.segments.firstWhere(
        (segment) => segment.kind == OfficialSegmentKind.history,
      );
      expect(history.content, '[12-17 23:50 UTC] 旧消息');
      final verdict = _verify(request, binding);
      expect(verdict.ok, isTrue, reason: verdict.toString());
    });

    test(
      'explicit location is used as given and never derived from the zone',
      () {
        final binding = _binding();
        final withLocation = _project(
          binding,
          snapshot: _snapshot(requestId: 'req-loc'),
          location: '杭州',
          userInput: '我在哪？',
        );
        final locatedTail = withLocation.segments.firstWhere(
          (segment) => segment.kind == OfficialSegmentKind.timeTail,
        );
        expect(locatedTail.content, contains('地点：杭州'));
        expect(_verify(withLocation, binding).ok, isTrue);

        final withoutLocation = _project(
          binding,
          snapshot: _snapshot(
            requestId: 'req-noloc',
            ianaZone: 'Asia/Shanghai',
          ),
          userInput: '我在哪？',
        );
        final unknownTail = withoutLocation.segments.firstWhere(
          (segment) => segment.kind == OfficialSegmentKind.timeTail,
        );
        expect(unknownTail.content, contains('地点：未知（未提供，不依据时区推断）'));
        expect(unknownTail.content, isNot(contains('地点：上海')));
        expect(unknownTail.content, isNot(contains('地点：杭州')));
      },
    );

    test(
      'stale snapshot authorization generation is rejected and fails verify',
      () {
        final binding = _binding(authGeneration: 2);
        final stale = _snapshot(authGeneration: 1);
        expect(
          () => _project(binding, snapshot: stale),
          _throwsRejected(OfficialRequestRejectReason.staleBinding),
        );
        final request = _project(binding);
        final tampered = _rebuild(request, snapshot: stale);
        final verdict = _verify(tampered, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('bindingCurrent'), isFalse);
        final detail = verdict.checks
            .firstWhere((check) => check.id == 'bindingCurrent')
            .detail!;
        expect(detail, contains('snapshotAuthGeneration'));
      },
    );
  });

  group('verifier negative checks', () {
    final binding = _binding();

    OfficialFinalRequest validRequest() => _project(
      binding,
      history: <ProjectedHistoryTurn>[
        _turn('h-1', 'user', '历史一', atUtc: _h1At),
        _turn('h-2', 'assistant', '历史二', atUtc: _h2At),
      ],
      userInput: '当前问题',
    );

    test('missing, duplicated or moved segments fail the right checks', () {
      final request = validRequest();

      final noPersona = _removeKind(request, OfficialSegmentKind.system);
      final noPersonaVerdict = _verify(noPersona, binding);
      expect(noPersonaVerdict.ok, isFalse);
      expect(noPersonaVerdict.checkOk('personaOnce'), isFalse);

      final noTail = _removeKind(request, OfficialSegmentKind.timeTail);
      final noTailVerdict = _verify(noTail, binding);
      expect(noTailVerdict.ok, isFalse);
      expect(noTailVerdict.checkOk('timeOnce'), isFalse);

      final noMemory = _removeKind(request, OfficialSegmentKind.memory);
      final noMemoryVerdict = _verify(noMemory, binding);
      expect(noMemoryVerdict.ok, isFalse);
      expect(noMemoryVerdict.checkOk('memorySourceOnce'), isFalse);

      final noInput = _removeKind(request, OfficialSegmentKind.userInput);
      final noInputVerdict = _verify(noInput, binding);
      expect(noInputVerdict.ok, isFalse);
      expect(noInputVerdict.checkOk('userInputOnce'), isFalse);
    });

    test('duplicate persona block fails personaOnce and duplicate checks', () {
      final request = validRequest();
      final persona = _personaSegment(request);
      final duplicated = _addSystem(request, persona.content);
      final verdict = _verify(duplicated, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('personaOnce'), isFalse);
      expect(verdict.checkOk('noDuplicateInjection'), isFalse);
      expect(verdict.counts.personaBlocks, 2);
      expect(
        verdict.checks.firstWhere((check) => check.id == 'personaOnce').detail,
        contains('count=2'),
      );
    });

    test(
      'persona body copied into a non-persona system segment is a duplicate',
      () {
        final request = validRequest();
        final copied = _addSystem(request, '补充说明：$_personaPrompt');
        final verdict = _verify(copied, binding);
        expect(verdict.ok, isFalse);
        expect(verdict.checkOk('personaOnce'), isTrue);
        expect(verdict.checkOk('noDuplicateInjection'), isFalse);
        final detail = verdict.checks
            .firstWhere((check) => check.id == 'noDuplicateInjection')
            .detail!;
        expect(detail, contains('personaBodyCopies=1'));
      },
    );

    test('duplicate or trailing user input fails userInputOnce', () {
      final request = validRequest();
      final segments = <OfficialRequestSegment>[
        ...request.segments,
        const OfficialRequestSegment(
          kind: OfficialSegmentKind.userInput,
          role: 'user',
          content: '重复输入',
          label: OfficialSegmentLabel.userInput,
        ),
      ];
      final duplicated = _rebuild(request, segments: segments);
      final verdict = _verify(duplicated, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('userInputOnce'), isFalse);
      expect(verdict.counts.userInputSegments, 2);

      // A history turn appended after the live input breaks the order and
      // makes the input no longer last.
      final trailingHistory = _rebuild(
        request,
        segments: <OfficialRequestSegment>[
          ...request.segments,
          OfficialRequestSegment(
            kind: OfficialSegmentKind.history,
            role: 'user',
            content: '[12-18 07:50] 晚到的历史',
            label: OfficialSegmentLabel.history,
            sourceId: 'late',
            aiProfileId: binding.aiProfileId,
            aiAccountId: binding.aiAccountId,
            atUtcMs: _h1At.millisecondsSinceEpoch,
          ),
        ],
      );
      final trailingVerdict = _verify(trailingHistory, binding);
      expect(trailingVerdict.ok, isFalse);
      expect(trailingVerdict.checkOk('userInputOnce'), isFalse);
      expect(trailingVerdict.checkOk('noDuplicateInjection'), isFalse);
    });

    test('tail after user input or a second tail fails', () {
      final request = validRequest();
      final tailIndex = request.segments.indexWhere(
        (segment) => segment.kind == OfficialSegmentKind.timeTail,
      );
      final tail = request.segments[tailIndex];
      final reordered = <OfficialRequestSegment>[
        for (final segment in request.segments)
          if (segment.kind != OfficialSegmentKind.timeTail) segment,
        tail,
      ];
      final moved = _rebuild(request, segments: reordered);
      final movedVerdict = _verify(moved, binding);
      expect(movedVerdict.ok, isFalse);
      expect(movedVerdict.checkOk('timeOnce'), isFalse);
      expect(movedVerdict.checkOk('userInputOnce'), isFalse);
      expect(movedVerdict.checkOk('noDuplicateInjection'), isFalse);

      final secondTail = _insertBefore(
        request,
        OfficialSegmentKind.userInput,
        tail,
      );
      final secondVerdict = _verify(secondTail, binding);
      expect(secondVerdict.ok, isFalse);
      expect(secondVerdict.checkOk('timeOnce'), isFalse);
      expect(secondVerdict.checkOk('noDuplicateInjection'), isFalse);
      expect(secondVerdict.counts.timeTailSegments, 2);
    });

    test(
      'history time prefix, duplicate source ids and indexes are checked',
      () {
        final request = validRequest();

        final badPrefix = _rebuildSegment(
          request,
          (segment) =>
              segment.kind == OfficialSegmentKind.history &&
              segment.sourceId == 'h-1',
          (segment) => OfficialRequestSegment(
            kind: segment.kind,
            role: segment.role,
            content: '[01-01 00:00] 伪造时间 历史一',
            label: segment.label,
            sourceId: segment.sourceId,
            aiProfileId: segment.aiProfileId,
            aiAccountId: segment.aiAccountId,
            atUtcMs: segment.atUtcMs,
          ),
        );
        final prefixVerdict = _verify(badPrefix, binding);
        expect(prefixVerdict.ok, isFalse);
        expect(prefixVerdict.checkOk('historyOnce'), isFalse);
        expect(
          prefixVerdict.checks
              .firstWhere((check) => check.id == 'historyOnce')
              .detail,
          contains('timePrefix'),
        );

        final duplicateSource = _rebuild(
          request,
          segments: <OfficialRequestSegment>[
            for (final segment in request.segments)
              if (segment.kind == OfficialSegmentKind.history &&
                  segment.sourceId == 'h-2')
                OfficialRequestSegment(
                  kind: segment.kind,
                  role: segment.role,
                  content: segment.content,
                  label: segment.label,
                  sourceId: 'h-1',
                  aiProfileId: segment.aiProfileId,
                  aiAccountId: segment.aiAccountId,
                  atUtcMs: segment.atUtcMs,
                )
              else
                segment,
          ],
        );
        final duplicateVerdict = _verify(duplicateSource, binding);
        expect(duplicateVerdict.ok, isFalse);
        expect(duplicateVerdict.checkOk('historyOnce'), isFalse);
        expect(duplicateVerdict.checkOk('noDuplicateInjection'), isFalse);
        expect(
          duplicateVerdict.checks
              .firstWhere((check) => check.id == 'historyOnce')
              .detail,
          contains('duplicateSourceId'),
        );

        final indexMismatch = _rebuild(
          request,
          historySourceIds: const <String>['h-1'],
        );
        final indexVerdict = _verify(indexMismatch, binding);
        expect(indexVerdict.ok, isFalse);
        expect(indexVerdict.checkOk('historyOnce'), isFalse);
        expect(
          indexVerdict.checks
              .firstWhere((check) => check.id == 'historyOnce')
              .detail,
          contains('historyIndex'),
        );

        final expectedMismatch = _verify(
          request,
          binding,
          expectedHistorySourceIds: const <String>['h-1'],
        );
        expect(expectedMismatch.ok, isFalse);
        expect(expectedMismatch.checkOk('historyOnce'), isFalse);
        expect(
          expectedMismatch.checks
              .firstWhere((check) => check.id == 'historyOnce')
              .detail,
          contains('expectedSourceIds'),
        );
        // The expected ids are not echoed into evidence.
        _expectNoContentLeak(expectedMismatch, <String>['h-1', 'h-2', '历史一']);
      },
    );

    test('expected snapshot, persona version and digest mismatches fail', () {
      final request = validRequest();

      final snapshotMismatch = _verify(
        request,
        binding,
        expectedTimeSnapshotId: 'rt_00000000000000000000000000000000',
      );
      expect(snapshotMismatch.ok, isFalse);
      expect(snapshotMismatch.checkOk('timeOnce'), isFalse);
      expect(
        snapshotMismatch.checks
            .firstWhere((check) => check.id == 'timeOnce')
            .detail,
        contains('expectedSnapshot'),
      );

      final versionMismatch = _verify(request, binding, personaVersion: 8);
      expect(versionMismatch.ok, isFalse);
      expect(versionMismatch.checkOk('personaOnce'), isFalse);
      expect(versionMismatch.checkOk('bindingCurrent'), isFalse);

      final digestMismatch = _verify(request, binding, personaDigest: '0' * 64);
      expect(digestMismatch.ok, isFalse);
      expect(digestMismatch.checkOk('personaOnce'), isFalse);
      expect(digestMismatch.checkOk('bindingCurrent'), isFalse);
    });

    test(
      'revoked flag and a different current binding fail bindingCurrent',
      () {
        final request = validRequest();
        final revokedVerdict = _verify(request, binding, revoked: true);
        expect(revokedVerdict.ok, isFalse);
        expect(revokedVerdict.checkOk('bindingCurrent'), isFalse);
        expect(
          revokedVerdict.checks
              .firstWhere((check) => check.id == 'bindingCurrent')
              .detail,
          contains('revoked'),
        );

        final otherBinding = _binding(
          personaVersion: 8,
          personaPrompt: '另一个人格',
          authGeneration: 3,
        );
        final otherVerdict = _verify(request, otherBinding);
        expect(otherVerdict.ok, isFalse);
        expect(otherVerdict.checkOk('bindingCurrent'), isFalse);
        expect(otherVerdict.checkOk('personaOnce'), isFalse);
        _expectNoContentLeak(otherVerdict, <String>[
          _personaPrompt,
          '另一个人格',
          '历史一',
          '当前问题',
        ]);
      },
    );

    test('tampered request turns and stable prefix are caught', () {
      final request = validRequest();
      final turnsTampered = _rebuild(
        request,
        requestTurns: _turnsFor(request.segments).reversed.toList(),
      );
      final turnsVerdict = _verify(turnsTampered, binding);
      expect(turnsVerdict.ok, isFalse);
      expect(turnsVerdict.checkOk('noDuplicateInjection'), isFalse);
      expect(
        turnsVerdict.checks
            .firstWhere((check) => check.id == 'noDuplicateInjection')
            .detail,
        contains('turnsMismatch'),
      );

      final prefixTampered = _rebuild(
        request,
        stablePrefixDigest: '0' * 64,
        stablePrefixBytes: 1,
      );
      final prefixVerdict = _verify(prefixTampered, binding);
      expect(prefixVerdict.ok, isFalse);
      expect(prefixVerdict.checkOk('noDuplicateInjection'), isFalse);
      expect(
        prefixVerdict.checks
            .firstWhere((check) => check.id == 'noDuplicateInjection')
            .detail,
        contains('stablePrefix'),
      );
    });

    test('a time evidence block replayed in history fails', () {
      final request = validRequest();
      final tampered = _insertBefore(
        request,
        OfficialSegmentKind.memory,
        OfficialRequestSegment(
          kind: OfficialSegmentKind.history,
          role: 'user',
          content:
              '[12-18 07:50] 【当前时间与授权证据｜入口：Agent】\n当前 UTC：2026-12-18T00:12:00.000Z',
          label: OfficialSegmentLabel.history,
          sourceId: 'time-replay',
          aiProfileId: binding.aiProfileId,
          aiAccountId: binding.aiAccountId,
          atUtcMs: _h1At.millisecondsSinceEpoch,
        ),
      );
      final verdict = _verify(tampered, binding);
      expect(verdict.ok, isFalse);
      expect(verdict.checkOk('historyOnce'), isFalse);
      expect(verdict.checkOk('timeOnce'), isFalse);
      expect(
        verdict.checks.firstWhere((check) => check.id == 'timeOnce').detail,
        contains('secondTimeEvidence'),
      );
    });
  });

  group('evidence redaction', () {
    test(
      'verdict evidence carries only counts, digests and short marker ids',
      () {
        final binding = _binding();
        final request = _project(
          binding,
          memory: OfficialMemorySource.ownerRecallAuthorized(
            revision: 5,
            items: <OfficialMemoryEvidence>[
              _evidence(id: 'mem-1', text: '私密记忆正文不应该进证据。'),
            ],
            allowedIds: const <String>{'mem-1'},
          ),
          userInput: '私密用户输入不应该进证据。',
          history: <ProjectedHistoryTurn>[
            _turn('h-1', 'user', '私密历史正文不应该进证据。', atUtc: _h1At),
          ],
          systemConstraints: const <String>['私密系统约束不应该进证据。'],
        );
        final verdict = _verify(request, binding);
        expect(verdict.ok, isTrue, reason: verdict.toString());
        expect(verdict.evidence.keys.toSet(), {
          'presetId',
          'bindingDigest',
          'authGeneration',
          'personaVersion',
          'personaDigest',
          'snapshotId',
          'timeSnapshotId',
          'stablePrefixDigest',
          'stablePrefixBytes',
          'historySourceCount',
          'historySourceIdsDigest',
          'memorySource',
          'markerIds',
        });
        expect(verdict.evidence['memorySource'], {
          'kind': 'ownerRecallAuthorized',
          'revision': 5,
        });
        expect(verdict.evidence['markerIds'], isEmpty);
        expect(verdict.toJson().keys.toSet(), {
          'ok',
          'checks',
          'counts',
          'evidence',
        });
        final text = '${jsonEncode(verdict.toJson())}\n$verdict';
        for (final secret in <String>[
          _personaPrompt,
          '测试人格',
          '{{name}}',
          '私密记忆正文',
          '私密用户输入',
          '私密历史正文',
          '私密系统约束',
          '⟦recall:mem-1⟧',
          '你是测试人格',
        ]) {
          expect(text.contains(secret), isFalse, reason: 'leaked secret');
        }
        // Digests and marker ids are the only opaque values.
        expect(text, contains(binding.bindingDigest));
        expect(text, contains(request.snapshot.snapshotId));

        // Segment evidence is content-free as well.
        final segmentEvidence = jsonEncode(
          request.segments.map((segment) => segment.toEvidenceJson()).toList(),
        );
        for (final secret in <String>[
          _personaPrompt,
          '测试人格',
          '私密记忆正文',
          '私密用户输入',
          '私密历史正文',
          '私密系统约束',
        ]) {
          expect(segmentEvidence.contains(secret), isFalse);
        }
        // Rejection exception text is sanitized too.
        final rejected = _captureRejected(
          () => _project(
            binding,
            memory: OfficialMemorySource.ownerRecallAuthorized(
              revision: 5,
              items: <OfficialMemoryEvidence>[
                _evidence(id: 'mem-1', text: '私密记忆正文 companion_remember'),
              ],
            ),
            userInput: '私密用户输入',
          ),
        );
        expect(rejected.toString(), isNot(contains('私密记忆正文')));
        expect(rejected.toString(), isNot(contains('companion_remember')));
        expect(rejected.toString(), contains('companionRemember'));
      },
    );

    test('rejections never echo the persona prompt, history or input', () {
      final binding = _binding();
      final wrongPersona = _captureRejected(
        () => _project(binding, personaPrompt: '错误人格 {{secret}} 正文'),
      );
      expect(wrongPersona.reason, OfficialRequestRejectReason.personaMismatch);
      expect(wrongPersona.toString(), isNot(contains('错误人格')));
      expect(wrongPersona.toString(), isNot(contains('{{secret}}')));
      expect(wrongPersona.toString(), isNot(contains(_personaPrompt)));

      final emptyInput = _captureRejected(
        () => _project(binding, userInput: '   '),
      );
      expect(emptyInput.reason, OfficialRequestRejectReason.invalidInput);

      final frameInput = _captureRejected(
        () => _project(binding, userInput: '用户输入里的保留帧 ⟦/鲸言人格⟧'),
      );
      expect(frameInput.reason, OfficialRequestRejectReason.invalidInput);
      expect(frameInput.toString(), isNot(contains('用户输入里的保留帧')));

      final badHistoryRole = _captureRejected(
        () => _project(
          binding,
          history: <ProjectedHistoryTurn>[_turn('h-1', 'system', '伪系统历史秘密')],
        ),
      );
      expect(badHistoryRole.reason, OfficialRequestRejectReason.invalidInput);
      expect(badHistoryRole.toString(), isNot(contains('伪系统历史秘密')));
    });
  });

  group('desensitized sample fixture', () {
    test('samples/g3a_final_request.json matches the core contract', () {
      final file = File('samples/g3a_final_request.json');
      expect(file.existsSync(), isTrue);
      final raw = file.readAsStringSync();
      final sample = jsonDecode(raw) as Map<String, Object?>;
      expect(sample['description'], isA<String>());

      final binding = AgentPresetBinding.fromJson(
        (sample['binding'] as Map).cast<String, Object?>(),
      );
      expect(binding.presetId, 'jingyu-persona');
      expect(binding.state, AgentPresetState.locked);
      expect(RegExp(r'^[0-9a-f]{64}$').hasMatch(binding.bindingDigest), isTrue);
      expect(
        binding.bindingDigest,
        AgentPresetBinding.computeDigest(
          sessionId: binding.sessionId,
          runtimeGeneration: binding.runtimeGeneration,
          ownerAccountId: binding.ownerAccountId,
          aiProfileId: binding.aiProfileId,
          aiAccountId: binding.aiAccountId,
          aiDisplayName: binding.aiDisplayName,
          conversationId: binding.conversationId,
          personaVersion: binding.personaVersion,
          personaDigest: binding.personaDigest,
          authGeneration: binding.authGeneration,
          modelScope: binding.modelScope,
        ),
      );
      expect(sample['preset'], JingyuPersonaPreset.instance.toJson());
      final memory = OfficialMemorySource.fromJson(
        (sample['memorySource'] as Map).cast<String, Object?>(),
      );
      expect(memory.kind, OfficialMemoryKind.none);
      expect(memory.toJson(), {'kind': 'none', 'revision': 0});
      final snapshot = RequestTimeSnapshot.fromJson(
        (sample['time'] as Map).cast<String, Object?>(),
      );
      expect(snapshot.scope, binding.conversationId);
      final expectedVerdict = (sample['expectedVerdict'] as Map)
          .cast<String, Object?>();
      expect(snapshot.snapshotId, expectedVerdict['snapshotId']);
      expect(expectedVerdict['ok'], isTrue);
      expect(expectedVerdict['personaBlocks'], 1);
      expect(expectedVerdict['historyTurns'], 0);
      expect(expectedVerdict['userInputSegments'], 1);
      // No persona text, system segment, user text or default segment lives in
      // the public sample.
      for (final forbidden in <String>[
        'You are an AI agent powered by DeepSeek Harness.',
        'You are a coding agent powered by the',
        'Time sampled while preparing turn',
        'companion_remember',
        '<companion_memory',
        '你是鲸鱼娘',
        '{{name}}',
        'samples persona body',
      ]) {
        expect(
          raw.contains(forbidden),
          isFalse,
          reason: 'sample leaked content',
        );
      }
      final markerIds = (sample['suppressionMarkerIds'] as List).cast<String>();
      final knownMarkerIds = JingyuPersonaPreset.instance.suppressionMarkers
          .map((marker) => marker.id)
          .toSet();
      for (final id in markerIds) {
        expect(knownMarkerIds, contains(id));
      }
      expect(
        markerIds,
        containsAll([
          'harnessIdentity',
          'codingPrefix',
          'harnessDevContext',
          'workspaceInstructions',
          'dshTimeContext',
          'systemReminder',
          'companionPersona',
          'companionRecall',
          'companionRemember',
        ]),
      );
    });
  });
}

Matcher _throwsRejectedRegistry() => throwsA(isA<AgentPresetBindingConflict>());
