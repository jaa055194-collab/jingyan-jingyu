// R3/G3b PR1 host history source tests: stable snapshot paging with
// beforeSeq/cutoffSeq, oldest->newest selection, same-text-different-ID,
// artifact availability/version mapping, snapshot drift rejection and strict
// response validation. Fake page loader only: no host HTTP.

import 'package:client_flutter/features/official_agent/official_history_source.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/official_session.dart';

const String _owner = 'owner-1';
const String _aiProfile = 'ai-profile-1';
const String _aiAccount = 'ai-account-1';
const String _conv = 'conv-1';

Map<String, Object?> _turn({
  required int n,
  int? userSeq,
  String? userText,
  String? assistantText,
  List<Map<String, Object?>> artifacts = const [],
}) => <String, Object?>{
  'turnSeq': (userSeq ?? n * 2 - 1) + 1,
  'userMessageId': 'u$n',
  'assistantMessageId': 'a$n',
  'userSeq': userSeq ?? n * 2 - 1,
  'assistantSeq': (userSeq ?? n * 2 - 1) + 1,
  'userRevision': 0,
  'assistantRevision': 0,
  'userText': userText ?? '问题$n',
  'assistantText': assistantText ?? '回答$n',
  'userSentAt': '2026-12-18T01:00:0${n % 10}Z',
  'assistantSentAt': '2026-12-18T01:00:0${n % 10}.500Z',
  'userSenderId': _owner,
  'assistantSenderId': _aiAccount,
  'requestId': 'req-$n',
  'artifacts': artifacts,
};

Map<String, Object?> _page({
  required List<Map<String, Object?>> turns,
  required bool hasMore,
  int? nextBeforeSeq,
  int snapshotSeq = 8,
  int conversationRevision = 5,
  int? firstVisibleSeq = 1,
  int grantRevision = 3,
  String ownerAccountId = _owner,
  String aiProfileId = _aiProfile,
  String aiAccountId = _aiAccount,
  String aiDisplayName = '小鲸',
  String conversationId = _conv,
}) => <String, Object?>{
  'ownerAccountId': ownerAccountId,
  'aiProfileId': aiProfileId,
  'aiAccountId': aiAccountId,
  'aiDisplayName': aiDisplayName,
  'conversationId': conversationId,
  'grantRevision': grantRevision,
  'snapshotSeq': snapshotSeq,
  'conversationRevision': conversationRevision,
  'firstVisibleSeq': firstVisibleSeq,
  'hasMore': hasMore,
  'nextBeforeSeq': ?nextBeforeSeq,
  'turns': turns,
};

