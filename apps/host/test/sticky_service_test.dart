/// CR-12 便利贴宿主 service/observer 契约测试。
///
/// 使用真实 SQLite + AES-GCM + FakeClock，覆盖规则候选、canonical owner-DM
/// 来源、撤权/群聊排除、幂等、确认/拒绝/过期、到期修改、页面提醒与 ack、
/// 一键清空 CAS/operation 重放、FR-53 候选升级、加密与审计无正文。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/commitments.dart';
import 'package:jingyu_host/src/ai/companion/companion_commitment_reschedule_migration.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/creative/sticky/sticky_migrations.dart';
import 'package:jingyu_host/src/creative/sticky/sticky_observer.dart';
import 'package:jingyu_host/src/creative/sticky/sticky_service.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late OwnerAiDirectConsent consent;
  late CommitmentService commitments;
  late StickyNoteService service;
  late String direct;
  var messageSeq = 0;
  var noteSeq = 0;

  Future<void> addAccount(String id, String display, String kind) async {
    await db.execute(
      '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES(?,?,?,0,0,?,0,0)''',
      [id, display, kind, kind == 'human' ? 'test' : null],
    );
  }

  Future<StoredMessage> accepted(
    String text, {
    String owner = 'owner',
    String profile = 'profile',
    String ai = 'ai-account',
    String? conversation,
    MessageKind kind = MessageKind.text,
    bool stamp = true,
  }) async {
    final conversationId = conversation ?? direct;
    final messageId = 'sticky-message-${++messageSeq}';
    if (stamp && kind == MessageKind.text) {
      final resolved = await db.transaction(
        (tx) => OwnerAiDirectConsent.resolveInTx(
          tx,
          ownerAccountId: owner,
          conversationId: conversationId,
        ),
      );
      if (resolved != null) {
        await db.execute(
          'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
          [
            messageId,
            resolved.ownerAccountId,
            resolved.aiProfileId,
            resolved.aiAccountId,
            resolved.conversationId,
            resolved.revision,
          ],
        );
      }
    }
    return StoredMessage(
      conversationId: conversationId,
      seq: messageSeq,
      messageId: messageId,
      senderId: owner,
      clientMsgId: 'sticky-client-$messageSeq',
      kind: kind,
      body: {'text': text},
      sentAt: clock.now().toUtc(),
    );
  }

  StickyNoteObserver observer() => StickyNoteObserver(service: service);

  Future<Result<Map<String, Object?>>> observeMessage(StoredMessage message) =>
      service.proposeFromAcceptedMessage(message: message);

  Future<Map<String, Object?>> propose(
    String text, {
    String owner = 'owner',
    String profile = 'profile',
    String ai = 'ai-account',
    String? conversation,
    MessageKind kind = MessageKind.text,
    bool stamp = true,
  }) async {
    final message = await accepted(
      text,
      owner: owner,
      profile: profile,
      ai: ai,
      conversation: conversation,
      kind: kind,
      stamp: stamp,
    );
    final result = await observeMessage(message);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return (result.value['note']! as Map).cast<String, Object?>();
  }

  Future<Result<Map<String, Object?>>> approve(String id) => service.decide(
    ownerAccountId: 'owner',
    aiAccountId: 'ai-account',
    noteId: id,
    decision: 'approve',
  );

  Future<Map<String, Object?>> patchDue(
    String id, {
    required int expectedRevision,
    String? dueAt,
    int? utcOffsetMinutes,
  }) async {
    final result = await service.patchDue(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
      noteId: id,
      expectedRevision: expectedRevision,
      dueAt: dueAt,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return (result.value['note']! as Map).cast<String, Object?>();
  }

  Future<Map<String, Object?>> confirmedWithDue({
    String text = '待办：周五交报告',
    String dueAt = '2026-11-30T02:00:00.000Z',
  }) async {
    final pending = await propose(text);
    final approved = (await approve(pending['id']! as String)).value;
    final note = (approved['note']! as Map).cast<String, Object?>();
    return patchDue(
      note['id']! as String,
      expectedRevision: note['revision']! as int,
      dueAt: dueAt,
      utcOffsetMinutes: 480,
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('sticky-service-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        aiIdentityMigration,
        ownerAiDirectMigration,
        ownerAiProfileInvalidationMigration,
        ownerAiDirectSourceMigration,
        companionMigration,
        // 约定域已推进到排期代次（1330）：候选创建/确认会写新列与排期表。
        companionCommitmentRescheduleMigration,
        stickyNoteMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    await addAccount('owner', 'Owner', 'human');
    await addAccount('other', 'Other', 'human');
    await addAccount('ai-account', '小鲸', 'ai');
    await addAccount('other-ai', '别的AI', 'ai');
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [
      'ai-account',
      'owner',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [
      'other-ai',
      'other',
    ]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [
      'profile',
      'ai-account',
    ]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [
      'other-profile',
      'other-ai',
    ]);
    consent = OwnerAiDirectConsent(database: db, clock: clock);
    direct =
        (await consent.open(
              ownerId: 'owner',
              aiProfileId: 'profile',
              expectedRevision: 0,
            )).value['conversationId']
            as String;
    messageSeq = 0;
    noteSeq = 0;
    commitments = CommitmentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    service = StickyNoteService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
      newId: () => 'sticky-note-${++noteSeq}',
      createCommitmentCandidate: (request) async {
        final created = await commitments.createCandidate(
          ownerAccountId: request.ownerAccountId,
          aiAccountId: request.aiAccountId,
          title: request.title,
          startsAt: request.startsAt,
          utcOffsetMinutes: request.utcOffsetMinutes,
          evidenceLevel: 'user_stated',
          source: 'chat_rule',
          confidence: 100,
          quote: request.quote,
          sourceMessageIds: request.sourceMessageIds,
          dedupeKey: request.dedupeKey,
        );
        if (created.isErr) return Err(created.failureOrNull!);
        return Ok(
          (created.value['commitment']! as Map).cast<String, Object?>(),
        );
      },
      readCommitmentCandidate:
          (
            tx, {
            required ownerAccountId,
            required aiAccountId,
            required commitmentId,
          }) => commitments.readForStickyInTransaction(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
            commitmentId: commitmentId,
          ),
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  test(
    'proposal is pending, encrypted, source-idempotent, and never on board or reminder before approval',
    () async {
      final note = await propose('记得周五交报告');
      expect(note['id'], 'sticky-note-1');
      expect(note['kind'], 'promise');
      expect(note['text'], '记得周五交报告');
      expect(note['status'], 'pending');
      expect(note['revision'], 1);
      expect(note['boardRevision'], 0);
      expect(note['dueAt'], isNull);
      expect(note['utcOffsetMinutes'], isNull);
      expect(note['proposalExpiresAt'], '2026-12-06T02:00:00.000Z');
      expect(note['sourceMessageIds'], ['sticky-message-1']);

      final raw = (await db.query('SELECT * FROM sticky_notes')).single;
      final sealed = raw['text']! as String;
      final sealedQuote = raw['quote']! as String;
      expect(sealed, startsWith('v1:'));
      expect(sealedQuote, startsWith('v1:'));
      expect(sealed, isNot(contains('周五交报告')));
      expect(sealedQuote, isNot(contains('周五交报告')));
      expect(
        cipher
            .decrypt(
              sealed,
              aad: 'sticky_notes:text:owner:ai-account:sticky-note-1',
            )
            .value,
        '记得周五交报告',
      );
      final audits = await db.query('SELECT * FROM audit_log');
      expect(audits, hasLength(1));
      expect(audits.single['action'], 'sticky.propose');
      expect(audits.single['actor_id'], 'ai-account');
      expect(audits.single['target_id'], 'sticky-note-1');
      expect(jsonEncode(audits), isNot(contains('周五交报告')));

      final replay = await observeMessage(
        StoredMessage(
          conversationId: direct,
          seq: 1,
          messageId: 'sticky-message-1',
          senderId: 'owner',
          clientMsgId: 'sticky-client-1',
          kind: MessageKind.text,
          body: const {'text': '记得周五交报告'},
          sentAt: clock.now().toUtc(),
        ),
      );
      expect((replay.value['duplicate']), isTrue);
      expect(await db.query('SELECT * FROM sticky_notes'), hasLength(1));
      expect(await db.query('SELECT * FROM audit_log'), hasLength(1));

      // Fanout-facing observer has no result channel: success writes once and a
      // duplicate source remains a silent no-op.
      await observer().onAccepted(
        StoredMessage(
          conversationId: direct,
          seq: 2,
          messageId: 'sticky-message-1',
          senderId: 'owner',
          clientMsgId: 'sticky-client-observer',
          kind: MessageKind.text,
          body: const {'text': '记得周五交报告'},
          sentAt: clock.now().toUtc(),
        ),
      );
      expect(await db.query('SELECT * FROM sticky_notes'), hasLength(1));
      expect(await db.query('SELECT * FROM audit_log'), hasLength(1));

      final confirmed = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'confirmed',
      );
      expect(confirmed.value['items'], isEmpty);
      final reminders = await service.reminders(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
      );
      expect(reminders.value['items'], isEmpty);
    },
  );

  test(
    'only conservative explicit markers in current canonical owner-DM become candidates',
    () async {
      // The fanout-facing observer swallows no-rule and source failures without
      // writing; accepted messages are never affected.
      await observer().onAccepted(await accepted('今天天气不错'));
      expect(await db.query('SELECT * FROM sticky_notes'), isEmpty);

      final omitted = await observeMessage(await accepted('今天天气不错'));
      expect(omitted.isErr, isTrue);
      expect(omitted.failureOrNull?.code, FailureCode.notFound);

      final todo = await propose('待办：买牛奶');
      final remembered = await propose('记得带伞');
      final notForgotten = await propose('别忘了给妈妈打电话');
      final link = await propose('链接：https://example.com/a');
      final idea = await propose('想法：周末去海边');
      expect(todo['kind'], 'todo');
      expect(remembered['kind'], 'promise');
      expect(notForgotten['kind'], 'promise');
      expect(link['kind'], 'link');
      expect(idea['kind'], 'idea');

      // Too long / control characters are never persisted.
      final tooLong = await observeMessage(await accepted('待办：${'x' * 501}'));
      expect(tooLong.failureOrNull?.code, FailureCode.invalidArgument);
      final control = await observeMessage(await accepted('待办：bad\u0001text'));
      expect(control.failureOrNull?.code, FailureCode.invalidArgument);

      // Audio/flash-like input is never eligible even if a source stamp exists.
      final audioMessage = await accepted(
        '待办：这是音频元数据',
        kind: MessageKind.audio,
      );
      await db.execute(
        'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
        [audioMessage.messageId, 'owner', 'profile', 'ai-account', direct, 1],
      );
      final audio = await observeMessage(audioMessage);
      expect(audio.failureOrNull?.code, FailureCode.notFound);

      // A spoofed stamp on a group-style conversation is not canonical.
      final groupMessage = await accepted(
        '待办：群里的内容',
        conversation: 'group-conversation',
        stamp: false,
      );
      await db
          .execute('INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)', [
            groupMessage.messageId,
            'owner',
            'profile',
            'ai-account',
            'group-conversation',
            1,
          ]);
      expect(
        (await observeMessage(groupMessage)).failureOrNull?.code,
        FailureCode.notFound,
      );

      // Historical source loses eligibility when the current grant is revoked.
      final beforeRevoke = await accepted('待办：撤权前');
      final revoked = await consent.revoke(
        ownerId: 'owner',
        aiProfileId: 'profile',
        expectedRevision: 1,
      );
      expect(revoked.isOk, isTrue);
      expect(
        (await observeMessage(beforeRevoke)).failureOrNull?.code,
        FailureCode.notFound,
      );

      final rows = await db.query('SELECT id FROM sticky_notes ORDER BY rowid');
      expect(rows, hasLength(5));
      final auditRaw = jsonEncode(await db.query('SELECT * FROM audit_log'));
      expect(auditRaw, isNot(contains('https://example.com/a')));
      final confirmed = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'all',
      );
      expect(confirmed.value['items'], hasLength(5));
    },
  );

  test(
    'list expires pending candidates on read, audits once, and hides terminal statuses',
    () async {
      final pending = await propose('待办：会过期的候选');
      clock.advance(const Duration(days: 8));
      final list = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'pending',
      );
      expect(list.value['items'], isEmpty);
      final row = (await db.query(
        'SELECT status FROM sticky_notes WHERE id=?',
        [pending['id']],
      )).single;
      expect(row['status'], 'expired');
      final audits = await db.query(
        "SELECT * FROM audit_log WHERE action='sticky.expire'",
      );
      expect(audits, hasLength(1));
      expect(
        (await service.decide(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: pending['id']! as String,
          decision: 'approve',
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      for (final status in ['bogus', '']) {
        expect(
          (await service.list(
            ownerAccountId: 'owner',
            aiAccountId: 'ai-account',
            status: status,
          )).failureOrNull?.code,
          FailureCode.invalidArgument,
        );
      }
      for (final limit in [0, 101]) {
        expect(
          (await service.list(
            ownerAccountId: 'owner',
            aiAccountId: 'ai-account',
            limit: limit,
          )).failureOrNull?.code,
          FailureCode.invalidArgument,
        );
      }
    },
  );

  test(
    'approve/reject are pending-only, CAS-safe by state, bump board once, and keep reminders offline until due',
    () async {
      final first = await propose('待办：第一条');
      final second = await propose('想法：第二条');
      final third = await propose('待办：第三条');
      final approved = (await approve(first['id']! as String)).value;
      final approvedNote = (approved['note']! as Map).cast<String, Object?>();
      expect(approved['boardRevision'], 1);
      expect(approvedNote['status'], 'confirmed');
      expect(approvedNote['revision'], 2);
      expect(approvedNote['boardRevision'], 1);
      expect(approvedNote['decidedAt'], clock.now().toUtc().toIso8601String());
      expect(
        (await service.reminders(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
        )).value['items'],
        isEmpty,
      );
      expect(
        (await approve(first['id']! as String)).failureOrNull?.code,
        FailureCode.conflict,
      );

      final rejected = await service.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: second['id']! as String,
        decision: 'reject',
      );
      expect(rejected.value['boardRevision'], 1);
      final rejectedNote = (rejected.value['note']! as Map)
          .cast<String, Object?>();
      expect(rejectedNote['status'], 'rejected');
      expect(rejectedNote['revision'], 2);

      final secondApproved = await approve(third['id']! as String);
      expect(secondApproved.value['boardRevision'], 2);

      final confirmed = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'all',
      );
      final statuses = {
        for (final raw in confirmed.value['items']! as List)
          (raw as Map)['id']: raw['status'],
      };
      expect(statuses, {first['id']: 'confirmed', third['id']: 'confirmed'});

      expect(
        (await service.decide(
          ownerAccountId: 'other',
          aiAccountId: 'other-ai',
          noteId: first['id']! as String,
          decision: 'approve',
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(
        (await service.decide(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: first['id']! as String,
          decision: 'maybe',
        )).failureOrNull?.code,
        FailureCode.invalidArgument,
      );
    },
  );

  test(
    'confirmed due is set/cleared with revision CAS, board bump and reminder reset only',
    () async {
      final pending = await propose('待办：设置到期');
      final approved = (await approve(pending['id']! as String)).value;
      final confirmed = (approved['note']! as Map).cast<String, Object?>();
      expect(confirmed['revision'], 2);
      expect(confirmed['boardRevision'], 1);

      final due = await patchDue(
        confirmed['id']! as String,
        expectedRevision: 2,
        dueAt: '2026-11-30T02:00:00.000Z',
        utcOffsetMinutes: 480,
      );
      expect(due['dueAt'], '2026-11-30T02:00:00.000Z');
      expect(due['utcOffsetMinutes'], 480);
      expect(due['revision'], 3);
      expect(due['boardRevision'], 2);
      expect(due['reminderDeliveredAt'], isNull);

      final stale = await service.patchDue(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: confirmed['id']! as String,
        expectedRevision: 2,
        dueAt: null,
        utcOffsetMinutes: null,
      );
      expect(stale.failureOrNull?.code, FailureCode.conflict);
      final unchanged = (await db.query(
        'SELECT due_at, revision FROM sticky_notes WHERE id=?',
        [confirmed['id']],
      )).single;
      expect(unchanged['due_at'], '2026-11-30T02:00:00.000Z');
      expect(unchanged['revision'], 3);

      final cleared = await patchDue(
        confirmed['id']! as String,
        expectedRevision: 3,
        dueAt: null,
        utcOffsetMinutes: null,
      );
      expect(cleared['dueAt'], isNull);
      expect(cleared['utcOffsetMinutes'], isNull);
      expect(cleared['revision'], 4);
      expect(cleared['boardRevision'], 3);

      for (final invalid in [
        (dueAt: '2026-11-30T02:00:00Z', offset: null),
        (dueAt: null, offset: 480),
        (dueAt: 'not-a-time', offset: 480),
        (dueAt: '2026-11-30T02:00:00Z', offset: 900),
        (dueAt: '2026-11-30T02:00:00', offset: 480),
      ]) {
        expect(
          (await service.patchDue(
            ownerAccountId: 'owner',
            aiAccountId: 'ai-account',
            noteId: confirmed['id']! as String,
            expectedRevision: 4,
            dueAt: invalid.dueAt,
            utcOffsetMinutes: invalid.offset,
          )).failureOrNull?.code,
          FailureCode.invalidArgument,
        );
      }

      final pendingTwo = await propose('待办：尚未确认');
      expect(
        (await service.patchDue(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: pendingTwo['id']! as String,
          expectedRevision: 1,
          dueAt: '2026-11-30T02:00:00Z',
          utcOffsetMinutes: 480,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
    },
  );

  test(
    'page reminders are confirmed/due/undelivered, ordered, bounded and ack is CAS',
    () async {
      final later = await confirmedWithDue(
        text: '待办：稍后到期',
        dueAt: '2026-11-29T03:00:00.000Z',
      );
      final earlier = await confirmedWithDue(
        text: '待办：已经到期',
        dueAt: '2026-11-29T02:00:00.000Z',
      );
      var due = await service.reminders(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
      );
      expect((due.value['items']! as List), hasLength(1));
      expect(
        ((due.value['items']! as List).single as Map)['id'],
        earlier['id'],
      );

      clock.advance(const Duration(hours: 2));
      due = await service.reminders(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
      );
      final items = (due.value['items']! as List)
          .map((raw) => (raw as Map).cast<String, Object?>())
          .toList();
      expect(items.map((note) => note['id']), [earlier['id'], later['id']]);

      final acked = await service.acknowledgeReminder(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: earlier['id']! as String,
        expectedRevision: earlier['revision']! as int,
      );
      expect(acked.isOk, isTrue, reason: '${acked.failureOrNull}');
      final ackNote = (acked.value['note']! as Map).cast<String, Object?>();
      expect(
        ackNote['reminderDeliveredAt'],
        clock.now().toUtc().toIso8601String(),
      );
      expect(ackNote['revision'], (earlier['revision']! as int) + 1);
      expect(ackNote['boardRevision'], earlier['boardRevision']);
      expect(acked.value['boardRevision'], earlier['boardRevision']);
      final afterAck = await service.reminders(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
      );
      expect(
        ((afterAck.value['items']! as List).single as Map)['id'],
        later['id'],
      );
      expect(
        (await service.acknowledgeReminder(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: earlier['id']! as String,
          expectedRevision: earlier['revision']! as int,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      final audits = await db.query(
        "SELECT * FROM audit_log WHERE action='sticky.reminderAck'",
      );
      expect(audits, hasLength(1));
    },
  );

  test('page reminders are bounded to 50 due items', () async {
    for (var i = 1; i <= 51; i++) {
      await confirmedWithDue(
        text: '待办：批量提醒$i',
        dueAt: '2026-11-29T02:00:00.000Z',
      );
    }
    final due = await service.reminders(
      ownerAccountId: 'owner',
      aiAccountId: 'ai-account',
    );
    expect((due.value['items']! as List), hasLength(50));
  });

  test(
    'confirmed board is capped at 100 and the 101st approval is atomic conflict',
    () async {
      for (var i = 1; i <= 100; i++) {
        final note = await propose('待办：板上第$i项');
        final result = await approve(note['id']! as String);
        expect(result.isOk, isTrue, reason: 'approve $i');
      }
      final full = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'confirmed',
        limit: 100,
      );
      expect(full.value['items'], hasLength(100));
      expect(full.value['boardRevision'], 100);

      final overflow = await propose('待办：第101项不可静默生效');
      final result = await approve(overflow['id']! as String);
      expect(result.failureOrNull?.code, FailureCode.conflict);
      final overflowRow = (await db.query(
        'SELECT status FROM sticky_notes WHERE id=?',
        [overflow['id']],
      )).single;
      expect(overflowRow['status'], 'pending');
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.approve'"),
        hasLength(100),
      );
      final after = await service.list(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        status: 'confirmed',
        limit: 100,
      );
      expect(after.value['items'], hasLength(100));
      expect(after.value['boardRevision'], 100);
      expect(
        (await db.query(
          "SELECT COUNT(*) AS count FROM sticky_notes WHERE status='confirmed'",
        )).single['count'],
        100,
      );
    },
  );

  test(
    'clear-all is CAS-bound, idempotent by operation id, and never clears another device addition on replay',
    () async {
      final first = await propose('待办：A');
      final second = await propose('想法：B');
      final pendingToClear = await propose('想法：C');
      final rejected = await propose('待办：D');
      await approve(first['id']! as String);
      await approve(second['id']! as String);
      await service.decide(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: rejected['id']! as String,
        decision: 'reject',
      );
      expect(
        (await service.list(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          status: 'all',
        )).value['boardRevision'],
        2,
      );

      final cleared = await service.clearAll(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        expectedBoardRevision: 2,
        clientOperationId: 'clear-op-1',
      );
      expect(cleared.value, {
        'clearedCount': 3,
        'boardRevision': 3,
        'applied': true,
      });
      expect(pendingToClear['status'], 'pending');
      final statuses = await db.query(
        'SELECT id, status FROM sticky_notes ORDER BY rowid',
      );
      expect(statuses.map((row) => row['status']), [
        'cleared',
        'cleared',
        'cleared',
        'rejected',
      ]);
      expect(
        (await service.list(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          status: 'all',
        )).value['items'],
        isEmpty,
      );
      expect(
        (await db.query('SELECT * FROM sticky_note_operations')).single,
        containsPair('client_operation_id', 'clear-op-1'),
      );

      // A new addition arrives after the clear (board revision becomes 4).
      final newer = await propose('想法：新设备新增');
      await approve(newer['id']! as String);
      expect(
        (await service.list(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          status: 'confirmed',
        )).value['boardRevision'],
        4,
      );

      // Replaying the first operation returns the first response, even though
      // the caller now sends a stale revision, and does not touch the new row.
      final replay = await service.clearAll(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        expectedBoardRevision: 2,
        clientOperationId: 'clear-op-1',
      );
      expect(replay.value, {
        'clearedCount': 3,
        'boardRevision': 3,
        'applied': true,
      });
      expect(
        (await db.query('SELECT status FROM sticky_notes WHERE id=?', [
          newer['id'],
        ])).single['status'],
        'confirmed',
      );
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.clear'"),
        hasLength(1),
      );

      // A new operation with a stale board revision performs zero writes.
      final conflict = await service.clearAll(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        expectedBoardRevision: 3,
        clientOperationId: 'clear-op-2',
      );
      expect(conflict.failureOrNull?.code, FailureCode.conflict);
      expect(
        await db.query(
          "SELECT * FROM sticky_note_operations WHERE client_operation_id='clear-op-2'",
        ),
        isEmpty,
      );
      expect(
        (await db.query('SELECT status FROM sticky_notes WHERE id=?', [
          newer['id'],
        ])).single['status'],
        'confirmed',
      );

      final applied = await service.clearAll(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        expectedBoardRevision: 4,
        clientOperationId: 'clear-op-2',
      );
      expect(applied.value['clearedCount'], 1);
      expect(applied.value['boardRevision'], 5);
      for (final bad in [
        (revision: -1, op: 'clear-op-3'),
        (revision: 5, op: ''),
        (revision: 5, op: 'not valid!'),
        (revision: 5, op: 'x' * 65),
      ]) {
        expect(
          (await service.clearAll(
            ownerAccountId: 'owner',
            aiAccountId: 'ai-account',
            expectedBoardRevision: bad.revision,
            clientOperationId: bad.op,
          )).failureOrNull?.code,
          FailureCode.invalidArgument,
        );
      }
    },
  );

  test(
    'classifier rejects explicit task questions but keeps declarative notes',
    () {
      for (final question in [
        '记得吗？',
        '待办是什么？',
        '待办怎么弄？',
        '记得？',
        '待办？',
        '待办是否要买牛奶？',
      ]) {
        expect(StickyNoteService.classify(question), isNull, reason: question);
      }
      expect(StickyNoteService.classify('待办：周五交报告')?.kind, 'todo');
      expect(StickyNoteService.classify('记得买牛奶')?.kind, 'promise');
      expect(StickyNoteService.classify('别忘了给妈妈打电话')?.kind, 'promise');
    },
  );

  test(
    'source consent stamp must match the current grant revision after reopen',
    () async {
      final stale = await accepted('待办：撤权前的旧来源');
      final revoked = await consent.revoke(
        ownerId: 'owner',
        aiProfileId: 'profile',
        expectedRevision: 1,
      );
      expect(revoked.isOk, isTrue);
      final reopened = await consent.open(
        ownerId: 'owner',
        aiProfileId: 'profile',
        expectedRevision: 2,
      );
      expect(reopened.isOk, isTrue);
      expect(
        (await observeMessage(stale)).failureOrNull?.code,
        FailureCode.notFound,
      );
      expect(await db.query('SELECT * FROM sticky_notes'), isEmpty);

      final current = await accepted('待办：重新授权后的新来源');
      final result = await observeMessage(current);
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      final rows = await db.query('SELECT * FROM sticky_notes');
      expect(rows, hasLength(1));
      expect(
        cipher
            .decrypt(
              rows.single['text']! as String,
              aad: 'sticky_notes:text:owner:ai-account:sticky-note-1',
            )
            .value,
        '待办：重新授权后的新来源',
      );
      final audit = await db.query('SELECT * FROM audit_log');
      expect(audit, hasLength(1));
      expect(audit.single['action'], 'sticky.propose');
    },
  );

  test(
    'upgrade refuses terminal or mismatched factory candidates and leaves note confirmed',
    () async {
      final note = await confirmedWithDue(
        text: '待办：stub 候选校验',
        dueAt: '2026-11-30T02:00:00.000Z',
      );
      final noteId = note['id']! as String;
      final expectedRevision = note['revision']! as int;

      StickyNoteService withCandidate(Map<String, Object?> candidate) =>
          StickyNoteService(
            database: db,
            cipher: cipher,
            clock: clock,
            writeAudit: SqliteAuditLog.recordInTransaction,
            createCommitmentCandidate: (request) async => Ok(candidate),
          );

      Map<String, Object?> candidateFrom(
        StickyCommitmentRequest request, {
        String status = 'candidate',
        String? title,
        String? startsAt,
        int? utcOffsetMinutes,
      }) => <String, Object?>{
        'id': 'candidate-stub-1',
        'status': status,
        'title': title ?? request.title,
        'startsAt': startsAt ?? request.startsAt,
        'utcOffsetMinutes': utcOffsetMinutes ?? request.utcOffsetMinutes,
        'evidenceLevel': 'user_stated',
        'confidence': 100,
        'quote': request.quote,
        // Keep it live so each case tests its named mismatch, not expiry.
        'candidateExpiresAt': '2026-12-06T02:00:00.000Z',
      };

      final request = StickyCommitmentRequest(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        title: note['text']! as String,
        startsAt: note['dueAt']! as String,
        utcOffsetMinutes: note['utcOffsetMinutes']! as int,
        quote: note['quote'] as String?,
        sourceMessageIds: (note['sourceMessageIds']! as List).cast<String>(),
        dedupeKey: 'sticky:$noteId',
      );
      final variants =
          <
            ({
              String label,
              String status,
              String? title,
              String? startsAt,
              int? utcOffsetMinutes,
            })
          >[
            (
              label: 'cancelled',
              status: 'cancelled',
              title: null,
              startsAt: null,
              utcOffsetMinutes: null,
            ),
            (
              label: 'confirmed',
              status: 'confirmed',
              title: null,
              startsAt: null,
              utcOffsetMinutes: null,
            ),
            (
              label: 'title mismatch',
              status: 'candidate',
              title: '被替换的候选标题',
              startsAt: null,
              utcOffsetMinutes: null,
            ),
            (
              label: 'startsAt mismatch',
              status: 'candidate',
              title: null,
              startsAt: '2026-12-01T02:00:00.000Z',
              utcOffsetMinutes: null,
            ),
            (
              label: 'offset mismatch',
              status: 'candidate',
              title: null,
              startsAt: null,
              utcOffsetMinutes: 0,
            ),
          ];

      for (final variant in variants) {
        final candidate = candidateFrom(
          request,
          status: variant.status,
          title: variant.title,
          startsAt: variant.startsAt,
          utcOffsetMinutes: variant.utcOffsetMinutes,
        );
        final result = await withCandidate(candidate).upgrade(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: noteId,
          expectedRevision: expectedRevision,
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.conflict,
          reason: variant.label,
        );
        final row = (await db.query(
          'SELECT status,upgraded_commitment_id FROM sticky_notes WHERE id=?',
          [noteId],
        )).single;
        expect(row['status'], 'confirmed', reason: variant.label);
        expect(row['upgraded_commitment_id'], isNull, reason: variant.label);
      }
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.upgrade'"),
        isEmpty,
      );
    },
  );

  test(
    'phase2 rereads the real commitment row and rejects post-factory races',
    () async {
      final variants =
          <({String label, Future<void> Function(String candidateId) mutate})>[
            (
              label: 'cancelled after phase1',
              mutate: (candidateId) async {
                await db.execute(
                  "UPDATE companion_commitments SET status='cancelled' WHERE id=?",
                  [candidateId],
                );
              },
            ),
            (
              label: 'confirmed after phase1',
              mutate: (candidateId) async {
                await db.execute(
                  "UPDATE companion_commitments SET status='confirmed' WHERE id=?",
                  [candidateId],
                );
              },
            ),
            (
              label: 'expired after phase1',
              mutate: (candidateId) async {
                await db.execute(
                  'UPDATE companion_commitments SET candidate_expires_at=? '
                  'WHERE id=?',
                  ['2026-11-28T02:00:00.000Z', candidateId],
                );
              },
            ),
            (
              label: 'invalid expiry after phase1',
              mutate: (candidateId) async {
                await db.execute(
                  'UPDATE companion_commitments SET candidate_expires_at=? '
                  'WHERE id=?',
                  ['not-a-time', candidateId],
                );
              },
            ),
            (
              label: 'startsAt mismatch after phase1',
              mutate: (candidateId) async {
                await db.execute(
                  'UPDATE companion_commitments SET starts_at=? WHERE id=?',
                  ['2026-12-01T02:00:00.000Z', candidateId],
                );
              },
            ),
          ];

      for (final variant in variants) {
        final note = await confirmedWithDue(
          text: '待办：phase2 真行 ${variant.label}',
          dueAt: '2026-11-30T02:00:00.000Z',
        );
        final noteId = note['id']! as String;
        final racing = StickyNoteService(
          database: db,
          cipher: cipher,
          clock: clock,
          writeAudit: SqliteAuditLog.recordInTransaction,
          createCommitmentCandidate: (request) async {
            final created = await commitments.createCandidate(
              ownerAccountId: request.ownerAccountId,
              aiAccountId: request.aiAccountId,
              title: request.title,
              startsAt: request.startsAt,
              utcOffsetMinutes: request.utcOffsetMinutes,
              evidenceLevel: 'user_stated',
              source: 'chat_rule',
              confidence: 100,
              quote: request.quote,
              sourceMessageIds: request.sourceMessageIds,
              dedupeKey: request.dedupeKey,
            );
            expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
            final candidate = (created.value['commitment']! as Map)
                .cast<String, Object?>();
            // Mutate the real row only after the factory returned its live map.
            await variant.mutate(candidate['id']! as String);
            return Ok(candidate);
          },
          readCommitmentCandidate:
              (
                tx, {
                required ownerAccountId,
                required aiAccountId,
                required commitmentId,
              }) => commitments.readForStickyInTransaction(
                tx,
                ownerAccountId: ownerAccountId,
                aiAccountId: aiAccountId,
                commitmentId: commitmentId,
              ),
        );
        final result = await racing.upgrade(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: noteId,
          expectedRevision: note['revision']! as int,
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.conflict,
          reason: variant.label,
        );
        final row = (await db.query(
          'SELECT status,upgraded_commitment_id FROM sticky_notes WHERE id=?',
          [noteId],
        )).single;
        expect(row['status'], 'confirmed', reason: variant.label);
        expect(row['upgraded_commitment_id'], isNull, reason: variant.label);
      }
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.upgrade'"),
        isEmpty,
      );
    },
  );

  test(
    'upgrade rejects expired, missing, malformed or exactly-now candidate expiry',
    () async {
      final note = await confirmedWithDue(
        text: '待办：候选有效期校验',
        dueAt: '2026-11-30T02:00:00.000Z',
      );
      final noteId = note['id']! as String;
      final expectedRevision = note['revision']! as int;
      final variants = <({String label, String? candidateExpiresAt})>[
        (label: 'expired', candidateExpiresAt: '2026-11-28T02:00:00.000Z'),
        (label: 'exactly now', candidateExpiresAt: '2026-11-29T02:00:00.000Z'),
        (label: 'malformed', candidateExpiresAt: 'not-a-time'),
        (label: 'missing', candidateExpiresAt: null),
      ];

      for (final variant in variants) {
        final serviceWithExpiry = StickyNoteService(
          database: db,
          cipher: cipher,
          clock: clock,
          writeAudit: SqliteAuditLog.recordInTransaction,
          createCommitmentCandidate: (request) async {
            final candidate = <String, Object?>{
              'id': 'candidate-expiry-stub-1',
              'status': 'candidate',
              'title': request.title,
              'startsAt': request.startsAt,
              'utcOffsetMinutes': request.utcOffsetMinutes,
            };
            final expiry = variant.candidateExpiresAt;
            if (expiry != null) candidate['candidateExpiresAt'] = expiry;
            return Ok(candidate);
          },
        );
        final result = await serviceWithExpiry.upgrade(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: noteId,
          expectedRevision: expectedRevision,
        );
        expect(
          result.failureOrNull?.code,
          FailureCode.conflict,
          reason: variant.label,
        );
        final row = (await db.query(
          'SELECT status,upgraded_commitment_id FROM sticky_notes WHERE id=?',
          [noteId],
        )).single;
        expect(row['status'], 'confirmed', reason: variant.label);
        expect(row['upgraded_commitment_id'], isNull, reason: variant.label);
      }
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.upgrade'"),
        isEmpty,
      );
    },
  );

  test(
    'upgrade refuses a note due change that races between the two phases',
    () async {
      final note = await confirmedWithDue(
        text: '待办：phase2 前到期变化',
        dueAt: '2026-11-30T02:00:00.000Z',
      );
      final noteId = note['id']! as String;
      final expectedRevision = note['revision']! as int;
      late Map<String, Object?> racingCandidate;
      final racing = StickyNoteService(
        database: db,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
        createCommitmentCandidate: (request) async {
          await db.execute('UPDATE sticky_notes SET due_at=? WHERE id=?', [
            '2026-12-01T02:00:00.000Z',
            noteId,
          ]);
          racingCandidate = <String, Object?>{
            'id': 'candidate-stub-2',
            'status': 'candidate',
            'title': request.title,
            'startsAt': request.startsAt,
            'utcOffsetMinutes': request.utcOffsetMinutes,
            // Keep the candidate live so phase2's due comparison is tested.
            'candidateExpiresAt': '2026-12-06T02:00:00.000Z',
          };
          return Ok(racingCandidate);
        },
        readCommitmentCandidate:
            (
              tx, {
              required ownerAccountId,
              required aiAccountId,
              required commitmentId,
            }) async => Ok(racingCandidate),
      );
      final result = await racing.upgrade(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: noteId,
        expectedRevision: expectedRevision,
      );
      expect(result.failureOrNull?.code, FailureCode.conflict);
      final row = (await db.query(
        'SELECT status,due_at,upgraded_commitment_id FROM sticky_notes '
        'WHERE id=?',
        [noteId],
      )).single;
      expect(row['status'], 'confirmed');
      expect(row['due_at'], '2026-12-01T02:00:00.000Z');
      expect(row['upgraded_commitment_id'], isNull);
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.upgrade'"),
        isEmpty,
      );
    },
  );

  test(
    'upgrade creates one FR-53 candidate only, keeps it pending, retries idempotently and never bypasses approval',
    () async {
      final note = await confirmedWithDue(text: '待办：升级成约定');
      final upgraded = await service.upgrade(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: note['id']! as String,
        expectedRevision: note['revision']! as int,
      );
      expect(upgraded.isOk, isTrue, reason: '${upgraded.failureOrNull}');
      final upgradedNote = (upgraded.value['note']! as Map)
          .cast<String, Object?>();
      final candidate = (upgraded.value['commitment']! as Map)
          .cast<String, Object?>();
      expect(upgradedNote['status'], 'upgraded');
      expect(upgradedNote['upgradedCommitmentId'], candidate['id']);
      expect(upgradedNote['revision'], (note['revision']! as int) + 1);
      expect(
        upgradedNote['boardRevision'],
        (note['boardRevision']! as int) + 1,
      );
      expect(candidate['status'], 'candidate');
      expect(candidate['title'], '待办：升级成约定');
      expect(candidate['startsAt'], note['dueAt']);
      expect(candidate['utcOffsetMinutes'], 480);
      expect(candidate['evidenceLevel'], 'user_stated');
      expect(candidate['confidence'], 100);

      final rows = await db.query(
        "SELECT id, dedupe_key, status FROM companion_commitments",
      );
      expect(rows, hasLength(1));
      expect(rows.single['dedupe_key'], 'sticky:${note['id']}');
      expect(rows.single['status'], 'candidate');

      final retry = await service.upgrade(
        ownerAccountId: 'owner',
        aiAccountId: 'ai-account',
        noteId: note['id']! as String,
        expectedRevision: note['revision']! as int,
      );
      expect(retry.failureOrNull?.code, FailureCode.conflict);
      expect(
        await db.query('SELECT * FROM companion_commitments'),
        hasLength(1),
      );

      final pending = await propose('待办：没有到期不能升级');
      expect(
        (await service.upgrade(
          ownerAccountId: 'owner',
          aiAccountId: 'ai-account',
          noteId: pending['id']! as String,
          expectedRevision: 1,
        )).failureOrNull?.code,
        FailureCode.conflict,
      );

      // The candidate still requires the existing FR-53 inbox approval and is
      // not auto-confirmed by the sticky upgrade.
      expect(
        (await db.query('SELECT status FROM companion_commitments WHERE id=?', [
          candidate['id'],
        ])).single['status'],
        'candidate',
      );
      expect(
        (await db.query(
          'SELECT * FROM companion_commitment_reminders WHERE commitment_id=?',
          [candidate['id']],
        )),
        isEmpty,
      );
    },
  );
}
