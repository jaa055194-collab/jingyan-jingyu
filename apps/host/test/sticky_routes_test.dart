/// CR-12 便利贴认证 HTTP、默认装配与 FR-56 收件箱集成测试。
///
/// 使用真实默认宿主装配（buildHost）、真实 SQLite/AES、认证 pipeline 与
/// FakeClock，覆盖 §2.3 路由/参数/身份边界、默认模块/迁移 812/观察者 fanout、
/// 未确认不固定不提醒、确认后上板、到期修改、页面提醒 ack、清空 operation、
/// 升级 FR-53 candidate 再审批，以及旧三类收件箱行为不变。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/accepted_message_observer.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'dispatch_idle_support.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';
  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

const _stickyFields = <String>{
  'id',
  'aiAccountId',
  'conversationId',
  'kind',
  'text',
  'quote',
  'sourceMessageIds',
  'status',
  'revision',
  'boardRevision',
  'dueAt',
  'utcOffsetMinutes',
  'createdAt',
  'updatedAt',
  'decidedAt',
  'proposalExpiresAt',
  'upgradedCommitmentId',
  'reminderDeliveredAt',
};

void main() {
  const password = 'sticky-routes-test-password';
  late Directory directory;
  late Host host;
  late Database db;
  late AccountsDomain accounts;
  late FakeClock clock;
  late String ownerToken;
  late String otherToken;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;
  late String ownerProfileId;
  late String conversationId;
  var sourceSeq = 0;

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String>? query,
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query ?? const {},
    ),
  );

  String aiPath(String pattern, String aiId) =>
      pattern.replaceFirst('{aiId}', Uri.encodeComponent(aiId));

  String notePath(String pattern, String aiId, String noteId) => aiPath(
    pattern,
    aiId,
  ).replaceFirst('{noteId}', Uri.encodeComponent(noteId));

  Future<Map<String, Object?>> expectOk(
    HostResponse response, {
    int status = 200,
  }) async {
    expect(response.status, status, reason: response.encodeBody());
    if (response.json == null) return const <String, Object?>{};
    return (response.json! as Map).cast<String, Object?>();
  }

  StickyNoteService sticky() => host.registry.services.get<StickyNoteService>();

  Future<void> createAccounts() async {
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;
    final identity = await AiIdentityResolver.forOwner(
      ownerId: ownerId,
      db: db,
    ).register(AccountId.parse(ownerAiId));
    expect(identity.isOk, isTrue, reason: '${identity.failureOrNull}');
    ownerProfileId = identity.value.profileId.value;
    conversationId =
        (await OwnerAiDirectConsent(database: db, clock: clock).open(
              ownerId: ownerId,
              aiProfileId: ownerProfileId,
              expectedRevision: 0,
            )).value['conversationId']
            as String;
  }

  Future<StoredMessage> accepted(String text) async {
    final id = 'sticky-route-message-${++sourceSeq}';
    await db.execute(
      'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
      [id, ownerId, ownerProfileId, ownerAiId, conversationId, 1],
    );
    return StoredMessage(
      conversationId: conversationId,
      seq: sourceSeq,
      messageId: id,
      senderId: ownerId,
      clientMsgId: 'sticky-route-client-$sourceSeq',
      kind: MessageKind.text,
      body: {'text': text},
      sentAt: clock.now().toUtc(),
    );
  }

  Future<Map<String, Object?>> propose(String text) async {
    final result = await sticky().proposeFromAcceptedMessage(
      message: await accepted(text),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return (result.value['note']! as Map).cast<String, Object?>();
  }

  Future<void> relogin() async {
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('sticky-routes-');
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    sourceSeq = 0;
    await createAccounts();
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  test(
    'default assembly, migration 812 restart, service provider and observer fanout are wired',
    () async {
      expect(await db.schemaVersion(), greaterThanOrEqualTo(812));
      expect(host.registry.moduleNames, contains('sticky_notes'));
      expect(host.registry.services.maybeGet<StickyNoteService>(), isNotNull);
      final tables = await db.query(
        "SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'sticky%'",
      );
      expect(
        tables.map((row) => row['name']).toSet(),
        containsAll([
          'sticky_notes',
          'sticky_note_boards',
          'sticky_note_operations',
        ]),
      );

      // The registered fanout observer (not a test-only direct service call)
      // writes one pending candidate and is idempotent on replay.
      final message = await accepted('待办：通过默认观察者生成');
      final observer = host.registry.services.get<AcceptedMessageObserver>();
      await observer.onAccepted(message);
      await observer.onAccepted(message);
      final rows = await db.query('SELECT * FROM sticky_notes');
      expect(rows, hasLength(1));
      expect(rows.single['status'], 'pending');
      expect(
        (await db.query(
          "SELECT * FROM audit_log WHERE action='sticky.propose'",
        )),
        hasLength(1),
      );

      await host.shutdown();
      final restarted = await buildHost(
        config: HostConfig(dataDir: directory.path),
        clock: clock,
      );
      addTearDown(restarted.shutdown);
      final restartedDb = restarted.registry.services.get<Database>();
      expect(await restartedDb.schemaVersion(), greaterThanOrEqualTo(812));
      expect(
        await restartedDb.query(
          'SELECT version FROM schema_migrations WHERE version=812',
        ),
        hasLength(1),
      );
    },
  );

  test(
    'owner-DM send through MessagesModule reaches the default fanout observer end-to-end',
    () async {
      final sendPath = Routes.messages.replaceFirst(
        '{conversationId}',
        Uri.encodeComponent(conversationId),
      );
      Future<HostResponse> send(String clientMsgId) => call(
        'POST',
        sendPath,
        token: ownerToken,
        body: {
          'clientMsgId': clientMsgId,
          'kind': 'text',
          'body': {'text': '记得端到端买牛奶'},
        },
      );

      final sent = await expectOk(await send('sticky-http-end-to-end-1'));
      expect(sent['duplicate'], isFalse);
      await waitForDispatchIdle(host);
      final sourceRows = await db.query(
        'SELECT * FROM owner_ai_direct_sources',
      );
      expect(sourceRows, hasLength(1));
      expect(sourceRows.single['owner_account_id'], ownerId);
      expect(sourceRows.single['ai_account_id'], ownerAiId);
      final stickyRows = await db.query('SELECT * FROM sticky_notes');
      expect(stickyRows, hasLength(1));
      expect(stickyRows.single['status'], 'pending');
      final pending = await expectOk(
        await call(
          'GET',
          aiPath(Routes.aiStickyNotes, ownerAiId),
          token: ownerToken,
          query: const {'status': 'pending'},
        ),
      );
      expect(((pending['items']! as List).single as Map)['text'], '记得端到端买牛奶');
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.propose'"),
        hasLength(1),
      );

      // A duplicate message send is a no-op and does not observe twice.
      final duplicate = await expectOk(await send('sticky-http-end-to-end-1'));
      expect(duplicate['duplicate'], isTrue);
      expect(await db.query('SELECT * FROM sticky_notes'), hasLength(1));
      expect(
        await db.query("SELECT * FROM audit_log WHERE action='sticky.propose'"),
        hasLength(1),
      );
    },
  );

  test(
    'auth, strict query/body validation and cross-owner are 401/400/404',
    () async {
      final list = aiPath(Routes.aiStickyNotes, ownerAiId);
      expect((await call('GET', list)).status, 401);
      expect(
        (await call(
          'GET',
          aiPath(Routes.aiStickyNotes, 'bad!id'),
          token: ownerToken,
        )).status,
        400,
      );
      expect(
        (await call(
          'GET',
          aiPath(Routes.aiStickyNotes, otherAiId),
          token: ownerToken,
        )).status,
        404,
      );
      for (final query in [
        {'unknown': '1'},
        {'status': 'rejected'},
        {'status': 'confirmed', 'limit': '0'},
        {'status': 'confirmed', 'limit': '101'},
        {'status': 'confirmed', 'limit': 'nope'},
      ]) {
        expect(
          (await call('GET', list, token: ownerToken, query: query)).status,
          400,
          reason: '$query',
        );
      }
      expect(
        (await call(
          'GET',
          aiPath(Routes.aiStickyNoteReminders, ownerAiId),
          token: ownerToken,
          query: const {'limit': '1'},
        )).status,
        400,
      );

      final note = await propose('待办：路由校验');
      final id = note['id']! as String;
      final decision = notePath(Routes.aiStickyNoteDecision, ownerAiId, id);
      final patch = notePath(Routes.aiStickyNote, ownerAiId, id);
      final upgrade = notePath(Routes.aiStickyNoteUpgrade, ownerAiId, id);
      final ack = notePath(Routes.aiStickyNoteReminderAck, ownerAiId, id);
      for (final malformed in [
        await call('POST', decision, token: ownerToken, body: const {}),
        await call(
          'POST',
          decision,
          token: ownerToken,
          body: const {'decision': 'approve', 'extra': 1},
        ),
        await call(
          'POST',
          decision,
          token: ownerToken,
          body: const {'decision': 'approve'},
          query: const {'x': '1'},
        ),
        await call(
          'PATCH',
          patch,
          token: ownerToken,
          body: const {'expectedRevision': 1, 'dueAt': null},
        ),
        await call(
          'PATCH',
          patch,
          token: ownerToken,
          body: const {
            'expectedRevision': 1,
            'dueAt': '2026-11-30T02:00:00Z',
            'utcOffsetMinutes': 480,
            'extra': true,
          },
        ),
        await call('POST', upgrade, token: ownerToken, body: const {}),
        await call('POST', ack, token: ownerToken, body: const {'x': 1}),
        await call(
          'DELETE',
          list,
          token: ownerToken,
          body: const {
            'expectedBoardRevision': 0,
            'clientOperationId': 'bad id!',
          },
        ),
        await call(
          'DELETE',
          list,
          token: ownerToken,
          body: const {
            'expectedBoardRevision': -1,
            'clientOperationId': 'ok-id',
          },
        ),
        await call(
          'DELETE',
          list,
          token: ownerToken,
          body: const {'expectedBoardRevision': 0},
        ),
      ]) {
        expect(malformed.status, 400, reason: malformed.encodeBody());
      }
      expect(
        (await call(
          'POST',
          decision,
          token: otherToken,
          body: const {'decision': 'approve'},
        )).status,
        404,
      );
      expect(
        (await call(
          'POST',
          notePath(Routes.aiStickyNoteDecision, ownerAiId, 'bad!id'),
          token: ownerToken,
          body: const {'decision': 'approve'},
        )).status,
        400,
      );
    },
  );

  test(
    'candidate inbox approval, due edit, page reminder ack, upgrade to FR-53 candidate and clear CAS operation',
    () async {
      final first = await propose('待办：周五交报告');
      final second = await propose('想法：周末去海边');
      final third = await propose('待办：待清空的目标');
      final listPath = aiPath(Routes.aiStickyNotes, ownerAiId);
      final inboxPath = aiPath(Routes.aiProposalInbox, ownerAiId);

      final pendingList = await expectOk(
        await call(
          'GET',
          listPath,
          token: ownerToken,
          query: const {'status': 'pending', 'limit': '100'},
        ),
      );
      expect(pendingList['boardRevision'], 0);
      final pendingItems = (pendingList['items']! as List)
          .map((raw) => (raw as Map).cast<String, Object?>())
          .toList();
      expect(pendingItems, hasLength(3));
      expect(pendingItems.first.keys.toSet(), _stickyFields);
      expect(pendingItems.first['status'], 'pending');
      expect(pendingItems.first['boardRevision'], 0);

      final inbox = await expectOk(
        await call('GET', inboxPath, token: ownerToken),
      );
      final stickyItems =
          ((inbox['items']! as List).cast<Map<String, Object?>>())
              .where((item) => item['type'] == 'sticky_candidate')
              .toList();
      expect(stickyItems, hasLength(3));
      final firstInboxItem = stickyItems.firstWhere(
        (item) => item['itemId'] == 'sticky_candidate:${first['id']}',
      );
      expect(firstInboxItem['title'], '她提议生成便利贴：待办：周五交报告');
      expect((firstInboxItem['metadata']! as Map)['noteId'], first['id']);
      expect((inbox['counts']! as Map)['about_me'], 0);
      expect((inbox['counts']! as Map)['diary_share'], 0);
      expect((inbox['counts']! as Map)['commitment_candidate'], 0);
      expect((inbox['counts']! as Map)['sticky_candidate'], 3);

      // Reject via the sticky route, approve via the unified FR-56 inbox.
      final rejected = await expectOk(
        await call(
          'POST',
          notePath(
            Routes.aiStickyNoteDecision,
            ownerAiId,
            second['id']! as String,
          ),
          token: ownerToken,
          body: const {'decision': 'reject'},
        ),
      );
      expect(rejected.keys.toSet(), {'note', 'boardRevision'});
      expect((rejected['note']! as Map)['status'], 'rejected');
      expect(rejected['boardRevision'], 0);
      final inboxItemPath = aiPath(Routes.aiProposalInboxItem, ownerAiId);
      final approved = await expectOk(
        await call(
          'POST',
          inboxItemPath.replaceFirst(
            '{itemId}',
            Uri.encodeComponent('sticky_candidate:${first['id']}'),
          ),
          token: ownerToken,
          body: const {'decision': 'approve'},
        ),
      );
      expect(approved.keys.toSet(), {'note', 'boardRevision'});
      final approvedNote = (approved['note']! as Map).cast<String, Object?>();
      expect(approvedNote['status'], 'confirmed');
      expect(approvedNote['revision'], 2);
      expect(approved['boardRevision'], 1);

      // Before approval there were zero reminders; still zero without dueAt.
      expect(
        (await expectOk(
          await call(
            'GET',
            aiPath(Routes.aiStickyNoteReminders, ownerAiId),
            token: ownerToken,
          ),
        ))['items'],
        isEmpty,
      );

      final due = await expectOk(
        await call(
          'PATCH',
          notePath(Routes.aiStickyNote, ownerAiId, first['id']! as String),
          token: ownerToken,
          body: const {
            'expectedRevision': 2,
            'dueAt': '2026-11-30T02:00:00.000Z',
            'utcOffsetMinutes': 480,
          },
        ),
      );
      final dueNote = (due['note']! as Map).cast<String, Object?>();
      expect(dueNote['dueAt'], '2026-11-30T02:00:00.000Z');
      expect(dueNote['revision'], 3);
      expect(dueNote['boardRevision'], 2);
      expect(due['boardRevision'], 2);

      clock.set(DateTime.utc(2026, 11, 30, 3));
      await relogin();
      final reminders = await expectOk(
        await call(
          'GET',
          aiPath(Routes.aiStickyNoteReminders, ownerAiId),
          token: ownerToken,
        ),
      );
      final reminderItems = (reminders['items']! as List)
          .map((raw) => (raw as Map).cast<String, Object?>())
          .toList();
      expect(reminderItems, hasLength(1));
      expect(reminderItems.single.keys.toSet(), _stickyFields);
      expect(reminderItems.single['id'], first['id']);
      expect(reminderItems.single['dueAt'], '2026-11-30T02:00:00.000Z');
      final acknowledged = await expectOk(
        await call(
          'POST',
          notePath(
            Routes.aiStickyNoteReminderAck,
            ownerAiId,
            first['id']! as String,
          ),
          token: ownerToken,
          body: const {'expectedRevision': 3},
        ),
      );
      expect((acknowledged['note']! as Map)['reminderDeliveredAt'], isNotNull);
      expect((acknowledged['note']! as Map)['revision'], 4);
      expect(
        (await expectOk(
          await call(
            'GET',
            aiPath(Routes.aiStickyNoteReminders, ownerAiId),
            token: ownerToken,
          ),
        ))['items'],
        isEmpty,
      );

      final upgraded = await expectOk(
        await call(
          'POST',
          notePath(
            Routes.aiStickyNoteUpgrade,
            ownerAiId,
            first['id']! as String,
          ),
          token: ownerToken,
          body: const {'expectedRevision': 4},
        ),
      );
      expect(upgraded.keys.toSet(), {'note', 'commitment', 'boardRevision'});
      final upgradedNote = (upgraded['note']! as Map).cast<String, Object?>();
      final candidate = (upgraded['commitment']! as Map)
          .cast<String, Object?>();
      expect(upgradedNote['status'], 'upgraded');
      expect(upgradedNote['upgradedCommitmentId'], candidate['id']);
      expect(candidate['status'], 'candidate');
      expect(candidate['title'], '待办：周五交报告');
      expect(candidate['evidenceLevel'], 'user_stated');
      expect(candidate['confidence'], 100);
      expect(candidate['quote'], first['quote']);
      final storedCandidate = (await db.query(
        'SELECT source_message_ids,dedupe_key FROM companion_commitments '
        'WHERE id=?',
        [candidate['id']],
      )).single;
      expect(
        jsonDecode(storedCandidate['source_message_ids']! as String),
        first['sourceMessageIds'],
      );
      expect(storedCandidate['dedupe_key'], 'sticky:${first['id']}');
      expect(upgraded['boardRevision'], 3);

      // The commitment candidate is still pending in the same FR-56 inbox and
      // only the existing approval moves it to confirmed.
      final afterUpgrade = await expectOk(
        await call('GET', inboxPath, token: ownerToken),
      );
      final commitmentItems =
          ((afterUpgrade['items']! as List).cast<Map<String, Object?>>())
              .where((item) => item['type'] == 'commitment_candidate')
              .toList();
      expect(commitmentItems, hasLength(1));
      final commitmentApproved = await expectOk(
        await call(
          'POST',
          inboxItemPath.replaceFirst(
            '{itemId}',
            Uri.encodeComponent('commitment_candidate:${candidate['id']}'),
          ),
          token: ownerToken,
          body: const {'decision': 'approve'},
        ),
      );
      expect((commitmentApproved['commitment']! as Map)['status'], 'confirmed');

      // Approve the third sticky, then clear the board with a CAS operation.
      final thirdApproved = await expectOk(
        await call(
          'POST',
          notePath(
            Routes.aiStickyNoteDecision,
            ownerAiId,
            third['id']! as String,
          ),
          token: ownerToken,
          body: const {'decision': 'approve'},
        ),
      );
      expect(thirdApproved['boardRevision'], 4);
      final cleared = await expectOk(
        await call(
          'DELETE',
          listPath,
          token: ownerToken,
          body: const {
            'expectedBoardRevision': 4,
            'clientOperationId': 'route-clear-1',
          },
        ),
      );
      expect(cleared, {'clearedCount': 1, 'boardRevision': 5, 'applied': true});
      // Operation replay returns the first response even with a stale revision
      // and does not clear anything created later.
      final replay = await expectOk(
        await call(
          'DELETE',
          listPath,
          token: ownerToken,
          body: const {
            'expectedBoardRevision': 1,
            'clientOperationId': 'route-clear-1',
          },
        ),
      );
      expect(replay, cleared);
      expect(
        (await expectOk(
          await call('GET', listPath, token: ownerToken),
        ))['items'],
        isEmpty,
      );

      // The uniform external JSON never includes the private body in audit.
      final audit = jsonEncode(await db.query('SELECT * FROM audit_log'));
      expect(audit, isNot(contains('周五交报告')));
      expect(audit, isNot(contains('周末去海边')));

      // Moved clock must not revive an old access token; relogin above keeps
      // the authenticated HTTP path honest for every later call.
      expect(ownerToken, isNotEmpty);
    },
  );

  test('inbox sticky candidates expire automatically with an audit', () async {
    final note = await propose('待办：会过期的收件箱候选');
    clock.advance(const Duration(days: 8));
    await relogin();
    final inbox = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiProposalInbox, ownerAiId),
        token: ownerToken,
      ),
    );
    expect(
      ((inbox['items']! as List).cast<Map<String, Object?>>()).where(
        (item) => item['type'] == 'sticky_candidate',
      ),
      isEmpty,
    );
    expect(
      (await db.query('SELECT status FROM sticky_notes WHERE id=?', [
        note['id'],
      ])).single['status'],
      'expired',
    );
    expect(
      await db.query(
        "SELECT * FROM audit_log WHERE action='sticky.expire' AND target_id=?",
        [note['id']],
      ),
      hasLength(1),
    );
  });
}
