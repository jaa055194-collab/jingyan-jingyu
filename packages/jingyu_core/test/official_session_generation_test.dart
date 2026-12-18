// R3/G3b PR2 core tests: generation rules (reuse/append/rebuild/blocked).
//
// Pure Dart: synthetic selections, binding stamps and history states only. No
// host, DSH runtime, driver, DOM or persona text is involved.

import 'package:jingyu_core/official_session.dart';
import 'package:test/test.dart';

const String _owner = 'owner-1';
const String _aiProfile = 'ai-profile-1';
const String _aiAccount = 'ai-account-1';
const String _conversation = 'conv-1';
const String _digest =
    'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

OfficialSessionBindingStamp _stamp({
  String owner = _owner,
  String aiProfile = _aiProfile,
  String aiAccount = _aiAccount,
  String conversation = _conversation,
  int personaVersion = 1,
  int authGeneration = 1,
  String bindingDigest = _digest,
}) => OfficialSessionBindingStamp(
  ownerAccountId: owner,
  aiProfileId: aiProfile,
  aiAccountId: aiAccount,
  conversationId: conversation,
  personaVersion: personaVersion,
  authGeneration: authGeneration,
  bindingDigest: bindingDigest,
);

class _T {
  const _T({
    this.userId,
    this.aiId,
    this.userText = '问题',
    this.aiText = '回答',
    this.aiRevision = 0,
    this.artifacts = const <OfficialHistoryArtifact>[],
  });

  final String? userId;
  final String? aiId;
  final String userText;
  final String aiText;
  final int aiRevision;
  final List<OfficialHistoryArtifact> artifacts;
}

OfficialHistorySelection _selectRows(
  List<OfficialHistorySourceMessage> rows, {
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
}) => selectOfficialHistoryTurns(
  messages: rows,
  ownerAccountId: _owner,
  aiProfileId: _aiProfile,
  aiAccountId: _aiAccount,
  conversationId: _conversation,
  cutoffSeq: cutoffSeq,
  sourceRevision: sourceRevision,
  firstVisibleSeq: firstVisibleSeq,
);

OfficialHistorySelection _selection(
  List<_T> turns, {
  int? cutoffSeq,
  int? sourceRevision,
  int? firstVisibleSeq,
}) {
  final rows = <OfficialHistorySourceMessage>[];
  var seq = 1;
  for (var i = 0; i < turns.length; i++) {
    final turn = turns[i];
    final userSeq = seq++;
    final aiSeq = seq++;
    rows.add(
      OfficialHistorySourceMessage(
        messageId: turn.userId ?? 'u$i',
        seq: userSeq,
        revision: 0,
        role: OfficialHistoryRole.user,
        senderId: _owner,
        text: turn.userText,
        atUtcMs: 1790000000000 + i * 2000,
      ),
    );
    rows.add(
      OfficialHistorySourceMessage(
        messageId: turn.aiId ?? 'a$i',
        seq: aiSeq,
        revision: turn.aiRevision,
        role: OfficialHistoryRole.assistant,
        senderId: _aiAccount,
        text: turn.aiText,
        atUtcMs: 1790000001000 + i * 2000,
        replyToMessageId: turn.userId ?? 'u$i',
        artifacts: turn.artifacts,
      ),
    );
  }
  return _selectRows(
    rows,
    cutoffSeq: cutoffSeq ?? (rows.isEmpty ? 0 : seq),
    sourceRevision: sourceRevision,
    firstVisibleSeq: firstVisibleSeq,
  );
}

OfficialSessionHistoryState _history(
  OfficialHistorySelection selection, {
  String sessionId = 'dsh-session-1',
  int sessionGeneration = 1,
  int expectedBoundary = 40,
  String seedDigest = 'seed-digest-1',
}) => OfficialSessionHistoryState(
  sessionId: sessionId,
  sessionGeneration: sessionGeneration,
  expectedBoundary: expectedBoundary,
  sourceCutoffSeq: selection.sourceCutoffSeq,
  sourceRevision: selection.sourceRevision,
  firstVisibleSeq: selection.firstVisibleSeq,
  seedDigest: seedDigest,
  sources: officialSessionSourceRecords(selection),
);

const OfficialHistoryArtifact _artifactAccessible = OfficialHistoryArtifact(
  attachmentId: 'att-1',
  artifactId: 'art-1',
  version: 2,
  name: 'report.pdf',
  mime: 'application/pdf',
  accessible: true,
  refId: 'ref-a',
);

