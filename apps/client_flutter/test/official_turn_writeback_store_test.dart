// R3/G4b durable write-back ledger tests.
//
// Real JSON-shaped persistence doubles (in-memory + ClientPersistence section):
// single-checkpoint writes, cross-restart recovery, pending/unknown/ack
// persistence, strict fail-closed decode (corrupt / higher schema version) and
// additive-field tolerance. No host, DSH runtime or network.

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_session_mapping.dart'
    show officialSessionLogicalKey;
import 'package:client_flutter/features/official_agent/official_turn_writeback_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart' show ClientPersistence;
import 'package:jingyu_core/official_session.dart';

const String _owner = 'owner-1';
const String _aiProfile = 'profile-1';
const String _aiAccount = 'ai-account-1';
const String _conversation = 'conv-1';
const String _sha =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

String _key() => officialSessionLogicalKey(_owner, _aiProfile, _conversation);

OfficialWritebackArtifact _artifact({int version = 1, int? baseVersion}) =>
    OfficialWritebackArtifact(
      artifactId: 'weekly-report',
      version: version,
      baseVersion: baseVersion,
      name: '周报.rtf',
      mime: 'application/rtf',
      contentBase64: 'aGVsbG8=',
      sha256: _sha,
      size: 5,
    );

OfficialWritebackTurn _turn({String turnKey = 'turn-1'}) => OfficialWritebackTurn(
  turnKey: turnKey,
  question: '帮我写本周周报',
  answer: '周报已生成',
  artifacts: <OfficialWritebackArtifact>[_artifact()],
  occurredAtMs: 1790000000000,
);

OfficialWritebackRequest _request({OfficialWritebackTurn? turn}) =>
    OfficialWritebackRequest(
      ownerAccountId: _owner,
      aiProfileId: _aiProfile,
      aiAccountId: _aiAccount,
      conversationId: _conversation,
      sessionId: 'dsh-1',
      sessionGeneration: 1,
      authGeneration: 1,
      turn: turn ?? _turn(),
    );

List<OfficialWritebackOperation> _operations(OfficialWritebackRequest request) =>
    officialWritebackOperationsForTurn(
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
      conversationId: request.conversationId,
      target: request.target.wire,
      targetId: request.targetId,
      turn: request.turn,
    );

OfficialWritebackReceipt _receipt(
  OfficialWritebackOperation op, {
  String? messageId,
  int seq = 1,
  String sentAt = '2026-12-18T12:00:00.000Z',
  String artifactState = 'available',
}) {
  final artifact = op.artifact;
  return OfficialWritebackReceipt(
    operationKey: op.operationKey,
    part: op.part,
    messageId: messageId ?? 'm-${op.part.wire}',
    conversationId: _conversation,
    seq: seq,
    stableSourceId: op.stableSourceId,
    turnKey: op.turnKey,
    digest: op.digest,
    sentAt: sentAt,
    artifactId: artifact?.artifactId,
    artifactVersion: artifact?.version,
    attachmentId: artifact == null ? null : 'att-ai-1',
    name: artifact?.name,
    mime: artifact?.mime,
    size: artifact?.size,
    sha256: artifact?.sha256,
    artifactState: artifact == null ? null : artifactState,
  );
}

OfficialPreviewApproval _consumedApproval() => OfficialPreviewApproval(
  approvalId: 'ap-1',
  previewKey: 'pv-test',
  target: 'private_share',
  targetId: '',
  contentDigest: 'content-digest',
  requestedBy: _owner,
  createdAtMs: 100,
  expiresAtMs: 200000,
  decision: 'once',
  decidedBy: _owner,
  decidedAtMs: 150,
  usedAtMs: 160,
);

OfficialTurnOutboxEntry _outboxEntry(
  OfficialWritebackOperation op,
  OfficialWritebackRequest request, {
  OfficialTurnOutboxState state = OfficialTurnOutboxState.pending,
  int attempts = 0,
  int? nextAttemptAtMs,
  String? lastErrorCode,
}) => OfficialTurnOutboxEntry(
  operationKey: op.operationKey,
  turnKey: request.turn.turnKey,
  part: op.part,
  digest: op.digest,
  request: request,
  boundary: 12,
  state: state,
  attempts: attempts,
  nextAttemptAtMs: nextAttemptAtMs,
  lastErrorCode: lastErrorCode,
  createdAtMs: 500,
);