void main() {
  test('reads all pages of one stable snapshot and selects oldest->newest', () async {
    final calls = <Map<String, String>>[];
    final source = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      pageLimit: 2,
      loader: (route, query) async {
        expect(route, '/api/v1/ai-profiles/$_aiProfile/owner-direct-history');
        calls.add(Map<String, String>.from(query));
        if (query['beforeSeq'] == null) {
          return _page(
            hasMore: true,
            nextBeforeSeq: 6,
            turns: <Map<String, Object?>>[
              // Same text as turn 1 with a different source ID must be kept.
              _turn(
                n: 4,
                userText: '同样的问题',
                assistantText: '同样的问题',
                artifacts: <Map<String, Object?>>[
                  <String, Object?>{
                    'messageId': 'u4',
                    'role': 'user',
                    'attachmentId': 'att-u4',
                    'kind': 'file',
                    'mime': 'text/plain',
                    'fileName': '输入.txt',
                    'state': 'unavailable',
                    'reason': 'not_visible',
                  },
                  <String, Object?>{
                    'messageId': 'a4',
                    'role': 'assistant',
                    'attachmentId': 'att-a4',
                    'artifactId': 'art-a4',
                    'refId': 'ref-a4',
                    'version': 3,
                    'kind': 'file',
                    'mime': 'text/plain',
                    'fileName': '报告.txt',
                    'state': 'available',
                  },
                ],
              ),
              _turn(n: 3, userText: '第三问', assistantText: '第三答'),
            ],
          );
        }
        expect(query['beforeSeq'], '6');
        expect(query['cutoffSeq'], '8');
        return _page(
          hasMore: false,
          turns: <Map<String, Object?>>[
            _turn(n: 2, userText: '第二问', assistantText: '第二答'),
            _turn(
              n: 1,
              userText: '同样的问题',
              assistantText: '同样的问题',
            ),
          ],
        );
      },
    );
    final snapshot = await source.loadOfficialHistory(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
      aiAccountId: _aiAccount,
    );
    expect(snapshot, isNotNull);
    expect(calls, hasLength(2));
    expect(calls.first, <String, String>{'limit': '2'});
    expect(calls.last, <String, String>{
      'beforeSeq': '6',
      'cutoffSeq': '8',
      'limit': '2',
    });
    final selection = snapshot!.selection;
    expect(selection.ownerAccountId, _owner);
    expect(selection.aiProfileId, _aiProfile);
    expect(selection.aiAccountId, _aiAccount);
    expect(selection.conversationId, _conv);
    expect(selection.sourceCutoffSeq, 9);
    expect(selection.sourceRevision, 5);
    expect(selection.firstVisibleSeq, 1);
    expect(snapshot.aiDisplayName, '小鲸');
    expect(snapshot.grantRevision, 3);
    expect(
      selection.turns.map((t) => t.userMessageId).toList(),
      ['u1', 'u2', 'u3', 'u4'],
    );
    // Same text, different IDs: both kept.
    final same = selection.turns.where((t) => t.userText == '同样的问题').toList();
    expect(same, hasLength(2));
    expect(same.map((t) => t.userMessageId), ['u1', 'u4']);
    // Timestamps parsed as UTC ms.
    expect(
      selection.turns.first.userAtUtcMs,
      DateTime.utc(2026, 12, 18, 1, 0, 1).millisecondsSinceEpoch,
    );
    // Artifact mapping: availability, version, file name, identity preserved.
    final artifacts = selection.turns.last.artifacts;
    expect(artifacts, hasLength(2));
    expect(artifacts.first.attachmentId, 'att-u4');
    expect(artifacts.first.accessible, isFalse);
    expect(artifacts.first.name, '输入.txt');
    expect(artifacts.last.attachmentId, 'att-a4');
    expect(artifacts.last.artifactId, 'art-a4');
    expect(artifacts.last.version, 3);
    expect(artifacts.last.refId, 'ref-a4');
    expect(artifacts.last.accessible, isTrue);
    expect(artifacts.last.name, '报告.txt');
    // Seed carries artifacts as surface ops, no tool execution.
    final seed = buildOfficialHistorySeed(
      metadata: OfficialHistorySeedMetadata(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        aiDisplayName: snapshot.aiDisplayName,
        conversationId: _conv,
        personaVersion: 1,
        authGeneration: 1,
        sessionGeneration: 1,
        importBatchId: 'batch-1',
        sourceCutoffSeq: selection.sourceCutoffSeq,
        sourceRevision: selection.sourceRevision,
        bindingDigest: 'a' * 64,
      ),
      turns: selection.turns,
    );
    expect(
      seed.events.where((e) => e.type == 'surface/op').map((e) => e.artifact!.accessible),
      [false, true],
    );
    expect(seed.events.where((e) => e.type == 'tool/call'), isEmpty);
  });

  test('rejects a snapshot that changes while paging', () async {
    final source = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      pageLimit: 2,
      loader: (route, query) async {
        if (query['beforeSeq'] == null) {
          return _page(
            hasMore: true,
            nextBeforeSeq: 2,
            turns: [_turn(n: 2)],
          );
        }
        return _page(
          hasMore: false,
          snapshotSeq: 9,
          turns: [_turn(n: 1)],
        );
      },
    );
    await expectLater(
      source.loadOfficialHistory(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('paging that does not advance fails closed', () async {
    final source = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      loader: (route, query) async => _page(
        hasMore: true,
        nextBeforeSeq: null,
        turns: [_turn(n: 2)],
      ),
    );
    await expectLater(
      source.loadOfficialHistory(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
      ),
      throwsA(isA<FormatException>()),
    );
  });

  test('strictly rejects malformed page fields, artifacts and bad states', () async {
    Future<void> expectBad(Map<String, Object?> page) async {
      final source = HostOfficialHistorySource(
        aiProfileId: _aiProfile,
        loader: (route, query) async => page,
      );
      await expectLater(
        source.loadOfficialHistory(
          ownerAccountId: _owner,
          aiProfileId: _aiProfile,
          aiAccountId: _aiAccount,
        ),
        throwsA(isA<FormatException>()),
      );
    }

    await expectBad(_page(hasMore: false, turns: [
      <String, Object?>{..._turn(n: 1), 'userText': 7},
    ]));
    await expectBad(_page(hasMore: false, turns: [
      <String, Object?>{..._turn(n: 1), 'userSeq': -1},
    ]));
    await expectBad(_page(hasMore: false, turns: [
      _turn(n: 1, artifacts: [
        <String, Object?>{
          'messageId': 'u1',
          'attachmentId': 'att',
          'kind': 'file',
          'mime': 'text/plain',
          'state': 'maybe',
        },
      ]),
    ]));
    await expectBad(<String, Object?>{
      ..._page(hasMore: false, turns: const []),
      'grantRevision': 'three',
    });
  });

  test('returns null for another owner/AI or a different known conversation', () async {
    HostOfficialHistorySource source(String owner, String aiAccount, String conv) =>
        HostOfficialHistorySource(
          aiProfileId: _aiProfile,
          loader: (route, query) async => _page(
            hasMore: false,
            ownerAccountId: owner,
            aiAccountId: aiAccount,
            conversationId: conv,
            turns: [_turn(n: 1)],
          ),
        );
    expect(
      await source(_owner, _aiAccount, _conv).loadOfficialHistory(
        ownerAccountId: 'owner-2',
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
      ),
      isNull,
    );
    expect(
      await source(_owner, 'other-ai', _conv).loadOfficialHistory(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
      ),
      isNull,
    );
    expect(
      await source(_owner, _aiAccount, _conv).loadOfficialHistory(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        knownConversationId: 'conv-other',
      ),
      isNull,
    );
  });

  test('rejects non-boolean hasMore, naive timestamps, artifact foreign owners and page drift', () async {
    HostOfficialHistorySource sourceWith(Map<String, Object?> Function() page) =>
        HostOfficialHistorySource(
          aiProfileId: _aiProfile,
          loader: (route, query) async => page(),
        );
    Future<OfficialHistorySourceSnapshot?> load(HostOfficialHistorySource s) =>
        s.loadOfficialHistory(
          ownerAccountId: _owner,
          aiProfileId: _aiProfile,
          aiAccountId: _aiAccount,
        );

    // hasMore must be a real bool.
    await expectLater(
      load(
        sourceWith(
          () => _page(hasMore: false, turns: [_turn(n: 1)])
            ..['hasMore'] = 'false',
        ),
      ),
      throwsA(isA<FormatException>()),
    );
    // Timestamp without an explicit offset must not guess the device zone.
    await expectLater(
      load(
        sourceWith(
          () => _page(
            hasMore: false,
            turns: [
              <String, Object?>{
                ..._turn(n: 1),
                'userSentAt': '2026-12-18T01:00:01',
              },
            ],
          ),
        ),
      ),
      throwsA(isA<FormatException>()),
    );
    // Artifact must belong to one of the turn's two messages.
    await expectLater(
      load(
        sourceWith(
          () => _page(
            hasMore: false,
            turns: [
              _turn(
                n: 1,
                artifacts: [
                  <String, Object?>{
                    'messageId': 'foreign-message',
                    'attachmentId': 'att-1',
                    'mime': 'text/plain',
                    'state': 'available',
                  },
                ],
              ),
            ],
          ),
        ),
      ),
      throwsA(isA<FormatException>()),
    );

    // grantRevision drift between pages is a changed snapshot.
    final grantDrift = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      pageLimit: 2,
      loader: (route, query) async => query['beforeSeq'] == null
          ? _page(hasMore: true, nextBeforeSeq: 2, turns: [_turn(n: 2)])
          : _page(hasMore: false, grantRevision: 4, turns: [_turn(n: 1)]),
    );
    await expectLater(load(grantDrift), throwsA(isA<FormatException>()));

    // firstVisibleSeq drift between pages is a changed snapshot.
    final floorDrift = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      pageLimit: 2,
      loader: (route, query) async => query['beforeSeq'] == null
          ? _page(hasMore: true, nextBeforeSeq: 2, turns: [_turn(n: 2)])
          : _page(
              hasMore: false,
              firstVisibleSeq: 2,
              turns: [_turn(n: 1)],
            ),
    );
    await expectLater(load(floorDrift), throwsA(isA<FormatException>()));
  });

  test('empty history yields an empty selection with cutoff 0 and boundary 0', () async {
    final source = HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      loader: (route, query) async => _page(
        hasMore: false,
        snapshotSeq: 0,
        conversationRevision: 0,
        firstVisibleSeq: null,
        grantRevision: 0,
        turns: const [],
      ),
    );
    final snapshot = await source.loadOfficialHistory(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
      aiAccountId: _aiAccount,
    );
    expect(snapshot, isNotNull);
    expect(snapshot!.selection.turns, isEmpty);
    expect(snapshot.selection.sourceCutoffSeq, 0);
    expect(snapshot.selection.sourceRevision, 0);
    expect(snapshot.selection.firstVisibleSeq, isNull);
    final seed = buildOfficialHistorySeed(
      metadata: OfficialHistorySeedMetadata(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        aiDisplayName: snapshot.aiDisplayName,
        conversationId: _conv,
        personaVersion: 1,
        authGeneration: 1,
        sessionGeneration: 1,
        importBatchId: 'batch-empty',
        sourceCutoffSeq: 0,
        sourceRevision: 0,
        bindingDigest: 'a' * 64,
      ),
      turns: snapshot.selection.turns,
    );
    expect(seed.boundary, 0);
    expect(validateOfficialHistorySeed(seed).ok, isTrue);
  });

  test('G4b write-back artifacts (AI file message id + role assistant) attach to the assistant turn', () async {
    Future<OfficialHistorySourceSnapshot?> loadWith(
      List<Map<String, Object?>> artifacts,
    ) => HostOfficialHistorySource(
      aiProfileId: _aiProfile,
      loader: (route, query) async => _page(
        hasMore: false,
        turns: [_turn(n: 1, artifacts: artifacts)],
      ),
    ).loadOfficialHistory(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
      aiAccountId: _aiAccount,
    );
    final snapshot = await loadWith(<Map<String, Object?>>[
      <String, Object?>{
        'messageId': 'ai-file-message-9',
        'role': 'assistant',
        'attachmentId': 'att-ai-copy',
        'artifactId': 'weekly-report',
        'refId': 'ref-file',
        'version': 2,
        'kind': 'file',
        'mime': 'application/rtf',
        'fileName': '项目周报.rtf',
        'state': 'available',
        'reason': 'visible',
      },
    ]);
    expect(snapshot, isNotNull);
    final turn = snapshot!.selection.turns.single;
    expect(turn.userArtifacts, isEmpty);
    expect(turn.assistantArtifacts, hasLength(1));
    final artifact = turn.assistantArtifacts.single;
    expect(artifact.attachmentId, 'att-ai-copy');
    expect(artifact.artifactId, 'weekly-report');
    expect(artifact.version, 2);
    expect(artifact.name, '项目周报.rtf');
    expect(artifact.accessible, isTrue);
    expect(turn.artifacts, hasLength(1));

    // A contradictory role or a foreign id without the assistant role is
    // still rejected.
    await expectLater(
      loadWith(<Map<String, Object?>>[
        <String, Object?>{
          'messageId': 'u1',
          'role': 'assistant',
          'attachmentId': 'att-1',
          'mime': 'text/plain',
          'state': 'available',
        },
      ]),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      loadWith(<Map<String, Object?>>[
        <String, Object?>{
          'messageId': 'ai-file-message-9',
          'role': 'user',
          'attachmentId': 'att-1',
          'mime': 'text/plain',
          'state': 'available',
        },
      ]),
      throwsA(isA<FormatException>()),
    );
    await expectLater(
      loadWith(<Map<String, Object?>>[
        <String, Object?>{
          'messageId': 'ai-file-message-9',
          'role': 'tool',
          'attachmentId': 'att-1',
          'mime': 'text/plain',
          'state': 'available',
        },
      ]),
      throwsA(isA<FormatException>()),
    );
  });
}