OfficialSessionChangePlan _plan({
  OfficialSessionBindingStamp? mappedBinding,
  OfficialSessionHistoryState? mappedHistory,
  required OfficialHistorySelection current,
  OfficialSessionBindingStamp? currentBinding,
  bool appendSupported = false,
  bool bindingAuthorized = true,
  bool mappingUsable = true,
}) => planOfficialSessionChange(
  mappedBinding: mappedBinding,
  mappedHistory: mappedHistory,
  current: current,
  currentBinding: currentBinding ?? _stamp(),
  appendSupported: appendSupported,
  bindingAuthorized: bindingAuthorized,
  mappingUsable: mappingUsable,
);

void main() {
  group('source records', () {
    test('identity is the source ID only: same text with different IDs stays twice', () {
      final selection = _selection(const <_T>[
        _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
        _T(userId: 'u-same-2', aiId: 'a-same-2', userText: '同一句', aiText: '同一答'),
      ]);
      final records = officialSessionSourceRecords(selection);
      expect(selection.turnCount, 2);
      expect(records, hasLength(4));
      expect(
        records.map((record) => record.messageId),
        <String>['u-same-1', 'a-same-1', 'u-same-2', 'a-same-2'],
      );
      // Both turns keep the same text; no text-based dedup collapsed them.
      expect(selection.turns[0].userText, selection.turns[1].userText);
      expect(selection.turns[0].assistantText, selection.turns[1].assistantText);
      expect(selection.turns[0].userMessageId, isNot(selection.turns[1].userMessageId));
      // Digests are content+time digests used only for change detection and
      // need not match across different timestamps.
      expect(records.first.digest, isNot(records.last.digest));
    });

    test('repeated sync of the same source ID is deduplicated and idempotent', () {
      final rows = <OfficialHistorySourceMessage>[
        OfficialHistorySourceMessage(
          messageId: 'u0',
          seq: 1,
          revision: 0,
          role: OfficialHistoryRole.user,
          senderId: _owner,
          text: 'q',
        ),
        OfficialHistorySourceMessage(
          messageId: 'u0',
          seq: 1,
          revision: 0,
          role: OfficialHistoryRole.user,
          senderId: _owner,
          text: 'q',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 2,
          revision: 0,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'a',
          replyToMessageId: 'u0',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 2,
          revision: 0,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'a',
          replyToMessageId: 'u0',
        ),
      ];
      final selection = _selectRows(rows, cutoffSeq: 3);
      expect(selection.turnCount, 1);
      expect(selection.skippedDuplicates, 2);
      expect(officialSessionSourceRecords(selection), hasLength(2));
    });

    test('a changed revision wins for the same source ID', () {
      final rows = <OfficialHistorySourceMessage>[
        OfficialHistorySourceMessage(
          messageId: 'u0',
          seq: 1,
          revision: 0,
          role: OfficialHistoryRole.user,
          senderId: _owner,
          text: 'q',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 2,
          revision: 0,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'old',
          replyToMessageId: 'u0',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 2,
          revision: 3,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'new',
          replyToMessageId: 'u0',
        ),
      ];
      final selection = _selectRows(rows, cutoffSeq: 3);
      expect(selection.turnCount, 1);
      expect(selection.turns.single.assistantText, 'new');
      expect(selection.turns.single.assistantRevision, 3);
    });
  });

  group('plan reuse / append / rebuild', () {
    test('no previous mapping plans an initial rebuild', () {
      final selection = _selection(const <_T>[_T(), _T()]);
      final plan = _plan(current: selection);
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.initial);
      expect(plan.addedTurnCount, 2);
      expect(plan.retiresOldGeneration, isTrue);
    });

    test('an unchanged selection is reused', () {
      final selection = _selection(const <_T>[_T(), _T()]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(selection),
        current: selection,
      );
      expect(plan.action, OfficialSessionChangeAction.reuse);
      expect(plan.reason, OfficialSessionChangeReason.unchanged);
      expect(plan.addedTurnCount, 0);
      expect(plan.retiresOldGeneration, isFalse);
    });

    test('watermark-only movement with the same selected turns still reuses', () {
      final mapped = _selection(
        const <_T>[_T()],
        cutoffSeq: 3,
        sourceRevision: 1,
      );
      final current = _selection(
        const <_T>[_T()],
        cutoffSeq: 9,
        sourceRevision: 5,
      );
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
      );
      expect(plan.action, OfficialSessionChangeAction.reuse);
    });

    test('appended complete turns plan append only when the driver supports it', () {
      final mapped = _selection(const <_T>[_T()]);
      final current = _selection(const <_T>[_T(), _T()]);
      final supported = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(supported.action, OfficialSessionChangeAction.append);
      expect(supported.reason, OfficialSessionChangeReason.sourceAdded);
      expect(supported.addedTurnCount, 1);
      expect(supported.retiresOldGeneration, isFalse);

      final unsupported = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
      );
      expect(unsupported.action, OfficialSessionChangeAction.rebuild);
      expect(unsupported.reason, OfficialSessionChangeReason.appendUnsupported);
      expect(unsupported.retiresOldGeneration, isTrue);
    });

    test('an append rejected by the driver must rebuild, never pretend', () {
      final current = _selection(const <_T>[_T(), _T()]);
      final plan = rebuildAfterAppendRejected(current);
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.appendRejected);
      expect(plan.addedTurnCount, 2);
    });

    test('same text with new source IDs after a prefix appends both', () {
      final first = _selection(const <_T>[
        _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
      ]);
      final second = _selection(const <_T>[
        _T(userId: 'u-same-1', aiId: 'a-same-1', userText: '同一句', aiText: '同一答'),
        _T(userId: 'u-same-2', aiId: 'a-same-2', userText: '同一句', aiText: '同一答'),
      ]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(first),
        current: second,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.append);
      expect(plan.addedTurnCount, 1);
      expect(plan.sourceCount, 4);
    });

    test('an old source disappearing forces a rebuild (edit/recall/delete)', () {
      final mapped = _selection(const <_T>[_T(), _T(), _T()]);
      // The trailing turn is edited/recalled and PR1 selection omits it; the
      // host snapshot head (cutoff) stays at the same seq because recall keeps seq.
      final current = _selection(const <_T>[_T(), _T()], cutoffSeq: 7);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.sourceRemoved);
      expect(plan.retiresOldGeneration, isTrue);
    });

    test('a recalled trailing turn whose cutoff also shrinks still rebuilds', () {
      final mapped = _selection(const <_T>[_T(), _T(), _T()]);
      final current = _selection(const <_T>[_T(), _T()]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.retiresOldGeneration, isTrue);
    });

    test('an edited old source whose ID stays but revision changed rebuilds', () {
      final mapped = _selection(const <_T>[_T()]);
      final current = _selection(const <_T>[_T(aiRevision: 2)]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.sourceRevisionChanged);
    });

    test('changed text with the same ID/revision still rebuilds via digest', () {
      final mapped = _selection(const <_T>[_T(aiText: '旧回答')]);
      final current = _selection(const <_T>[_T(aiText: '新回答')]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.sourceContentChanged);
    });

    test('a changed source seq rebuilds', () {
      final mappedRows = <OfficialHistorySourceMessage>[
        OfficialHistorySourceMessage(
          messageId: 'u0',
          seq: 1,
          revision: 0,
          role: OfficialHistoryRole.user,
          senderId: _owner,
          text: 'q',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 2,
          revision: 0,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'a',
          replyToMessageId: 'u0',
        ),
      ];
      final currentRows = <OfficialHistorySourceMessage>[
        OfficialHistorySourceMessage(
          messageId: 'u0',
          seq: 5,
          revision: 0,
          role: OfficialHistoryRole.user,
          senderId: _owner,
          text: 'q',
        ),
        OfficialHistorySourceMessage(
          messageId: 'a0',
          seq: 6,
          revision: 0,
          role: OfficialHistoryRole.assistant,
          senderId: _aiAccount,
          text: 'a',
          replyToMessageId: 'u0',
        ),
      ];
      final mapped = _selectRows(mappedRows, cutoffSeq: 3);
      final current = _selectRows(currentRows, cutoffSeq: 7);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.sourceSeqChanged);
    });

    test('reordered sources are not appended', () {
      final mapped = _selection(const <_T>[
        _T(userId: 'u00', aiId: 'a00'),
        _T(userId: 'u01', aiId: 'a01'),
      ]);
      final reordered = _selection(const <_T>[
        _T(userId: 'u01', aiId: 'a01'),
        _T(userId: 'u00', aiId: 'a00'),
      ]);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: reordered,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.sourceReordered);
    });

    test('a changed visibility floor rebuilds even with the same prefix', () {
      final mapped = _selection(const <_T>[_T(), _T()]);
      final current = _selection(
        const <_T>[_T(), _T(), _T()],
        firstVisibleSeq: 3,
      );
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.floorChanged);
    });

    test('a rewound source cutoff rebuilds', () {
      final mapped = _selection(const <_T>[_T(), _T()], cutoffSeq: 10);
      final current = _selection(const <_T>[_T(), _T()], cutoffSeq: 5);
      final plan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: current,
        appendSupported: true,
      );
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.cutoffRewound);
    });

    test('artifact accessibility or version changes rebuild; read-ref-only churn does not', () {
      final artifact = OfficialHistoryArtifact(
        attachmentId: _artifactAccessible.attachmentId,
        artifactId: _artifactAccessible.artifactId,
        version: _artifactAccessible.version,
        name: _artifactAccessible.name,
        mime: _artifactAccessible.mime,
        accessible: true,
        refId: 'ref-a',
      );
      final mapped = _selection(<_T>[_T(artifacts: <OfficialHistoryArtifact>[artifact])]);
      final sameHistoryNewRef = _selection(<_T>[
        _T(
          artifacts: <OfficialHistoryArtifact>[
            OfficialHistoryArtifact(
              attachmentId: artifact.attachmentId,
              artifactId: artifact.artifactId,
              version: artifact.version,
              name: artifact.name,
              mime: artifact.mime,
              accessible: true,
              refId: 'ref-b',
            ),
          ],
        ),
      ]);
      expect(
        _plan(
          mappedBinding: _stamp(),
          mappedHistory: _history(mapped),
          current: sameHistoryNewRef,
        ).action,
        OfficialSessionChangeAction.reuse,
      );

      final revoked = _selection(<_T>[
        _T(
          artifacts: <OfficialHistoryArtifact>[
            OfficialHistoryArtifact(
              attachmentId: artifact.attachmentId,
              artifactId: artifact.artifactId,
              version: artifact.version,
              name: artifact.name,
              mime: artifact.mime,
              accessible: false,
              refId: 'ref-b',
            ),
          ],
        ),
      ]);
      final revokedPlan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: revoked,
      );
      expect(revokedPlan.action, OfficialSessionChangeAction.rebuild);
      expect(revokedPlan.reason, OfficialSessionChangeReason.sourceContentChanged);

      final newVersion = _selection(<_T>[
        _T(
          artifacts: <OfficialHistoryArtifact>[
            OfficialHistoryArtifact(
              attachmentId: artifact.attachmentId,
              artifactId: artifact.artifactId,
              version: 3,
              name: artifact.name,
              mime: artifact.mime,
              accessible: true,
              refId: 'ref-b',
            ),
          ],
        ),
      ]);
      final versionPlan = _plan(
        mappedBinding: _stamp(),
        mappedHistory: _history(mapped),
        current: newVersion,
      );
      expect(versionPlan.action, OfficialSessionChangeAction.rebuild);
      expect(versionPlan.reason, OfficialSessionChangeReason.sourceContentChanged);
    });
  });

  group('binding / authorization fence', () {
    final selection = _selection(const <_T>[_T()]);
    final history = _history(selection);

    OfficialSessionChangePlan blockedBy(
      OfficialSessionBindingStamp current, {
      bool bindingAuthorized = true,
      bool mappingUsable = true,
    }) => _plan(
      mappedBinding: _stamp(),
      mappedHistory: history,
      current: selection,
      currentBinding: current,
      appendSupported: true,
      bindingAuthorized: bindingAuthorized,
      mappingUsable: mappingUsable,
    );

    test('revoked authorization blocks the old generation', () {
      final plan = blockedBy(_stamp(), bindingAuthorized: false);
      expect(plan.action, OfficialSessionChangeAction.blocked);
      expect(plan.reason, OfficialSessionChangeReason.revoked);
      expect(plan.retiresOldGeneration, isTrue);
    });

    test('auth/persona/binding changes block the old generation', () {
      expect(blockedBy(_stamp(authGeneration: 2)).reason,
          OfficialSessionChangeReason.authChanged);
      expect(blockedBy(_stamp(personaVersion: 2)).reason,
          OfficialSessionChangeReason.personaChanged);
      expect(blockedBy(_stamp(bindingDigest: 'c' * 64)).reason,
          OfficialSessionChangeReason.bindingChanged);
    });

    test('account, AI and conversation changes block reuse', () {
      expect(blockedBy(_stamp(owner: 'owner-2')).reason,
          OfficialSessionChangeReason.accountChanged);
      expect(blockedBy(_stamp(aiProfile: 'profile-2')).reason,
          OfficialSessionChangeReason.aiChanged);
      expect(blockedBy(_stamp(aiAccount: 'ai-2')).reason,
          OfficialSessionChangeReason.aiChanged);
      expect(blockedBy(_stamp(conversation: 'conv-2')).reason,
          OfficialSessionChangeReason.conversationChanged);
    });

    test('an unusable mapping rebuilds instead of being reused', () {
      final plan = blockedBy(_stamp(), mappingUsable: false);
      expect(plan.action, OfficialSessionChangeAction.rebuild);
      expect(plan.reason, OfficialSessionChangeReason.mappingInvalid);
    });

    test('a selection from another AI cannot be planned under this binding', () {
      final other = selectOfficialHistoryTurns(
        messages: <OfficialHistorySourceMessage>[
          OfficialHistorySourceMessage(
            messageId: 'u9',
            seq: 1,
            revision: 0,
            role: OfficialHistoryRole.user,
            senderId: _owner,
            text: 'q',
          ),
          OfficialHistorySourceMessage(
            messageId: 'a9',
            seq: 2,
            revision: 0,
            role: OfficialHistoryRole.assistant,
            senderId: 'ai-other',
            text: 'a',
            replyToMessageId: 'u9',
          ),
        ],
        ownerAccountId: _owner,
        aiProfileId: 'profile-other',
        aiAccountId: 'ai-other',
        conversationId: _conversation,
        cutoffSeq: 3,
      );
      final plan = _plan(
        mappedBinding: null,
        mappedHistory: null,
        current: other,
        currentBinding: _stamp(),
      );
      expect(plan.action, OfficialSessionChangeAction.blocked);
      expect(plan.reason, OfficialSessionChangeReason.aiChanged);
    });
  });

  group('serialization', () {
    test('binding stamp and history state round-trip strictly', () {
      final selection = _selection(const <_T>[_T(), _T()]);
      final stamp = _stamp();
      final restoredStamp = OfficialSessionBindingStamp.fromJson(stamp.toJson());
      expect(restoredStamp, stamp);
      expect(restoredStamp.bindingDigest, _digest);

      final state = _history(selection, expectedBoundary: 44);
      final restored = OfficialSessionHistoryState.fromJson(state.toJson());
      expect(restored.sessionId, 'dsh-session-1');
      expect(restored.sessionGeneration, 1);
      expect(restored.expectedBoundary, 44);
      expect(restored.sourceCutoffSeq, selection.sourceCutoffSeq);
      expect(restored.sourceRevision, selection.sourceRevision);
      expect(restored.seedDigest, 'seed-digest-1');
      expect(restored.sources, hasLength(4));
      expect(restored.sources.first.messageId, 'u0');
      expect(restored.sources.last.messageId, 'a1');
      expect(restored.turnCount, 2);
    });

    test('malformed input fails closed', () {
      expect(
        () => OfficialSessionBindingStamp.fromJson(<String, Object?>{
          'ownerAccountId': _owner,
          'aiProfileId': _aiProfile,
          'aiAccountId': _aiAccount,
          'conversationId': _conversation,
          'personaVersion': 0,
          'authGeneration': 1,
          'bindingDigest': _digest,
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialSessionHistoryState.fromJson(<String, Object?>{
          'sessionId': 's',
          'sessionGeneration': 1,
          'expectedBoundary': 0,
          'sourceCutoffSeq': 0,
          'sourceRevision': 0,
          'seedDigest': 'd',
          'sources': 'not-a-list',
        }),
        throwsFormatException,
      );
      expect(
        () => OfficialSessionSourceRecord.fromJson(<String, Object?>{
          'messageId': 'u',
          'seq': 1,
          'revision': 0,
          'role': 'user',
          'digest': 'd',
          'eventStart': 5,
          'eventEnd': 2,
        }),
        throwsFormatException,
      );
    });
  });
}