OfficialTurnWritebackLedger _fullLedger() {
  final request = _request();
  final ops = _operations(request);
  final receipts = <String, OfficialWritebackReceipt>{
    for (var i = 0; i < ops.length; i++)
      ops[i].operationKey: _receipt(ops[i], messageId: 'm$i', seq: i + 1),
  };
  final outbox = <String, OfficialTurnOutboxEntry>{
    ops.first.operationKey: _outboxEntry(ops.first, request),
  };
  return OfficialTurnWritebackLedger(
    ownerAccountId: _owner,
    aiProfileId: _aiProfile,
    aiAccountId: _aiAccount,
    conversationId: _conversation,
    receipts: receipts,
    artifactVersions: <String, int>{'weekly-report': 1},
    outbox: outbox,
    consumedApprovals: <String, OfficialPreviewApproval>{
      'ap-1': _consumedApproval(),
    },
    ackedTurnKeys: <String>{'turn-0'},
    pendingAcks: <String, OfficialTurnAckTicket>{
      'turn-1': const OfficialTurnAckTicket(
        turnKey: 'turn-1',
        ownerAccountId: _owner,
        sessionId: 'dsh-1',
        authGeneration: 1,
        sessionGeneration: 1,
      ),
    },
    mappingUpdates: <String, OfficialTurnMappingUpdate>{
      'turn-1': OfficialTurnMappingUpdate(
        turnKey: 'turn-1',
        request: request,
        boundary: 12,
        operationKeys: ops.map((op) => op.operationKey).toList(),
        createdAtMs: 700,
      ),
    },
    updatedAtMs: 800,
  );
}

Map<String, Object?> _clone(Map<String, Object?> value) =>
    (jsonDecode(jsonEncode(value)) as Map).cast<String, Object?>();

class _MemoryClientPersistence implements ClientPersistence {
  _MemoryClientPersistence([Map<String, Object?>? initial])
    : _data = initial == null ? null : _clone(initial);

  Map<String, Object?>? _data;

  @override
  Future<Map<String, Object?>?> read() async =>
      _data == null ? null : _clone(_data!);

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    _data = _clone(snapshot);
  }
}

class _FailingPersistence implements OfficialTurnWritebackPersistence {
  _FailingPersistence(this.inner);
  final InMemoryOfficialTurnWritebackPersistence inner;
  bool failNextWrite = false;

  @override
  Future<Map<String, Object?>?> read() => inner.read();

  @override
  Future<void> write(Map<String, Object?> data) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('disk full');
    }
    await inner.write(data);
  }
}

