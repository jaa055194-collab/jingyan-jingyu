import 'dart:convert';

import 'package:jingyu_core/official_session.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _aiProfile = 'profile-a';
const _aiAccount = 'ai-account-a';
const _conversation = 'conv-a';

OfficialWritebackArtifact _artifact({
  String id = 'weekly-report',
  int version = 1,
  int? baseVersion,
  String text = 'RTF body',
  String? attachmentId,
  String? sourceId,
}) {
  final bytes = utf8.encode(text);
  return OfficialWritebackArtifact(
    artifactId: id,
    version: version,
    baseVersion: baseVersion,
    name: '项目周报.rtf',
    mime: 'application/rtf',
    attachmentId: attachmentId,
    contentBase64: base64.encode(bytes),
    sha256: null,
    size: bytes.length,
    sourceId: sourceId,
  );
}

OfficialWritebackTurn _turn({
  String turnKey = 'turn-1',
  String? question = '帮我写本周周报',
  String? answer = '周报已生成',
  List<OfficialWritebackArtifact>? artifacts,
  int? occurredAtMs,
}) => OfficialWritebackTurn(
  turnKey: turnKey,
  question: question,
  answer: answer,
  artifacts: artifacts ?? [_artifact()],
  occurredAtMs: occurredAtMs,
);

OfficialWritebackRequest _request({
  OfficialWritebackTarget target = OfficialWritebackTarget.boundPrivateChat,
  String? targetId,
  int sessionGeneration = 3,
  OfficialWritebackTurn? turn,
}) => OfficialWritebackRequest(
  ownerAccountId: _owner,
  aiProfileId: _aiProfile,
  aiAccountId: _aiAccount,
  conversationId: _conversation,
  sessionId: 'dsh-session-1',
  sessionGeneration: sessionGeneration,
  authGeneration: 2,
  target: target,
  targetId: targetId,
  turn: turn ?? _turn(),
);

List<OfficialWritebackOperation> _ops(OfficialWritebackTurn turn) =>
    officialWritebackOperationsForTurn(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
      conversationId: _conversation,
      turn: turn,
    );

