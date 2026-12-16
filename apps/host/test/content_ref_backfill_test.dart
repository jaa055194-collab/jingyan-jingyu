import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/moments/moments_service.dart';
import 'package:jingyu_host/src/references/content_ref_backfill.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

Future<({int freeBytes, int totalBytes})> _ampleDisk() async =>
    (freeBytes: 1 << 40, totalBytes: 1 << 40);

void main() {
  late Directory dir;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late ContentReferenceService refs;
  late AttachmentService attachments;
  late ContentRefBackfillService backfill;
  late CombinedMembership membership;

  const alice = 'acct-alice';
  const bob = 'acct-bob';
  const carol = 'acct-carol';
  const ai = 'acct-ai';

  Future<void> seedAccount(String id, {String kind = 'human'}) async {
    await db.execute(
      'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
      'password_hash, failed_passwords, locked_until) '
      'VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
      [id, id, kind, kind == 'human' ? 'hash' : null],
    );
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('content-backfill-');
    db = await SqliteDatabase.open(
      '${dir.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 2, 9));
    refs = ContentReferenceService(database: db, cipher: cipher, clock: clock);
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${dir.path}/media',
      clock: clock,
      diskSpace: _ampleDisk,
    )..references = refs;
    final direct = PrivateConversations(db: db, clock: clock);
    final conversations = ConversationService(
      database: db,
      clock: clock,
      cipher: cipher,
      headSeq: (tx, conversation) async => 0,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: direct,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    final moments = MomentService(
      database: db,
      cipher: cipher,
      clock: clock,
      references: refs,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    refs.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
      momentVisibleInTransaction: moments.visibleMomentInTransaction,
    );
    backfill = ContentRefBackfillService(
      database: db,
      cipher: cipher,
      references: refs,
      clock: clock,
    );
    for (final account in [alice, bob, carol]) {
      await seedAccount(account);
    }
    await seedAccount(ai, kind: 'ai');
    await db.execute(
      'INSERT INTO ai_operator(ai_id, operator_id) VALUES (?, ?)',
      [ai, alice],
    );
    // Group with alice (owner), bob (member) and a member without a group.
    await db.execute(
      "INSERT INTO social_conversations(id, owner_account_id, name, "
      "history_visibility, created_at) VALUES ('group-1', ?, 'g', 'joined', 1)",
      [alice],
    );
    for (final member in [alice, bob]) {
      await db.execute(
        'INSERT INTO social_members(conversation_id, account_id, joined_at, '
        'first_visible_seq) VALUES (?, ?, 1, 1)',
        ['group-1', member],
      );
    }
    // B-C direct conversation; A is deliberately not a member.
    await db.execute(
      'INSERT INTO direct_conversations(id, account_low, account_high, created_at) '
      "VALUES ('direct-bc', ?, ?, 1)",
      [bob, carol],
    );
    await db.execute(
      'INSERT INTO friendships(account_low, account_high, created_at) '
      'VALUES (?, ?, 1)',
      [ai, bob],
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await dir.delete(recursive: true);
  });

  int counter = 0;
  Future<String> attachment(
    String owner,
    String conversationId, {
    String kind = 'image',
    String mime = 'image/png',
    String? id,
  }) async {
    counter++;
    final attachmentId = id ?? 'att-$counter';
    final bytes = utf8.encode('bytes-$counter');
    await db.execute(
      'INSERT INTO attachments(id, owner_account_id, conversation_id, kind, '
      "mime, size, sha256, rel_path, extraction_status, created_at) "
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        attachmentId,
        owner,
        conversationId,
        kind,
        mime,
        bytes.length,
        sha256Hex(bytes),
        '$owner/$attachmentId',
        'unsupported',
        '2026-12-01T00:00:00.000Z',
      ],
    );
    return attachmentId;
  }

  Future<void> message({
    required String id,
    required String conversationId,
    required String senderId,
    required String attachmentId,
    int seq = 1,
    bool recalled = false,
    String kind = 'image',
  }) async {
    final sealed = cipher.encrypt(
      jsonEncode(
        recalled ? {'recalled': true} : {'attachmentId': attachmentId},
      ),
      aad: 'messages:body:$id',
    );
    await db.execute(
      'INSERT INTO messages(message_id, conversation_id, seq, sender_id, '
      "client_msg_id, kind, body, sent_at, recalled_at, revision) "
      "VALUES (?, ?, ?, ?, ?, ?, ?, '2026-12-01T00:00:00.000Z', ?, 0)",
      [
        id,
        conversationId,
        seq,
        senderId,
        id,
        kind,
        sealed,
        recalled ? '2026-12-02T00:00:00.000Z' : null,
      ],
    );
  }
  Future<List<Map<String, Object?>>> refsOf(String kind) =>
      db.query('SELECT * FROM content_refs WHERE source_kind = ?', [kind]);

  test('legacy rows backfill, reconcile, shadow compare and cut over', () async {
    // Every source kind exists in the legacy DB without any reference row.
    final a1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-group',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
    );
    final r1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-recalled',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: r1,
      seq: 2,
      recalled: true,
    );
    final f1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-flash',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: f1,
      seq: 3,
      kind: 'flash',
    );
    await message(
      id: 'msg-dangling',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: 'att-missing',
      seq: 4,
    );
    final bc = await attachment(bob, 'direct-bc');
    await message(
      id: 'msg-direct',
      conversationId: 'direct-bc',
      senderId: bob,
      attachmentId: bc,
    );

    final gf = await attachment(alice, 'group-1', kind: 'file', mime: 'text/plain');
    await db.execute(
      'INSERT INTO group_files(id, conversation_id, uploader_id, '
      'attachment_id, name, created_at) VALUES (?, ?, ?, ?, ?, ?)',
      ['file-1', 'group-1', alice, gf, 'name', '2026-12-01T00:00:00.000Z'],
    );
    final ga = await attachment(alice, 'group-1');
    await db.execute(
      'INSERT INTO group_album_items(id, conversation_id, uploader_id, '
      'attachment_id, caption, created_at) VALUES (?, ?, ?, ?, ?, ?)',
      ['album-1', 'group-1', alice, ga, null, '2026-12-01T00:00:00.000Z'],
    );
    final ma = await attachment(ai, 'group-none');
    await db.execute(
      'INSERT INTO moments(id, author_account_id, visibility, body, seq, '
      'created_at, attachment_id, generated) VALUES (?, ?, ?, ?, ?, ?, ?, 1)',
      [
        'moment-1',
        ai,
        'friends',
        cipher.encrypt('generated', aad: '$ai|moment-1'),
        1,
        1,
        ma,
      ],
    );
    final go = await attachment(alice, 'group-none');
    for (final generation in [
      {'id': 'gen-completed', 'status': 'completed', 'attachment': go},
      {'id': 'gen-pending', 'status': 'generating', 'attachment': null},
    ]) {
      await db.execute(
        'INSERT INTO image_generations(id, owner_id, ai_profile_id, '
        'ai_account_id, request_id, request_payload, status, usage_day, '
        'provider_id, model, attachment_id, created_at) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          generation['id'],
          alice,
          'profile-1',
          alice,
          'req-${generation['id']}',
          '{}',
          generation['status'],
          '2026-12-01',
          'provider',
          'model',
          generation['attachment'],
          '2026-12-01T00:00:00.000Z',
        ],
      );
    }
    final of = await attachment(alice, 'group-none', kind: 'text', mime: 'text/plain');
    await db.execute(
      'INSERT INTO owner_files(owner_id, attachment_id, run_id, idempotency_key, '
      'name, mime, size, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
      [
        alice,
        of,
        'run-1',
        'run-1-file',
        _encryptedName(alice, of),
        'text/plain',
        5,
        '2026-12-01T00:00:00.000Z',
      ],
    );

    expect(await refs.visibleAttachmentIds(alice), isEmpty);

    final result = await backfill.runAndCutover();
    expect(result['cutover'], isTrue);
    final shadow = result['shadow'] as Map<String, Object?>;
    expect(shadow['passed'], isTrue);
    expect(shadow['mismatchCount'], 0);
    expect(await refs.unifiedReadsEnabled(), isTrue);

    // msg-group and msg-direct (the recalled/flash/dangling rows are excluded).
    expect(await refsOf('message'), hasLength(2));
    expect(await refsOf('group_file'), hasLength(1));
    expect(await refsOf('group_album'), hasLength(1));
    expect(await refsOf('moment'), hasLength(1));
    expect(await refsOf('generated_image'), hasLength(1));
    expect(await refsOf('agent_artifact'), hasLength(1));

    final reconciliation = await backfill.reconcile();
    expect(reconciliation['reconciled'], isTrue);
    final inventory = await backfill.inventory();
    expect(inventory['message']!.eligible, 2);
    expect(inventory['message']!.missing, 0);
    expect(inventory['message']!.danglingRefs, 0);
    expect(inventory['message']!.excluded, 3);
    expect(inventory['generated_image']!.eligible, 1);
    expect(inventory['generated_image']!.excluded, 1);
    expect(inventory['agent_artifact']!.eligible, 1);

    // B-C direct chat: only current members can resolve; A is not a member.
    final directRef = await db.query(
      'SELECT * FROM content_refs WHERE source_id = ?',
      ['msg-direct'],
    );
    expect(directRef.length, 1);
    final refId = directRef.single['ref_id'] as String;
    expect((await refs.decide(principal: bob, refId: refId)).visible, isTrue);
    expect((await refs.decide(principal: carol, refId: refId)).visible, isTrue);
    expect((await refs.decide(principal: alice, refId: refId)).visible, isFalse);
    expect(
      (await refs.resolveAttachment(principal: alice, attachmentId: bc)).isErr,
      isTrue,
    );

    // Moment image follows live friendship, not just ownership.
    final momentRef = (await refsOf('moment')).single;
    expect(
      (await refs.decide(principal: bob, refId: momentRef['ref_id']! as String)).visible,
      isTrue,
    );
    expect(
      (await refs.decide(principal: carol, refId: momentRef['ref_id']! as String)).visible,
      isFalse,
    );
    expect(
      (await refs.resolveAttachment(principal: alice, attachmentId: a1)).isOk,
      isTrue,
    );
  });

  test('backfill is idempotent, never revives revoked refs or lowers revisions', () async {
    final a1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-revoked',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
      recalled: true,
    );
    await db.transaction((tx) async {
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-revoked',
        slot: 'attachment',
        attachmentId: a1,
        scopeId: 'group-1',
        state: ContentRefState.revoked,
        sourceSeq: 1,
      );
    });
    final a2 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-edited',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a2,
      seq: 2,
    );
    await db.transaction((tx) async {
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-edited',
        slot: 'attachment',
        attachmentId: a1,
        scopeId: 'group-1',
        sourceSeq: 2,
      );
      // Slot replaced by a newer attachment: revision goes to 2.
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-edited',
        slot: 'attachment',
        attachmentId: a2,
        scopeId: 'group-1',
        sourceSeq: 2,
      );
    });

    await backfill.registerAll();
    await backfill.backfill();
    await backfill.backfill();
    final revoked = (await db.query(
      'SELECT * FROM content_refs WHERE source_id = ?',
      ['msg-revoked'],
    )).single;
    expect(revoked['state'], ContentRefState.revoked);
    final edited = (await db.query(
      'SELECT * FROM content_refs WHERE source_id = ?',
      ['msg-edited'],
    )).single;
    expect(edited['attachment_id'], a2);
    expect(edited['revision'], 2);
    expect(await refsOf('message'), hasLength(2));
    final reconciliation = await backfill.reconcile();
    expect(reconciliation['reconciled'], isTrue);
    final inventory = await backfill.inventory();
    expect(inventory['message']!.missing, 0);
    expect(inventory['message']!.danglingRefs, 0);
  });

  test('attachment deletion revokes all refs and hides every read surface', () async {
    final a1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-delete',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
    );
    await backfill.registerAll();
    await backfill.backfill();
    expect((await refsOf('message')).single['state'], ContentRefState.active);

    final deleted = await attachments.deleteAttachment(
      ownerAccountId: alice,
      attachmentId: a1,
    );
    expect(deleted.isOk, isTrue);
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-delete',
        slot: 'attachment',
      )).reason,
      'state:deleted',
    );
    expect(await refs.visibleAttachmentIds(alice), isEmpty);
    expect(
      (await refs.resolveAttachment(principal: alice, attachmentId: a1)).isErr,
      isTrue,
    );
    final reconciliation = await backfill.reconcile();
    expect(reconciliation['reconciled'], isTrue);
    expect((await backfill.inventory())['message']!.eligible, 0);
  });

  test('rollback restores legacy reads for unindexed rows without reviving撤权', () async {
    final a1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-cutover',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
    );
    final result = await backfill.runAndCutover();
    expect(result['cutover'], isTrue);

    final legacy = await attachment(alice, 'group-1');
    await message(
      id: 'msg-legacy',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: legacy,
      seq: 2,
    );
    await db.execute('DELETE FROM content_refs WHERE source_id = ?', ['msg-legacy']);

    await backfill.rollback();
    expect(await refs.unifiedReadsEnabled(), isFalse);
    expect(await refs.visibleAttachmentIds(alice), isNull);
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-legacy',
        slot: 'attachment',
      )).visible,
      isTrue,
      reason: 'legacy per-source read restored',
    );
    expect(
      (await refs.resolveAttachment(principal: alice, attachmentId: legacy)).isErr,
      isTrue,
      reason: 'retired raw-detail route keeps requiring evidence',
    );
    await db.transaction((tx) async {
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-legacy',
        slot: 'attachment',
        attachmentId: legacy,
        scopeId: 'group-1',
        state: ContentRefState.revoked,
        sourceSeq: 2,
      );
    });
    expect(
      (await refs.decideSource(
        principal: alice,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-legacy',
        slot: 'attachment',
      )).reason,
      'state:revoked',
    );
  });

  test('shadow comparison rejects tampered references and blocks cutover', () async {
    final a1 = await attachment(alice, 'group-1');
    final a2 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-tampered',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
    );
    await db.transaction((tx) async {
      await refs.putRefInTransaction(
        tx,
        sourceKind: ContentRefKind.message,
        sourceId: 'msg-tampered',
        slot: 'attachment',
        attachmentId: a2,
        scopeId: 'group-1',
        sourceSeq: 1,
      );
    });
    final shadow = await backfill.shadowCompare(
      principals: [alice, bob],
      maxRefs: 10,
    );
    expect(shadow.passed, isFalse);
    expect(shadow.mismatches, isNotEmpty);
    expect(shadow.mismatches.first.refId, startsWith('ref_'));
    final result = await backfill.runAndCutover(shadowPrincipals: [alice, bob]);
    expect(result['cutover'], isFalse);
    expect(await refs.unifiedReadsEnabled(), isTrue);
  });

  test('ReferenceUpgradeModule startup backfills and cuts over idempotently', () async {
    final a1 = await attachment(alice, 'group-1');
    await message(
      id: 'msg-startup',
      conversationId: 'group-1',
      senderId: alice,
      attachmentId: a1,
    );
    final module = ReferenceUpgradeModule(backfill: backfill);
    expect(module.name, 'reference_upgrade');
    await module.start();
    final rows = await db.query(
      "SELECT name, status, read_version, write_version, writer_enabled "
      "FROM storage_upgrades WHERE name LIKE 'content_refs.%' ORDER BY name",
    );
    expect(rows, hasLength(6));
    for (final row in rows) {
      expect(row['status'], 'verified');
      expect(row['read_version'], 2);
      expect(row['write_version'], 2);
      expect(row['writer_enabled'], 1);
    }
    expect(await refs.unifiedReadsEnabled(), isTrue);
    expect(await refsOf('message'), hasLength(1));
    // Second startup is a no-op.
    await module.start();
    expect(await refsOf('message'), hasLength(1));
  });
}

String _encryptedName(String owner, String attachmentId) => 'sealed';
String sha256Hex(List<int> bytes) => sha256.convert(bytes).toString();

