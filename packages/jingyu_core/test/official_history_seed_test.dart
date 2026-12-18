import 'package:jingyu_core/official_session.dart';
import 'package:test/test.dart';

OfficialHistorySourceMessage _row({
  required String id,
  required int seq,
  OfficialHistoryRole role = OfficialHistoryRole.user,
  String senderId = 'owner',
  String? text,
  int revision = 0,
  int? atUtcMs,
  String? replyTo,
  List<OfficialHistoryArtifact> artifacts = const [],
  bool recalled = false,
  bool deleted = false,
  bool hidden = false,
}) => OfficialHistorySourceMessage(
  messageId: id,
  seq: seq,
  revision: revision,
  role: role,
  senderId: senderId,
  text: text ?? 'text $id',
  atUtcMs: atUtcMs,
  replyToMessageId: replyTo,
  artifacts: artifacts,
  recalled: recalled,
  deleted: deleted,
  hidden: hidden,
);

OfficialHistorySeedMetadata _meta({
  String conversationId = 'c1',
  String importBatchId = 'batch-1',
  int authGeneration = 1,
  int sessionGeneration = 1,
  String headerSystem = '',
}) => OfficialHistorySeedMetadata(
  ownerAccountId: 'owner',
  aiProfileId: 'ai-profile',
  aiAccountId: 'ai-account',
  aiDisplayName: '小鲸',
  conversationId: conversationId,
  personaVersion: 3,
  authGeneration: authGeneration,
  sessionGeneration: sessionGeneration,
  importBatchId: importBatchId,
  sourceCutoffSeq: 100,
  sourceRevision: 5,
  bindingDigest: 'a' * 64,
  headerSystem: headerSystem,
);

OfficialHistorySelection _select(
  List<OfficialHistorySourceMessage> rows, {
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
  bool group = false,
  Set<String> allowedOtherSpeakerIds = const {},
  Set<String> excludedMessageIds = const {},
  int? maxTurns,
}) => selectOfficialHistoryTurns(
  messages: rows,
  ownerAccountId: 'owner',
  aiProfileId: 'ai-profile',
  aiAccountId: 'ai-account',
  conversationId: 'c1',
  cutoffSeq: cutoffSeq,
  sourceRevision: sourceRevision,
  firstVisibleSeq: firstVisibleSeq,
  group: group,
  allowedOtherSpeakerIds: allowedOtherSpeakerIds,
  excludedMessageIds: excludedMessageIds,
  maxTurns: maxTurns,
);

List<OfficialHistorySourceMessage> _pair(
  String userText,
  String aiText, {
  String base = 'm',
  int seq = 1,
  int revision = 0,
  String? replyTo,
  List<OfficialHistoryArtifact> userArtifacts = const [],
  List<OfficialHistoryArtifact> aiArtifacts = const [],
  bool userRecalled = false,
  bool aiRecalled = false,
  bool userHidden = false,
  bool aiHidden = false,
  int? userAtUtcMs,
  int? aiAtUtcMs,
}) => <OfficialHistorySourceMessage>[
  _row(
    id: '$base-u',
    seq: seq,
    text: userText,
    revision: revision,
    atUtcMs: userAtUtcMs,
    artifacts: userArtifacts,
    recalled: userRecalled,
    hidden: userHidden,
  ),
  _row(
    id: '$base-a',
    seq: seq + 1,
    role: OfficialHistoryRole.assistant,
    senderId: 'ai-account',
    text: aiText,
    revision: revision,
    atUtcMs: aiAtUtcMs,
    replyTo: replyTo ?? '$base-u',
    artifacts: aiArtifacts,
    recalled: aiRecalled,
    hidden: aiHidden,
  ),
];