void main() {
  group('stable operation keys and digests', () {
    test('same turn yields the same keys regardless of generation', () {
      final turn = _turn();
      final a = _ops(turn);
      final b = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        turn: turn,
      );
      expect(a.length, 3);
      expect(a.map((o) => o.part.wire).toList(), [
        'question',
        'answer',
        'artifact',
      ]);
      for (var i = 0; i < a.length; i++) {
        expect(a[i].operationKey, b[i].operationKey);
        expect(a[i].clientMsgId, b[i].clientMsgId);
        expect(a[i].digest, b[i].digest);
        expect(a[i].operationKey.length, 67);
        expect(a[i].clientMsgId.length, 59);
        expect(a[i].clientMsgId.length <= 64, isTrue);
      }
      expect(a[2].stableSourceId, 'weekly-report@1');
      expect(a[2].artifact!.attachmentId, isNull);
      expect(a[2].artifact!.contentBase64, isNotNull);
      // Session/generation are association evidence only: same turn from
      // another generation keeps the same business operation key.
      final other = officialWritebackOperationsForTurn(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        conversationId: _conversation,
        turn: _turn(),
      );
      expect(other[1].operationKey, a[1].operationKey);
    });

    test('different turn key, part, source ID or artifact version changes key', () {
      final base = _ops(_turn());
      final otherTurn = _ops(_turn(turnKey: 'turn-2'));
      final otherQuestion = _ops(
        OfficialWritebackTurn(
          turnKey: 'turn-1',
          question: '帮我写本周周报',
          questionSourceId: 'q-2',
          answer: '周报已生成',
          answerSourceId: 'a-2',
          artifacts: [_artifact()],
        ),
      );
      final v2 = _ops(_turn(artifacts: [_artifact(version: 2, baseVersion: 1)]));
      expect(otherTurn[0].operationKey, isNot(base[0].operationKey));
      expect(otherQuestion[0].operationKey, isNot(base[0].operationKey));
      expect(otherQuestion[1].operationKey, isNot(base[1].operationKey));
      expect(base[0].operationKey, isNot(base[1].operationKey));
      expect(v2[2].operationKey, isNot(base[2].operationKey));
      expect(v2[2].digest, isNot(base[2].digest));
      expect(v2[2].stableSourceId, 'weekly-report@2');
    });

    test('artifact digest ignores transport attachment and inline bytes', () {
      final a = _artifact(attachmentId: 'att-1', text: 'same');
      final b = _artifact(attachmentId: 'att-2', text: 'same', sourceId: 'dsh-9');
      expect(a.digest, b.digest);
      expect(a.contentBase64, b.contentBase64);
      final changed = _artifact(attachmentId: 'att-1', text: 'changed');
      expect(a.digest, isNot(changed.digest));
    });

    test('clientMsgId is deterministic for an operation key', () {
      final key = _ops(_turn()).first.operationKey;
      expect(
        officialWritebackClientMsgIdForOperation(key),
        officialWritebackClientMsgIdForOperation(key),
      );
      expect(
        officialWritebackClientMsgIdForOperation(key).length <= 64,
        isTrue,
      );
    });
  });

  group('turn parsing and validation', () {
    test('B1 sample shape parses to an answer-only turn', () {
      final turn = OfficialWritebackTurn.fromResult('src1', {'text': 'example'});
      expect(turn.turnKey, 'src1');
      expect(turn.answer, 'example');
      expect(turn.question, isNull);
      expect(turn.answerStableSourceId, 'src1:answer');
      final wire = turn.toJson();
      expect(wire['answer'], {'text': 'example', 'sourceId': 'src1:answer'});
      expect(OfficialWritebackTurn.fromJson(wire).turnKey, 'src1');
    });

    test('question, artifacts and timestamps round-trip', () {
      final turn = _turn(occurredAtMs: 1000);
      final json = turn.toJson();
      final back = OfficialWritebackTurn.fromJson(json);
      expect(back.turnKey, turn.turnKey);
      expect(back.question, turn.question);
      expect(back.answer, turn.answer);
      expect(back.artifacts.single.artifactId, 'weekly-report');
      expect(back.occurredAtMs, 1000);
    });

    test('invalid artifacts and turns are rejected', () {
      expect(
        () => OfficialWritebackArtifact(
          artifactId: 'bad id with spaces',
          version: 1,
          name: 'n',
          mime: 'm',
        ).validate(),
        throwsFormatException,
      );
      expect(
        () => _artifact(version: 1, baseVersion: 1).validate(),
        throwsFormatException,
      );
      expect(
        () => _artifact(version: 3, baseVersion: 1).validate(),
        throwsFormatException,
      );
      expect(
        () => _turn(question: null, answer: null, artifacts: const []).validate(),
        throwsFormatException,
      );
      expect(
        () => _turn(artifacts: [_artifact(), _artifact()]).validate(),
        throwsFormatException,
      );
      expect(
        () => OfficialWritebackTurn.fromResult('src1', {'turnKey': ''}),
        throwsFormatException,
      );
      expect(
        () => OfficialWritebackArtifact(
          artifactId: 'a',
          version: 1,
          name: 'n',
          mime: 'm',
          contentBase64: '!!!not base64',
        ).validate(),
        throwsFormatException,
      );
    });
  });

  group('planOfficialWriteback', () {
    test('standalone defaults to no write-back', () {
      final plan = planOfficialWriteback(
        request: _request(target: OfficialWritebackTarget.standalone),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.noWriteback);
      expect(plan.operations, isEmpty);
      expect(plan.code, 'standalone');
    });

    test('revoked, unbound and stale generation are rejected', () {
      final revoked = planOfficialWriteback(
        request: _request(),
        state: const OfficialWritebackState(revoked: true),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(revoked.code, 'revoked');
      final unbound = planOfficialWriteback(
        request: _request(),
        state: const OfficialWritebackState(),
        bound: false,
        authorized: true,
        nowMs: 1000,
      );
      expect(unbound.code, 'not_bound');
      final stale = planOfficialWriteback(
        request: _request(sessionGeneration: 3),
        state: const OfficialWritebackState(retiredGeneration: 3),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(stale.code, 'stale_generation');
      final fresh = planOfficialWriteback(
        request: _request(sessionGeneration: 4),
        state: const OfficialWritebackState(retiredGeneration: 3),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(fresh.action, OfficialWritebackPlanAction.write);
      // Replaying an already committed turn never creates a new write, even
      // under a retired generation: it returns the original receipts.
      final ops = _ops(_turn());
      final committed = <String, OfficialWritebackReceipt>{
        for (var i = 0; i < ops.length; i++)
          ops[i].operationKey: OfficialWritebackReceipt(
            operationKey: ops[i].operationKey,
            part: ops[i].part,
            messageId: 'msg-$i',
            conversationId: _conversation,
            seq: 10 + i,
            stableSourceId: ops[i].stableSourceId,
            turnKey: ops[i].turnKey,
            digest: ops[i].digest,
            sentAt: '2026-12-18T00:00:00Z',
          ),
      };
      final replay = planOfficialWriteback(
        request: _request(sessionGeneration: 3),
        state: OfficialWritebackState(
          receipts: committed,
          retiredGeneration: 3,
          revoked: true,
        ),
        bound: false,
        authorized: true,
        nowMs: 1000,
      );
      expect(replay.action, OfficialWritebackPlanAction.duplicate);
      expect(replay.existingReceipts.length, 3);
      // A revoked binding cannot create a new part even for a known turn.
      final partial = Map<String, OfficialWritebackReceipt>.of(committed)
        ..remove(ops[0].operationKey);
      final revokedNew = planOfficialWriteback(
        request: _request(),
        state: OfficialWritebackState(receipts: partial, revoked: true),
        bound: true,
        authorized: false,
        nowMs: 1000,
      );
      expect(revokedNew.code, 'revoked');
    });

    test('bound turn writes question, answer and artifact in order', () {
      final plan = planOfficialWriteback(
        request: _request(),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.write);
      expect(plan.operations.length, 3);
      expect(plan.operations.first.part, OfficialWritebackPart.question);
      expect(plan.operations[1].part, OfficialWritebackPart.answer);
      expect(plan.operations.last.part, OfficialWritebackPart.artifact);
      expect(plan.existingReceipts, isEmpty);
    });

    test('committed same digest is reused; mixed writes keep other parts', () {
      final ops = _ops(_turn());
      final answerReceipt = OfficialWritebackReceipt(
        operationKey: ops[1].operationKey,
        part: OfficialWritebackPart.answer,
        messageId: 'msg-answer',
        conversationId: _conversation,
        seq: 11,
        stableSourceId: ops[1].stableSourceId,
        turnKey: ops[1].turnKey,
        digest: ops[1].digest,
        sentAt: '2026-12-18T00:00:00Z',
        duplicate: true,
      );
      final state = OfficialWritebackState(
        receipts: {ops[1].operationKey: answerReceipt},
      );
      final plan = planOfficialWriteback(
        request: _request(),
        state: state,
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.write);
      expect(plan.operations.length, 2);
      expect(plan.operations[0].part, OfficialWritebackPart.question);
      expect(plan.operations[1].part, OfficialWritebackPart.artifact);
      expect(plan.existingReceipts.single.messageId, 'msg-answer');
    });

    test('all parts committed is a pure duplicate', () {
      final ops = _ops(_turn());
      final receipts = <String, OfficialWritebackReceipt>{
        for (var i = 0; i < ops.length; i++)
          ops[i].operationKey: OfficialWritebackReceipt(
            operationKey: ops[i].operationKey,
            part: ops[i].part,
            messageId: 'msg-$i',
            conversationId: _conversation,
            seq: 10 + i,
            stableSourceId: ops[i].stableSourceId,
            turnKey: ops[i].turnKey,
            digest: ops[i].digest,
            sentAt: '2026-12-18T00:00:00Z',
            duplicate: true,
          ),
      };
      final plan = planOfficialWriteback(
        request: _request(),
        state: OfficialWritebackState(receipts: receipts),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.duplicate);
      expect(plan.operations, isEmpty);
      expect(plan.existingReceipts.length, 3);
    });

    test('same key different digest is a conflict', () {
      final ops = _ops(_turn());
      final state = OfficialWritebackState(
        receipts: {
          ops[0].operationKey: OfficialWritebackReceipt(
            operationKey: ops[0].operationKey,
            part: ops[0].part,
            messageId: 'msg-q',
            conversationId: _conversation,
            seq: 10,
            stableSourceId: ops[0].stableSourceId,
            turnKey: ops[0].turnKey,
            digest: 'different-digest',
            sentAt: '2026-12-18T00:00:00Z',
          ),
        },
      );
      final plan = planOfficialWriteback(
        request: _request(),
        state: state,
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.rejected);
      expect(plan.code, 'conflict');
    });

    test('artifact version rules create v1→v2 and reject stale bases', () {
      final v1 = planOfficialWriteback(
        request: _request(),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(v1.action, OfficialWritebackPlanAction.write);
      final v2 = planOfficialWriteback(
        request: _request(
          turn: _turn(artifacts: [_artifact(version: 2, baseVersion: 1)]),
        ),
        state: const OfficialWritebackState(artifactVersions: {'weekly-report': 1}),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(v2.action, OfficialWritebackPlanAction.write);
      final v1Again = planOfficialWriteback(
        request: _request(),
        state: const OfficialWritebackState(artifactVersions: {'weekly-report': 1}),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(v1Again.code, 'artifact_version_conflict');
      final staleBase = planOfficialWriteback(
        request: _request(
          turn: _turn(artifacts: [_artifact(version: 2, baseVersion: 1)]),
        ),
        state: const OfficialWritebackState(artifactVersions: {'weekly-report': 2}),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(staleBase.code, 'artifact_version_conflict');
    });

    test('same text with a different stable source ID is not deduplicated', () {
      final a = _ops(_turn());
      final b = _ops(
        OfficialWritebackTurn(
          turnKey: 'turn-2',
          question: '帮我写本周周报',
          answer: '周报已生成',
          artifacts: [_artifact()],
        ),
      );
      expect(a[0].operationKey, isNot(b[0].operationKey));
      expect(a[0].digest, b[0].digest);
    });
  });

  group('preview approval', () {
    OfficialWritebackPreview preview() => buildOfficialWritebackPreview(
      request: _request(target: OfficialWritebackTarget.group, targetId: 'grp-1'),
      nowMs: 10000,
    );

    test('group share without approval needs preview', () {
      final plan = planOfficialWriteback(
        request: _request(target: OfficialWritebackTarget.group, targetId: 'grp-1'),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        nowMs: 10000,
      );
      expect(plan.action, OfficialWritebackPlanAction.needsPreview);
      expect(plan.preview, isNotNull);
      expect(plan.preview!.targetId, 'grp-1');
      expect(plan.preview!.expiresAtMs - plan.preview!.createdAtMs, 120000);
      expect(plan.preview!.artifactSummaries.single, contains('项目周报.rtf'));
      expect(plan.preview!.artifactSummaries.single, contains('v1'));
    });

    test('long preview text is bounded to 280 runes', () {
      final long = '字' * 400;
      final turn = _turn(question: long, answer: long);
      final preview = buildOfficialWritebackPreview(
        request: _request(
          target: OfficialWritebackTarget.group,
          targetId: 'grp-1',
          turn: turn,
        ),
        nowMs: 1000,
      );
      expect(preview.questionPreview.runes.length, 280);
      expect(preview.answerPreview.runes.length, 280);
      expect(preview.questionTruncated, isTrue);
      expect(preview.answerTruncated, isTrue);
    });

    test('valid owner approval allows the write; invalid approvals do not', () {
      final pv = preview();
      var approval = requestOfficialPreviewApproval(
        preview: pv,
        approvalId: 'ap-1',
        ownerAccountId: _owner,
        nowMs: 10000,
      );
      expect(approval.isPending, isTrue);
      expect(
        () => decideOfficialPreviewApproval(
          approval,
          actorId: 'other-user',
          decision: 'once',
          nowMs: 10000,
        ),
        throwsFormatException,
      );
      approval = decideOfficialPreviewApproval(
        approval,
        actorId: _owner,
        decision: 'once',
        nowMs: 10000,
      );
      expect(approval.isApproved, isTrue);
      expect(
        decideOfficialPreviewApproval(
          approval,
          actorId: _owner,
          decision: 'once',
          nowMs: 10000,
        ).approvalId,
        'ap-1',
      );
      expect(
        () => decideOfficialPreviewApproval(
          approval,
          actorId: _owner,
          decision: 'deny',
          nowMs: 10000,
        ),
        throwsFormatException,
      );
      final plan = planOfficialWriteback(
        request: _request(target: OfficialWritebackTarget.group, targetId: 'grp-1'),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        approval: approval,
        nowMs: 10000,
      );
      expect(plan.action, OfficialWritebackPlanAction.write);
      expect(plan.approval!.approvalId, 'ap-1');
      final consumed = consumeOfficialPreviewApproval(
        approval,
        preview: pv,
        nowMs: 10000,
      );
      expect(consumed.usedAtMs, 10000);
      expect(
        officialPreviewApprovalValid(consumed, preview: pv, nowMs: 10000),
        isFalse,
      );
      expect(
        () => consumeOfficialPreviewApproval(
          consumed,
          preview: pv,
          nowMs: 10000,
        ),
        throwsFormatException,
      );
    });

    test('denied, expired, changed target and changed content require preview', () {
      final pv = preview();
      final denied = decideOfficialPreviewApproval(
        requestOfficialPreviewApproval(
          preview: pv,
          approvalId: 'ap-2',
          ownerAccountId: _owner,
          nowMs: 10000,
        ),
        actorId: _owner,
        decision: 'deny',
        nowMs: 10000,
      );
      expect(officialPreviewApprovalValid(denied, preview: pv, nowMs: 10000), isFalse);
      expect(
        () => decideOfficialPreviewApproval(
          denied,
          actorId: _owner,
          decision: 'once',
          nowMs: 10000,
        ),
        throwsFormatException,
      );
      final expired = requestOfficialPreviewApproval(
        preview: pv,
        approvalId: 'ap-3',
        ownerAccountId: _owner,
        nowMs: 10000,
      );
      expect(
        () => decideOfficialPreviewApproval(
          expired,
          actorId: _owner,
          decision: 'once',
          nowMs: 10000 + 120001,
        ),
        throwsFormatException,
      );
      final otherTarget = buildOfficialWritebackPreview(
        request: _request(target: OfficialWritebackTarget.group, targetId: 'grp-2'),
        nowMs: 10000,
      );
      expect(otherTarget.previewKey, isNot(pv.previewKey));
      final otherContent = buildOfficialWritebackPreview(
        request: _request(
          target: OfficialWritebackTarget.group,
          targetId: 'grp-1',
          turn: _turn(answer: '另一份答复'),
        ),
        nowMs: 10000,
      );
      expect(otherContent.contentDigest, isNot(pv.contentDigest));
      expect(
        () => buildOfficialWritebackPreview(
          request: _request(target: OfficialWritebackTarget.group),
          nowMs: 1000,
        ),
        throwsFormatException,
      );
      expect(
        () => buildOfficialWritebackPreview(
          request: _request(target: OfficialWritebackTarget.group, targetId: 'grp-1'),
          nowMs: 1000,
          ttlMs: 120001,
        ),
        throwsFormatException,
      );
    });

    test('private share needs no target id but still needs approval', () {
      final pv = buildOfficialWritebackPreview(
        request: _request(target: OfficialWritebackTarget.privateShare),
        nowMs: 1000,
      );
      expect(pv.targetId, '');
      final plan = planOfficialWriteback(
        request: _request(target: OfficialWritebackTarget.privateShare),
        state: const OfficialWritebackState(),
        bound: true,
        authorized: true,
        nowMs: 1000,
      );
      expect(plan.action, OfficialWritebackPlanAction.needsPreview);
    });
  });

  group('writeback source records', () {
    test('match officialSessionSourceRecords digests for the same turn', () {
      const artifacts = <OfficialHistoryArtifact>[
        OfficialHistoryArtifact(
          attachmentId: 'att-ai-1',
          artifactId: 'weekly-report',
          version: 2,
          name: '项目周报.rtf',
          mime: 'application/rtf',
          accessible: true,
        ),
      ];
      final selection = selectOfficialHistoryTurns(
        messages: <OfficialHistorySourceMessage>[
          const OfficialHistorySourceMessage(
            messageId: 'q-msg',
            seq: 20,
            revision: 0,
            role: OfficialHistoryRole.user,
            senderId: _owner,
            text: '第二页改表格',
            atUtcMs: 1790000000000,
          ),
          const OfficialHistorySourceMessage(
            messageId: 'a-msg',
            seq: 21,
            revision: 0,
            role: OfficialHistoryRole.assistant,
            senderId: _aiAccount,
            text: '已把第二页改为表格',
            atUtcMs: 1790000001000,
            replyToMessageId: 'q-msg',
            artifacts: artifacts,
          ),
        ],
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        conversationId: _conversation,
        cutoffSeq: 22,
        sourceRevision: 0,
        firstVisibleSeq: 1,
      );
      final expected = officialSessionSourceRecords(selection);
      final actual = officialWritebackSourceRecords(
        userMessageId: 'q-msg',
        userSeq: 20,
        userText: '第二页改表格',
        userSenderId: _owner,
        userAtUtcMs: 1790000000000,
        assistantMessageId: 'a-msg',
        assistantSeq: 21,
        assistantText: '已把第二页改为表格',
        assistantSenderId: _aiAccount,
        assistantAtUtcMs: 1790000001000,
        artifacts: artifacts,
      );
      expect(actual.length, expected.length);
      for (var i = 0; i < actual.length; i++) {
        expect(actual[i].messageId, expected[i].messageId);
        expect(actual[i].seq, expected[i].seq);
        expect(actual[i].revision, expected[i].revision);
        expect(actual[i].role, expected[i].role);
        expect(actual[i].digest, expected[i].digest);
      }
      expect(
        () => officialWritebackSourceRecords(
          userMessageId: 'same',
          userSeq: 1,
          userText: 'q',
          userSenderId: _owner,
          userAtUtcMs: null,
          assistantMessageId: 'same',
          assistantSeq: 2,
          assistantText: 'a',
          assistantSenderId: _aiAccount,
          assistantAtUtcMs: null,
          artifacts: const [],
        ),
        throwsFormatException,
      );
      expect(
        () => officialWritebackSourceRecords(
          userMessageId: 'q',
          userSeq: 2,
          userText: 'q',
          userSenderId: _owner,
          userAtUtcMs: null,
          assistantMessageId: 'a',
          assistantSeq: 2,
          assistantText: 'a',
          assistantSenderId: _aiAccount,
          assistantAtUtcMs: null,
          artifacts: const [],
        ),
        throwsFormatException,
      );
    });
  });

  group('retry policy', () {
    test('transient uses 2 × attempt² backoff and stops at five', () {
      expect(
        planOfficialWritebackRetry(
          attempts: 1,
          kind: OfficialWritebackFailureKind.transient,
        ).delaySeconds,
        2,
      );
      expect(
        planOfficialWritebackRetry(
          attempts: 2,
          kind: OfficialWritebackFailureKind.transient,
        ).delaySeconds,
        8,
      );
      expect(
        planOfficialWritebackRetry(
          attempts: 3,
          kind: OfficialWritebackFailureKind.transient,
        ).delaySeconds,
        18,
      );
      expect(
        planOfficialWritebackRetry(
          attempts: 4,
          kind: OfficialWritebackFailureKind.transient,
        ).delaySeconds,
        32,
      );
      final exhausted = planOfficialWritebackRetry(
        attempts: 5,
        kind: OfficialWritebackFailureKind.transient,
      );
      expect(exhausted.retry, isFalse);
      expect(exhausted.code, 'retry_exhausted');
    });

    test('unknown reconciles first and permanent/stale/revoked stop', () {
      final unknown = planOfficialWritebackRetry(
        attempts: 1,
        kind: OfficialWritebackFailureKind.unknown,
      );
      expect(unknown.retry, isTrue);
      expect(unknown.reconcileFirst, isTrue);
      expect(unknown.delaySeconds, 2);
      final unknownStop = planOfficialWritebackRetry(
        attempts: 5,
        kind: OfficialWritebackFailureKind.unknown,
      );
      expect(unknownStop.retry, isFalse);
      expect(unknownStop.code, 'reconcile_required');
      for (final kind in [
        OfficialWritebackFailureKind.permanent,
        OfficialWritebackFailureKind.stale,
        OfficialWritebackFailureKind.revoked,
      ]) {
        final decision = planOfficialWritebackRetry(attempts: 1, kind: kind);
        expect(decision.retry, isFalse);
      }
    });
  });

  group('receipt wire model', () {
    test('turn receipt round-trips and validates artifact fields', () {
      final ops = _ops(_turn());
      final receipt = OfficialWritebackTurnReceipt(
        turnKey: 'turn-1',
        conversationId: _conversation,
        duplicate: true,
        receipts: [
          OfficialWritebackReceipt(
            operationKey: ops[0].operationKey,
            part: OfficialWritebackPart.question,
            messageId: 'msg-q',
            conversationId: _conversation,
            seq: 12,
            stableSourceId: ops[0].stableSourceId,
            turnKey: 'turn-1',
            digest: ops[0].digest,
            sentAt: '2026-12-18T00:00:00Z',
          ),
          OfficialWritebackReceipt(
            operationKey: ops[2].operationKey,
            part: OfficialWritebackPart.artifact,
            messageId: 'msg-f',
            conversationId: _conversation,
            seq: 13,
            stableSourceId: ops[2].stableSourceId,
            turnKey: 'turn-1',
            digest: ops[2].digest,
            sentAt: '2026-12-18T00:00:00Z',
            artifactId: 'weekly-report',
            artifactVersion: 1,
            attachmentId: 'att-ai-1',
            name: '项目周报.rtf',
            mime: 'application/rtf',
            size: 123,
            artifactState: 'available',
            duplicate: true,
          ),
        ],
      );
      final back = OfficialWritebackTurnReceipt.fromJson(receipt.toJson());
      expect(back.duplicate, isTrue);
      expect(back.receipts.length, 2);
      expect(back.receipts[1].attachmentId, 'att-ai-1');
      expect(back.receiptFor(OfficialWritebackPart.question)!.messageId, 'msg-q');
      expect(
        () => OfficialWritebackReceipt.fromJson({
          'operationKey': 'wb_x',
          'part': 'artifact',
          'messageId': 'm',
          'conversationId': 'c',
          'seq': 1,
          'stableSourceId': 's',
          'turnKey': 't',
          'digest': 'd',
          'sentAt': '2026-12-18T00:00:00Z',
        }),
        throwsFormatException,
      );
    });
  });
}