void main() {
  group('round-trip, restart and single-checkpoint writes', () {
    test('a full ledger round-trips and survives a restart', () async {
      final persistence = InMemoryOfficialTurnWritebackPersistence();
      final store = await OfficialTurnWritebackStore.load(persistence);
      expect(store.ledgers, isEmpty);
      final ledger = _fullLedger();
      await store.save(ledger);
      expect(persistence.writeAttempts, 1, reason: 'single checkpoint write');
      final key = ledger.logicalKey;
      expect(key, _key());
      expect(store.ledgerFor(key)!.receipts, hasLength(3));
      expect(store.artifactVersionsFor(key), <String, int>{'weekly-report': 1});
      expect(store.ledgerFor(key)!.outbox, hasLength(1));
      expect(store.ledgerFor(key)!.ackedTurnKeys, contains('turn-0'));
      expect(store.ledgerFor(key)!.pendingAcks, contains('turn-1'));

      final restarted = await OfficialTurnWritebackStore.load(persistence);
      final restored = restarted.ledgerFor(key)!;
      expect(restored.ownerAccountId, _owner);
      expect(restored.aiProfileId, _aiProfile);
      expect(restored.aiAccountId, _aiAccount);
      expect(restored.conversationId, _conversation);
      expect(restored.logicalKey, key);
      expect(restored.receipts, hasLength(3));
      final artifactReceipt = restored.receipts.values
          .firstWhere((r) => r.part == OfficialWritebackPart.artifact);
      expect(artifactReceipt.artifactId, 'weekly-report');
      expect(artifactReceipt.artifactVersion, 1);
      expect(artifactReceipt.attachmentId, 'att-ai-1');
      expect(artifactReceipt.artifactState, 'available');
      expect(restored.artifactVersions['weekly-report'], 1);
      final pending = restored.outbox.values.single;
      expect(pending.state, OfficialTurnOutboxState.pending);
      expect(pending.request.turn.question, '帮我写本周周报');
      expect(pending.request.target, OfficialWritebackTarget.boundPrivateChat);
      expect(pending.boundary, 12);
      expect(restored.consumedApprovals['ap-1']!.usedAtMs, 160);
      expect(restored.mappingUpdates['turn-1']!.operationKeys, hasLength(3));
      expect(restored.pendingAcks['turn-1']!.sessionId, 'dsh-1');
      expect(restored.updatedAtMs, 800);
    });

    test('addPending, recordFailure, recordReceipts and ackTurn each persist one checkpoint', () async {
      final persistence = InMemoryOfficialTurnWritebackPersistence();
      final store = await OfficialTurnWritebackStore.load(persistence);
      final request = _request();
      final ops = _operations(request);
      final ledger = OfficialTurnWritebackLedger.empty(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        conversationId: _conversation,
      );
      var current = await store.addPending(
        ledger,
        <OfficialTurnOutboxEntry>[
          _outboxEntry(ops[0], request),
          _outboxEntry(ops[1], request),
        ],
        nowMs: 1000,
      );
      expect(persistence.writeAttempts, 1);
      expect(current.outbox, hasLength(2));

      current = await store.recordFailure(
        current,
        <String>[ops[0].operationKey, ops[1].operationKey],
        state: OfficialTurnOutboxState.unknown,
        attempts: 2,
        nextAttemptAtMs: 9000,
        lastErrorCode: 'timeout',
        nowMs: 2000,
      );
      expect(persistence.writeAttempts, 2);
      final failed = current.outbox.values.first;
      expect(failed.state, OfficialTurnOutboxState.unknown);
      expect(failed.attempts, 2);
      expect(failed.nextAttemptAtMs, 9000);
      expect(failed.lastErrorCode, 'timeout');

      current = await store.recordReceipts(
        current,
        <OfficialWritebackReceipt>[_receipt(ops[0], seq: 3)],
        artifactVersions: <String, int>{'weekly-report': 2},
        nowMs: 3000,
      );
      expect(persistence.writeAttempts, 3);
      expect(current.receipts, hasLength(1));
      expect(current.artifactVersions['weekly-report'], 2);
      // A lower version never lowers the watermark.
      current = await store.recordReceipts(
        current,
        const <OfficialWritebackReceipt>[],
        artifactVersions: <String, int>{'weekly-report': 1},
        nowMs: 3100,
      );
      expect(current.artifactVersions['weekly-report'], 2);

      // Removing on a permanent failure drops only the named entries.
      current = await store.recordFailure(
        current,
        <String>[ops[0].operationKey],
        state: OfficialTurnOutboxState.pending,
        attempts: 3,
        remove: true,
        nowMs: 4000,
      );
      expect(current.outbox.keys, <String>[ops[1].operationKey]);

      current = current.copyWith(
        pendingAcks: <String, OfficialTurnAckTicket>{
          'turn-1': const OfficialTurnAckTicket(
            turnKey: 'turn-1',
            ownerAccountId: _owner,
            sessionId: 'dsh-1',
            authGeneration: 1,
            sessionGeneration: 1,
          ),
        },
      );
      await store.save(current);
      current = await store.ackTurn(current, 'turn-1', nowMs: 5000);
      expect(current.ackedTurnKeys, contains('turn-1'));
      expect(current.pendingAcks, isEmpty);
      final restarted = await OfficialTurnWritebackStore.load(persistence);
      expect(restarted.ledgerFor(_key())!.ackedTurnKeys, contains('turn-1'));
      expect(
        restarted.ledgerFor(_key())!.outbox.keys,
        <String>[ops[1].operationKey],
      );
    });

    test('pending and unknown entries survive a restart for reconnect retry', () async {
      final persistence = InMemoryOfficialTurnWritebackPersistence();
      final store = await OfficialTurnWritebackStore.load(persistence);
      final request = _request();
      final ops = _operations(request);
      final ledger = OfficialTurnWritebackLedger.empty(
        ownerAccountId: _owner,
        aiProfileId: _aiProfile,
        aiAccountId: _aiAccount,
        conversationId: _conversation,
      );
      var current = await store.addPending(
        ledger,
        <OfficialTurnOutboxEntry>[
          _outboxEntry(ops[0], request),
          _outboxEntry(
            ops[1],
            request,
            state: OfficialTurnOutboxState.unknown,
            attempts: 1,
            nextAttemptAtMs: 2500,
            lastErrorCode: 'timeout',
          ),
        ],
      );
      final restarted = await OfficialTurnWritebackStore.load(persistence);
      current = restarted.ledgerFor(_key())!;
      expect(current.outbox, hasLength(2));
      expect(
        current.outbox[ops[1].operationKey]!.state,
        OfficialTurnOutboxState.unknown,
      );
      expect(current.outbox[ops[1].operationKey]!.nextAttemptAtMs, 2500);
      // The same request/turn is durable, so a retry reuses the same keys.
      expect(
        current.outbox[ops[0].operationKey]!.request.turn.turnKey,
        'turn-1',
      );
    });

    test('a failed write leaves memory and storage unchanged', () async {
      final inner = InMemoryOfficialTurnWritebackPersistence();
      final persistence = _FailingPersistence(inner);
      final store = await OfficialTurnWritebackStore.load(persistence);
      final ledger = _fullLedger();
      await store.save(ledger);
      final before = await inner.read();
      persistence.failNextWrite = true;
      await expectLater(
        store.addPending(
          ledger,
          <OfficialTurnOutboxEntry>[
            _outboxEntry(_operations(_request())[0], _request()),
          ],
        ),
        throwsStateError,
      );
      expect(store.ledgerFor(_key())!.outbox, hasLength(1));
      expect(jsonEncode(await inner.read()), jsonEncode(before));
    });

    test('the ledger lives in the officialAgentTurnWriteback ClientPersistence section', () async {
      final client = _MemoryClientPersistence(<String, Object?>{
        'otherSection': <String, Object?>{'keep': true},
      });
      final persistence = ClientPersistenceOfficialTurnWritebackPersistence(
        client,
      );
      expect(
        ClientPersistenceOfficialTurnWritebackPersistence.defaultSection,
        'officialAgentTurnWriteback',
      );
      final store = await OfficialTurnWritebackStore.load(persistence);
      await store.save(_fullLedger());
      final snapshot = (await client.read())!;
      expect(snapshot.containsKey('otherSection'), isTrue);
      final section = snapshot['officialAgentTurnWriteback'] as Map;
      expect(section['schemaVersion'], 1);
      final ledgers = section['ledgers'] as Map;
      expect(ledgers.keys, <String>[_key()]);
      final reloaded = await OfficialTurnWritebackStore.load(persistence);
      expect(reloaded.ledgerFor(_key())!.receipts, hasLength(3));
    });
  });

  group('strict fail-closed decode', () {
    Future<Map<String, Object?>> storedDoc() async {
      final persistence = InMemoryOfficialTurnWritebackPersistence();
      final store = await OfficialTurnWritebackStore.load(persistence);
      await store.save(_fullLedger());
      return (await persistence.read())!;
    }

    Future<void> expectReject(Map<String, Object?> doc) async {
      final persistence = InMemoryOfficialTurnWritebackPersistence(doc);
      await expectLater(
        OfficialTurnWritebackStore.load(persistence),
        throwsA(isA<FormatException>()),
      );
    }

    test('a missing or higher schema version fails closed', () async {
      final doc = await storedDoc();
      doc.remove('schemaVersion');
      await expectReject(doc);
      final higher = await storedDoc();
      higher['schemaVersion'] = 2;
      await expectLater(
        OfficialTurnWritebackStore.load(
          InMemoryOfficialTurnWritebackPersistence(higher),
        ),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'unsupported_turn_writeback_schema',
          ),
        ),
      );
    });

    test('a malformed section or ledger key fails closed', () async {
      final notMap = <String, Object?>{
        'officialAgentTurnWriteback': 'not-a-map',
      };
      final client = _MemoryClientPersistence(notMap);
      await expectLater(
        OfficialTurnWritebackStore.load(
          ClientPersistenceOfficialTurnWritebackPersistence(client),
        ),
        throwsA(isA<FormatException>()),
      );
      final doc = <String, Object?>{'schemaVersion': 1, 'ledgers': 'nope'};
      await expectReject(doc);
      final doc2 = await storedDoc();
      final ledgers = (doc2['ledgers'] as Map).cast<String, Object?>();
      final ledger = (ledgers[_key()] as Map).cast<String, Object?>();
      ledgers['other-key'] = ledger;
      await expectReject(doc2);
    });

    test('malformed receipts/outbox/approvals/identity fail closed', () async {
      Map<String, Object?> deepCopy(Map<String, Object?> doc) => _clone(doc);
      Map<String, Object?> ledgerOf(Map<String, Object?> doc) =>
          ((doc['ledgers'] as Map)[_key()] as Map).cast<String, Object?>();

      // Receipt key does not match its operationKey.
      var doc = deepCopy(await storedDoc());
      final receipts = (ledgerOf(doc)['receipts'] as Map)
          .cast<String, Object?>();
      final firstKey = receipts.keys.first;
      receipts['wrong-key'] = receipts.remove(firstKey);
      await expectReject(doc);

      // Outbox request identity differs from the ledger identity.
      doc = deepCopy(await storedDoc());
      final outbox = (ledgerOf(doc)['outbox'] as Map).cast<String, Object?>();
      final entry = (outbox.values.first as Map).cast<String, Object?>();
      final request = (entry['request'] as Map).cast<String, Object?>();
      request['ownerAccountId'] = 'someone-else';
      await expectReject(doc);

      // Outbox digest missing.
      doc = deepCopy(await storedDoc());
      final outbox2 = (ledgerOf(doc)['outbox'] as Map).cast<String, Object?>();
      final entry2 = (outbox2.values.first as Map).cast<String, Object?>();
      entry2.remove('digest');
      await expectReject(doc);

      // Unused/invalid consumed approval (no usedAtMs).
      doc = deepCopy(await storedDoc());
      final approvals = (ledgerOf(doc)['consumedApprovals'] as Map)
          .cast<String, Object?>();
      final approval = (approvals.values.first as Map).cast<String, Object?>();
      approval.remove('usedAtMs');
      await expectReject(doc);

      // A turn cannot be both acked and pending its driver ack.
      doc = deepCopy(await storedDoc());
      (ledgerOf(doc)['ackedTurnKeys'] as List).add('turn-1');
      await expectReject(doc);

      // Artifact versions must be positive integers.
      doc = deepCopy(await storedDoc());
      (ledgerOf(doc)['artifactVersions'] as Map)['weekly-report'] = 0;
      await expectReject(doc);
    });

    test('unknown additive fields are ignored', () async {
      final doc = await storedDoc();
      doc['futureTopLevel'] = <String, Object?>{'x': 1};
      final ledger = ((doc['ledgers'] as Map)[_key()] as Map)
          .cast<String, Object?>();
      ledger['futureLedgerField'] = 'ignored';
      final receipt = (ledger['receipts'] as Map).values.first as Map;
      receipt['futureReceiptField'] = true;
      final outbox = (ledger['outbox'] as Map).values.first as Map;
      outbox['futureOutboxField'] = 42;
      final persistence = InMemoryOfficialTurnWritebackPersistence(doc);
      final store = await OfficialTurnWritebackStore.load(persistence);
      expect(store.ledgerFor(_key())!.receipts, hasLength(3));
      expect(store.ledgerFor(_key())!.outbox, hasLength(1));
    });
  });
}