void main() {
  group('history selection', () {
    test('pairs only explicitly linked complete turns and keeps order', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('hello', 'hi', base: 'a', seq: 1),
        ..._pair('second', 'reply', base: 'b', seq: 3),
      ];
      final selection = _select(rows);
      expect(selection.turns, hasLength(2));
      expect(selection.turns.first.userMessageId, 'a-u');
      expect(selection.turns.first.assistantMessageId, 'a-a');
      expect(selection.turns.last.userText, 'second');
      expect(selection.sourceCutoffSeq, 5);
      expect(selection.sourceRevision, 0);
    });

    test('incomplete or unpaired rows are excluded, counts only', () {
      final rows = <OfficialHistorySourceMessage>[
        _row(id: 'u1', seq: 1, text: 'lonely user'),
        _row(
          id: 'a2',
          seq: 2,
          role: OfficialHistoryRole.assistant,
          senderId: 'ai-account',
          text: 'orphan reply',
          replyTo: 'missing',
        ),
        _row(
          id: 'a3',
          seq: 3,
          role: OfficialHistoryRole.assistant,
          senderId: 'ai-account',
          text: 'no link',
        ),
        ..._pair('ok', 'yes', base: 'x', seq: 4),
      ];
      final selection = _select(rows);
      expect(selection.turns, hasLength(1));
      expect(selection.turns.single.userText, 'ok');
      expect(selection.skippedIncomplete, 1);
      expect(selection.skippedUnpaired, 2);
    });

    test('same text with different source IDs is kept twice', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('same', 'same answer', base: 'one', seq: 1),
        ..._pair('same', 'same answer', base: 'two', seq: 3),
      ];
      final selection = _select(rows);
      expect(selection.turns, hasLength(2));
      expect(
        selection.turns.map((t) => t.userMessageId).toSet(),
        {'one-u', 'two-u'},
      );
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      expect(seed.events.where((e) => e.type == 'message'), hasLength(4));
      expect(officialSeedSourceIds(seed), hasLength(4));
    });

    test('duplicate source ID keeps latest revision only', () {
      final rows = <OfficialHistorySourceMessage>[
        _row(id: 'u', seq: 1, revision: 1, text: 'old text'),
        _row(id: 'a', seq: 2, role: OfficialHistoryRole.assistant, senderId: 'ai-account', text: 'old reply', revision: 1, replyTo: 'u'),
        _row(id: 'u', seq: 1, revision: 2, text: 'new text'),
        _row(id: 'u', seq: 1, revision: 2, text: 'duplicate same revision'),
      ];
      final selection = _select(rows);
      expect(selection.turns, hasLength(1));
      expect(selection.turns.single.userText, 'new text');
      expect(selection.turns.single.userRevision, 2);
      expect(selection.skippedDuplicates, 2);
    });

    test('recalled/deleted/hidden/empty/foreign rows never enter a seed', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('recalled', 'answer', base: 'r', seq: 1, userRecalled: true),
        ..._pair('hidden', 'answer', base: 'h', seq: 3, aiHidden: true),
        ..._pair('', 'answer', base: 'e', seq: 5),
        _row(id: 'foreign-u', seq: 7, senderId: 'other', text: 'foreign'),
        _row(id: 'foreign-a', seq: 8, role: OfficialHistoryRole.assistant, senderId: 'ai-account', text: 'reply', replyTo: 'foreign-u'),
        ..._pair('visible', 'ok', base: 'v', seq: 9),
      ];
      final selection = _select(rows);
      expect(selection.turns, hasLength(1));
      expect(selection.turns.single.userText, 'visible');
      expect(selection.skippedInvisible, 2);
      expect(selection.skippedEmpty, 1);
      expect(selection.skippedForeignSpeaker, 1);
    });

    test('cutoff is exclusive and maxTurns keeps newest turns', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('t1', 'r1', base: 't1', seq: 1),
        ..._pair('t2', 'r2', base: 't2', seq: 3),
        ..._pair('t3', 'r3', base: 't3', seq: 5),
        ..._pair('t4', 'r4', base: 't4', seq: 7),
      ];
      final all = _select(rows, cutoffSeq: 7);
      expect(all.turns.map((t) => t.userText), ['t1', 't2', 't3']);
      final newest = _select(rows, maxTurns: 2);
      expect(newest.turns.map((t) => t.userText), ['t3', 't4']);
    });

    test('group projection preserves allowed speakers and drops others', () {
      final rows = <OfficialHistorySourceMessage>[
        _row(id: 'g-u1', seq: 1, senderId: 'member-b', text: 'from B'),
        _row(id: 'g-a1', seq: 2, role: OfficialHistoryRole.assistant, senderId: 'ai-account', text: 'reply B', replyTo: 'g-u1'),
        _row(id: 'g-u2', seq: 3, senderId: 'member-c', text: 'from C'),
        _row(id: 'g-a2', seq: 4, role: OfficialHistoryRole.assistant, senderId: 'ai-account', text: 'reply C', replyTo: 'g-u2'),
        ..._pair('owner says', 'reply owner', base: 'g-o', seq: 5),
      ];
      final selection = _select(
        rows,
        group: true,
        allowedOtherSpeakerIds: {'member-b'},
      );
      expect(selection.turns, hasLength(2));
      expect(selection.turns.first.userSenderId, 'member-b');
      expect(selection.turns.first.userText, 'from B');
      expect(selection.turns.last.userText, 'owner says');
      expect(selection.skippedForeignSpeaker, 1);
    });

    test('artifacts are carried by reference with accessibility state', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair(
          'look at this',
          'here is the file',
          base: 'f',
          seq: 1,
          aiArtifacts: const <OfficialHistoryArtifact>[
            OfficialHistoryArtifact(
              attachmentId: 'att-1',
              artifactId: 'art-1',
              version: 2,
              name: '报告.txt',
              mime: 'text/plain',
              accessible: true,
              refId: 'ref-1',
            ),
            OfficialHistoryArtifact(
              attachmentId: 'att-2',
              name: 'gone.png',
              mime: 'image/png',
              accessible: false,
            ),
          ],
        ),
      ];
      final selection = _select(rows);
      final artifacts = selection.turns.single.artifacts;
      expect(artifacts, hasLength(2));
      expect(artifacts.first.accessible, isTrue);
      expect(artifacts.last.accessible, isFalse);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      final ops = seed.events.where((e) => e.type == 'surface/op').toList();
      expect(ops, hasLength(2));
      expect(ops.first.op, 'artifact');
      expect(ops.last.artifact!.accessible, isFalse);
      expect(officialSeedSourceIds(seed), ['f-u', 'f-a']);
    });

    test('missing timestamps stay null and known timestamps stay UTC ms', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('legacy', 'old', base: 'legacy', seq: 1),
        ..._pair(
          'timed',
          'now',
          base: 'timed',
          seq: 3,
          userAtUtcMs: 1790000000000,
          aiAtUtcMs: 1790000001000,
        ),
      ];
      final selection = _select(rows);
      expect(selection.turns.first.userAtUtcMs, isNull);
      expect(selection.turns.first.assistantAtUtcMs, isNull);
      expect(selection.turns.last.userAtUtcMs, 1790000000000);
      expect(selection.turns.last.assistantAtUtcMs, 1790000001000);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      final messages = seed.events.where((e) => e.type == 'message').toList();
      expect(messages.first.atUtcMs, isNull);
      expect(messages.last.atUtcMs, 1790000001000);
    });
  });

  group('seed build and validation', () {
    test('builds continuous DSH-shaped events with exclusive boundary', () {
      final selection = _select(<OfficialHistorySourceMessage>[
        ..._pair('hi', 'hello', base: 'a', seq: 1),
        ..._pair(
          'file?',
          'attached',
          base: 'b',
          seq: 3,
          aiArtifacts: const <OfficialHistoryArtifact>[
            OfficialHistoryArtifact(
              attachmentId: 'att-1',
              name: 'file.txt',
              mime: 'text/plain',
              accessible: true,
            ),
          ],
        ),
      ]);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      expect(seed.events.map((e) => e.seq), List.generate(seed.events.length, (i) => i));
      expect(seed.boundary, seed.events.length);
      expect(seed.boundary, 2 * 6 + 1);
      final validation = validateOfficialHistorySeed(seed);
      expect(validation.ok, isTrue);
      expect(validation.turnCount, 2);
      expect(validation.boundary, seed.boundary);
      expect(seed.metadata.headerSystem, '');
      expect(
        seed.events.where((e) => e.type == 'tool/call' || e.type == 'tool/result'),
        isEmpty,
      );
      // Round-trip canonical JSON and digest are stable.
      final decoded = OfficialHistorySeed.fromJson(seed.toJson());
      expect(decoded.boundary, seed.boundary);
      expect(decoded.digest, seed.digest);
      expect(decoded.toVerifiedJson(), seed.toJson());
    });

    test('empty history produces empty valid seed with boundary 0', () {
      final selection = _select(const []);
      expect(selection.sourceCutoffSeq, 0);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      expect(seed.events, isEmpty);
      expect(seed.boundary, 0);
      expect(validateOfficialHistorySeed(seed).ok, isTrue);
    });

    test('rejects non-empty system header and empty messages', () {
      expect(
        () => buildOfficialHistorySeed(
          metadata: _meta(headerSystem: 'default persona'),
          turns: const [],
        ),
        throwsA(isA<FormatException>()),
      );
      expect(
        () => buildOfficialHistorySeed(
          metadata: _meta(),
          turns: const <OfficialHistoryTurn>[
            OfficialHistoryTurn(
              userMessageId: 'u',
              assistantMessageId: 'a',
              userSeq: 1,
              assistantSeq: 2,
              userText: '',
              assistantText: 'reply',
            ),
          ],
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test('validator rejects non-continuous seq, bad structure and unpaired tool calls', () {
      final selection = _select(_pair('hi', 'hello', base: 'a', seq: 1));
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      final brokenSeq = OfficialHistorySeed(
        metadata: seed.metadata,
        events: <OfficialSeedEvent>[
          seed.events[0],
          OfficialSeedEvent(
            seq: 99,
            type: seed.events[1].type,
            turn: 0,
            step: 0,
          ),
          ...seed.events.sublist(2),
        ],
      );
      expect(validateOfficialHistorySeed(brokenSeq).ok, isFalse);
      expect(validateOfficialHistorySeed(brokenSeq).error, isNotEmpty);

      final missingTurnEnd = OfficialHistorySeed(
        metadata: seed.metadata,
        events: seed.events.sublist(0, seed.events.length - 1),
      );
      expect(validateOfficialHistorySeed(missingTurnEnd).ok, isFalse);

      final unpairedTool = OfficialHistorySeed(
        metadata: seed.metadata,
        events: <OfficialSeedEvent>[
          ...seed.events.sublist(0, 4),
          OfficialSeedEvent(
            seq: 4,
            type: 'tool/call',
            turn: 0,
            step: 0,
            toolCallId: 'call-1',
            toolName: 'read_file',
            toolArguments: '{"path":"a"}',
          ),
          OfficialSeedEvent(seq: 5, type: 'step/end', turn: 0, step: 0),
          OfficialSeedEvent(seq: 6, type: 'turn/end', turn: 0),
        ],
      );
      expect(validateOfficialHistorySeed(unpairedTool).error, 'unpaired_tool_call');
    });

    test('paired tool events validate without execution', () {
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: _select(_pair('hi', 'hello', base: 'a', seq: 1)).turns,
      );
      final events = <OfficialSeedEvent>[];
      for (final event in seed.events) {
        events.add(event);
        if (event.type == 'message' && event.role == 'assistant') {
          final next = events.length;
          events.add(
            OfficialSeedEvent(
              seq: next,
              type: 'tool/call',
              turn: event.turn,
              step: event.step,
              toolCallId: 'call-1',
              toolName: 'read_file',
              toolArguments: '{"path":"note.txt"}',
            ),
          );
          events.add(
            OfficialSeedEvent(
              seq: next + 1,
              type: 'tool/result',
              turn: event.turn,
              step: event.step,
              toolCallId: 'call-1',
              content: 'first line',
            ),
          );
        }
      }
      final withTool = OfficialHistorySeed(
        metadata: seed.metadata,
        events: <OfficialSeedEvent>[
          for (var i = 0; i < events.length; i++)
            OfficialSeedEvent(
              seq: i,
              type: events[i].type,
              turn: events[i].turn,
              step: events[i].step,
              role: events[i].role,
              content: events[i].content,
              sourceId: events[i].sourceId,
              toolCallId: events[i].toolCallId,
              toolName: events[i].toolName,
              toolArguments: events[i].toolArguments,
            ),
        ],
      );
      expect(validateOfficialHistorySeed(withTool).ok, isTrue);
    });

    test('projected history turns use the same source IDs and filter seeded turns', () {
      final selection = _select(<OfficialHistorySourceMessage>[
        ..._pair('one', 'two', base: 'a', seq: 1),
        ..._pair('three', 'four', base: 'b', seq: 3),
      ]);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      final seeded = officialSeedSourceIds(seed);
      final filtered = officialHistoryProjectedTurns(
        selection,
        aiProfileId: 'ai-profile',
        aiAccountId: 'ai-account',
        excludeSourceIds: seeded,
      );
      expect(filtered, isEmpty);
      final all = officialHistoryProjectedTurns(
        selection,
        aiProfileId: 'ai-profile',
        aiAccountId: 'ai-account',
      );
      expect(
        all.map((t) => t.sourceId).toList(),
        ['a-u', 'a-a', 'b-u', 'b-a'],
      );
      expect(all, hasLength(4));
    });

    test('selection JSON round-trips counts and turns without text in diagnostics', () {
      final selection = _select(<OfficialHistorySourceMessage>[
        ..._pair('secret question', 'secret answer', base: 'a', seq: 1),
        _row(id: 'orphan', seq: 3, text: 'secret orphan'),
      ], firstVisibleSeq: 1);
      final json = selection.toJson();
      final decoded = OfficialHistorySelection.fromJson(json);
      expect(decoded.turns, hasLength(1));
      expect(decoded.turns.single.userText, 'secret question');
      expect(decoded.firstVisibleSeq, 1);
      expect(decoded.skippedIncomplete, 1);
      expect(json['diagnostics'].toString(), isNot(contains('secret')));
    });

    test('artifacts keep per-message attribution on messages and surface ops', () {
      final userArtifact = const OfficialHistoryArtifact(
        attachmentId: 'att-user',
        artifactId: 'art-user',
        version: 1,
        name: '输入.txt',
        mime: 'text/plain',
        accessible: false,
      );
      final assistantArtifact = const OfficialHistoryArtifact(
        attachmentId: 'att-ai',
        artifactId: 'art-ai',
        version: 2,
        name: '报告.txt',
        mime: 'text/plain',
        accessible: true,
        refId: 'ref-ai',
      );
      final selection = _select(<OfficialHistorySourceMessage>[
        ..._pair(
          'look',
          'here',
          base: 'a',
          seq: 1,
          userArtifacts: [userArtifact],
          aiArtifacts: [assistantArtifact],
        ),
      ]);
      final turn = selection.turns.single;
      expect(turn.userArtifacts, [userArtifact]);
      expect(turn.assistantArtifacts, [assistantArtifact]);
      expect(turn.artifacts, [userArtifact, assistantArtifact]);
      final seed = buildOfficialHistorySeed(
        metadata: _meta(),
        turns: selection.turns,
      );
      final messages = seed.events
          .where((e) => e.type == 'message')
          .toList();
      expect(messages.first.role, 'user');
      expect(messages.first.artifacts, [userArtifact]);
      expect(messages.last.artifacts, [assistantArtifact]);
      final ops = seed.events.where((e) => e.type == 'surface/op').toList();
      expect(ops.map((e) => e.sourceId).toList(), ['a-u', 'a-a']);
      expect(ops.map((e) => e.artifact!.attachmentId).toList(), [
        'att-user',
        'att-ai',
      ]);
      expect(validateOfficialHistorySeed(seed).ok, isTrue);
      // JSON round-trip preserves per-message attribution.
      final decoded = OfficialHistorySeed.fromJson(seed.toJson());
      final decodedTurn = OfficialHistorySelection.fromJson(
        OfficialHistorySelection(
          ownerAccountId: 'owner',
          aiProfileId: 'ai-profile',
          aiAccountId: 'ai-account',
          conversationId: 'c1',
          sourceCutoffSeq: 3,
          sourceRevision: 0,
          turns: selection.turns,
          skippedIncomplete: 0,
          skippedUnpaired: 0,
          skippedInvisible: 0,
          skippedForeignSpeaker: 0,
          skippedEmpty: 0,
          skippedDuplicates: 0,
        ).toJson(),
      ).turns.single;
      expect(decodedTurn.userArtifacts, [userArtifact]);
      expect(decodedTurn.assistantArtifacts, [assistantArtifact]);
      expect(decoded.digest, seed.digest);
    });

    test('visibility floor drops rows below firstVisibleSeq and keeps others', () {
      final rows = <OfficialHistorySourceMessage>[
        ..._pair('below floor', 'old reply', base: 'old', seq: 1),
        ..._pair('at floor', 'new reply', base: 'new', seq: 3),
      ];
      final selection = _select(rows, firstVisibleSeq: 2);
      expect(selection.turns.map((t) => t.userText), ['at floor']);
      expect(selection.skippedInvisible, 1);
      expect(selection.skippedUnpaired, 1);
      expect(selection.firstVisibleSeq, 2);
      expect(
        () => _select(rows, firstVisibleSeq: 0),
        throwsA(isA<FormatException>()),
      );
    });
  });
}
