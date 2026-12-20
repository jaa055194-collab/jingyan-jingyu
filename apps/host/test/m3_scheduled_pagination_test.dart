import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// R3/M3 host acceptance: pending/history cursor pagination, legacy NULL due
/// rows, bounded 100k+10 due batch, restart + cancel, and delivery/cancel race
/// ordering on a real SQLite file database.
class _Events implements MessageEventPublisher {
  final messages = <Map<String, Object?>>[];

  @override
  void publishMessageEvent(Map<String, Object?> message) =>
      messages.add(message);

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) => fail('unexpected AI preview');
}

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

const _password = 'ack-boundary-test-password';

/// Owns one host assembly over a fixed SQLite file. [close] + [open] on the
/// same instance models a process restart: the database handle, accounts,
/// store, service, module and pipeline are all rebuilt with the same cipher
/// and clock while the file (and the fake clock) stay as they were.
class _Host {
  _Host({required this.directory, required this.cipher, required this.clock});

  final Directory directory;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;

  String get path => '${directory.path}/host.sqlite';

  SqliteDatabase? _db;
  bool get isOpen => _db != null;
  SqliteDatabase get db => _db!;

  late AccountsDomain accounts;
  late SqliteMessageStore store;
  late ConversationService conversations;
  late CombinedMembership membership;
  late ScheduledMessageService scheduled;
  late BlindIndexService blind;
  late _Events events;
  late Pipeline pipeline;

  AccountId? _adminId;
  AccountId? _memberId;
  AccountId? _otherId;
  int _generation = 0;
  int _loginSeq = 0;
  int _idSeq = 0;

  String get memberId => _memberId!.value;
  String get otherId => _otherId!.value;

  String memberToken = '';
  String otherToken = '';

  String _nextId() => 'm3s${(_idSeq++).toString().padLeft(5, '0')}';

  Future<void> open({bool bootstrap = false}) async {
    final database = await SqliteDatabase.open(
      path,
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
      ],
    );
    _db = database;
    _generation++;
    accounts = AccountsDomain(
      store: SqlAccountsStore(database),
      clock: clock,
      hasher: _FastHasher(),
    );
    if (bootstrap) {
      _adminId = (await accounts.bootstrapAdmin(
        displayName: 'Admin',
        password: _password,
      )).value;
      final adminLogin = (await accounts.login(
        _adminId!,
        _password,
        deviceName: 'admin device',
      )).value;
      final admin = (await accounts.scope(adminLogin.accessToken)).value;
      _memberId = (await admin.accounts.createHuman(
        displayName: 'Member',
        password: _password,
      )).value;
      _otherId = (await admin.accounts.createHuman(
        displayName: 'Other',
        password: _password,
      )).value;
    }
    await relogin();
    store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    conversations = ConversationService(
      database: database,
      clock: clock,
      headSeq: (tx, id) async {
        final rows = await tx.query(
          'SELECT seq FROM message_heads WHERE conversation_id = ?',
          [id],
        );
        return rows.isEmpty ? 0 : rows.single['seq'] as int;
      },
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id = ? AND disabled = 0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: database,
      group: conversations,
      direct: PrivateConversations(db: database, clock: clock),
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    scheduled = ScheduledMessageService(
      database: database,
      cipher: cipher,
      store: store,
      historyAccess: (tx, account, conversation, {required requirePost}) =>
          membership.firstVisibleSeqInTransaction(
            tx,
            account,
            conversation,
            requirePost: requirePost,
          ),
      clock: clock,
      newId: _nextId,
    );
    final router = Router();
    events = _Events();
    blind = BlindIndexService(database: database, cipher: cipher);
    final services = HostServices()
      ..provide<MessageEventPublisher>(events, owner: 'm3-host-test')
      ..provide<MembershipCheck>(membership, owner: 'm3-host-test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'm3-host-test');
    final module = MessagesModule(
      store: store,
      authenticate: DbAuthenticator(accounts).call,
      scheduled: scheduled,
      blind: blind,
      clock: clock,
    );
    await module.configure(services);
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );
  }

  /// Re-authenticates both test accounts against the (possibly reopened)
  /// database, as a real client would after a clock jump or process restart.
  Future<void> relogin() async {
    _loginSeq++;
    final member = (await accounts.login(
      _memberId!,
      _password,
      deviceName: 'member device ${_generation}_$_loginSeq',
    )).value;
    final other = (await accounts.login(
      _otherId!,
      _password,
      deviceName: 'other device ${_generation}_$_loginSeq',
    )).value;
    memberToken = member.accessToken;
    otherToken = other.accessToken;
  }

  Future<void> close() async {
    final database = _db;
    _db = null;
    await database?.close();
  }

  Future<String> createGroup(String name) async =>
      (await conversations.createGroup(
        ownerAccountId: _memberId!.value,
        name: name,
      )).value.id;

  Future<HostResponse> postSchedule(
    String conversationId,
    String bearer,
    Object? body,
  ) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.scheduledMessages.replaceFirst(
        '{conversationId}',
        conversationId,
      ),
      headers: {'authorization': 'Bearer $bearer'},
      body: body,
    ),
  );

  Future<HostResponse> deleteScheduled(
    String conversationId,
    String scheduledId,
    String bearer,
  ) => pipeline.handle(
    HostRequest(
      method: 'DELETE',
      path: Routes.scheduledMessage
          .replaceFirst('{conversationId}', conversationId)
          .replaceFirst('{scheduledId}', scheduledId),
      headers: {'authorization': 'Bearer $bearer'},
    ),
  );

  Future<HostResponse> readScheduled(
    String conversationId,
    String bearer,
    Map<String, String> query,
  ) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: Routes.scheduledMessages.replaceFirst(
        '{conversationId}',
        conversationId,
      ),
      query: query,
      headers: {'authorization': 'Bearer $bearer'},
    ),
  );

  Future<List<Map<String, Object?>>> syncMessages(
    String conversationId,
    String bearer,
  ) async {
    final response = await pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', conversationId),
        query: const {'afterSeq': '0'},
        headers: {'authorization': 'Bearer $bearer'},
      ),
    );
    expect(response.status, 200, reason: '${response.json}');
    return [
      for (final message in (response.json! as Map)['messages'] as List)
        (message as Map).cast<String, Object?>(),
    ];
  }

  /// Schedules one text message through the public route and returns its id.
  Future<String> scheduleText(
    String conversationId,
    String text,
    DateTime deliverAt, {
    bool otherSender = false,
  }) async {
    final response = await postSchedule(
      conversationId,
      otherSender ? otherToken : memberToken,
      {
        'kind': 'text',
        'body': {'text': text},
        'deliverAt': deliverAt.toUtc().toIso8601String(),
      },
    );
    expect(response.status, 200, reason: '${response.json}');
    return (response.json! as Map)['id'] as String;
  }
}

List<Map<String, Object?>> itemsOf(Object? json) {
  final page = json! as Map;
  return [
    for (final raw in page['scheduledMessages'] as List)
      (raw as Map).cast<String, Object?>(),
  ];
}

List<String> idsOf(Object? json) => [
  for (final item in itemsOf(json)) item['id'] as String,
];

/// Encodes the public `{v:1,s,u,i}` cursor. The test builds cursors only to
/// probe deep/edge positions; normal paging uses the server's `nextCursor`.
String encodeCursor({
  required String status,
  required int us,
  required String id,
}) => base64Url.encode(
  utf8.encode(jsonEncode({'v': 1, 's': status, 'u': us, 'i': id})),
);

void main() {
  late Directory directory;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _Host host;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('m3-scheduled-');
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 14, 9));
    host = _Host(directory: directory, cipher: cipher, clock: clock);
  });

  tearDown(() async {
    await host.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  /// Follows `nextCursor` from [afterCursor] until `hasMore` is false,
  /// asserting the cursor/hasMore contract on every page. Returns the paged
  /// items in order and the number of requests made.
  Future<(List<Map<String, Object?>>, int)> collectPages(
    String group,
    String bearer,
    String status, {
    int limit = 50,
    String? afterCursor,
    String? description,
  }) async {
    final items = <Map<String, Object?>>[];
    String? cursor = afterCursor;
    var requests = 0;
    while (true) {
      final response = await host.readScheduled(group, bearer, {
        'status': status,
        'limit': '$limit',
        'cursor': ?cursor,
      });
      expect(response.status, 200, reason: '${response.json}');
      requests++;
      final page = response.json! as Map<String, Object?>;
      final batch = itemsOf(page);
      expect(batch.length, lessThanOrEqualTo(limit));
      for (final item in batch) {
        expect(item['status'], status);
      }
      items.addAll(batch);
      if (page['hasMore'] != true) {
        expect(page.containsKey('nextCursor'), isFalse);
        break;
      }
      expect(page['nextCursor'], isA<String>());
      cursor = page['nextCursor'] as String;
      expect(requests, lessThan(1000), reason: '${description ?? status} loop');
    }
    return (items, requests);
  }

  List<String> textsOf(List<Map<String, Object?>> messages) => [
    for (final message in messages) (message['body'] as Map)['text'] as String,
  ];

  Future<void> insertRaw({
    required String id,
    required String conversationId,
    required String senderId,
    required String status,
    required String deliverAt,
    int? deliverAtUs,
    bool legacyNullUs = false,
    String kind = 'text',
    String body = '',
  }) => host.db.execute(
    'INSERT INTO scheduled_messages(id,conversation_id,sender_id,kind,body,deliver_at,deliver_at_us,status,created_at) '
    'VALUES (?,?,?,?,?,?,?,?,?)',
    [
      id,
      conversationId,
      senderId,
      kind,
      body,
      deliverAt,
      legacyNullUs ? null : deliverAtUs,
      status,
      clock.now().toUtc().toIso8601String(),
    ],
  );

  test(
    'M3 51 pending: cursor page 2 finds far-future; cancel after DB reopen prevents delivery',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 pending 51');
      final base = clock.now();
      final earlier = <String>[];
      for (var i = 0; i < 50; i++) {
        earlier.add(
          await host.scheduleText(
            group,
            'early-$i',
            base.add(Duration(minutes: 10, seconds: i)),
          ),
        );
      }
      final farId = await host.scheduleText(
        group,
        'far-future',
        base.add(const Duration(hours: 2)),
      );
      expect({...earlier, farId}, hasLength(51));

      // The legacy no-status list keeps its old newest-50 behavior: all 51
      // rows are pending, so the far-future row is the one it cuts off.
      final legacy = await host.readScheduled(group, host.memberToken, {
        'limit': '50',
      });
      expect(legacy.status, 200);
      final legacyPage = legacy.json! as Map<String, Object?>;
      expect(idsOf(legacyPage), earlier);
      expect(legacyPage['hasMore'], true);

      // Status page 1: earliest 50 pending rows in (due, id) order + cursor.
      final first = await host.readScheduled(group, host.memberToken, {
        'status': 'pending',
        'limit': '50',
      });
      expect(first.status, 200);
      final firstPage = first.json! as Map<String, Object?>;
      expect(idsOf(firstPage), earlier);
      expect(firstPage['hasMore'], true);
      final cursor1 = firstPage['nextCursor'];
      expect(cursor1, isA<String>());

      // Status page 2 via nextCursor: exactly the 51st far-future row.
      final second = await host.readScheduled(group, host.memberToken, {
        'status': 'pending',
        'limit': '50',
        'cursor': cursor1! as String,
      });
      expect(second.status, 200);
      final secondPage = second.json! as Map<String, Object?>;
      expect(idsOf(secondPage), [farId]);
      expect(secondPage['hasMore'], false);
      expect(secondPage.containsKey('nextCursor'), isFalse);

      // Simulate a process restart on the same SQLite file: the handle,
      // accounts, store, service, module and pipeline are rebuilt with the
      // same cipher and clock.
      await host.close();
      expect(File(host.path).existsSync(), isTrue);
      await host.open();
      expect(host.memberToken, isNotEmpty);

      // Cancel the 51st row through the public route after the restart.
      final cancelled = await host.deleteScheduled(
        group,
        farId,
        host.memberToken,
      );
      expect(cancelled.status, 200);
      expect(cancelled.json, {'cancelled': true});
      final byId = await host.readScheduled(group, host.memberToken, {
        'scheduledId': farId,
      });
      expect(byId.status, 200);
      expect(itemsOf(byId.json! as Map).single['status'], 'cancelled');
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
              })).json!
              as Map,
        ),
        earlier,
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'cancelled',
              })).json!
              as Map,
        ),
        [farId],
      );

      // Cross the far-future row's original due time: the 50 earlier rows are
      // delivered once; the cancelled 51st row is never appended.
      clock.advance(const Duration(hours: 2, seconds: 5));
      await host.relogin();
      expect(await host.scheduled.deliverDue(), 50);
      expect(await host.scheduled.deliverDue(), 0);

      final synced = await host.syncMessages(group, host.memberToken);
      expect(synced, hasLength(50));
      final texts = textsOf(synced);
      expect(texts.toSet(), {for (var i = 0; i < 50; i++) 'early-$i'});
      expect(texts, isNot(contains('far-future')));
      expect(
        (await host.db.query(
          'SELECT COUNT(*) AS n FROM messages WHERE client_msg_id=?',
          ['scheduled:$farId'],
        )).single['n'],
        0,
      );
      expect(
        (await host.db.query(
          'SELECT status FROM scheduled_messages WHERE id=?',
          [farId],
        )).single['status'],
        'cancelled',
      );
      final finalById = await host.readScheduled(group, host.memberToken, {
        'scheduledId': farId,
      });
      expect(finalById.status, 200);
      final finalItem = itemsOf(finalById.json! as Map).single;
      expect(finalItem['status'], 'cancelled');
      expect(finalItem['pendingState'], 'cancelled');
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
              })).json!
              as Map,
        ),
        isEmpty,
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'cancelled',
              })).json!
              as Map,
        ),
        [farId],
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'delivered',
                'limit': '50',
              })).json!
              as Map,
        ),
        earlier,
      );
    },
  );

  test(
    'M3 far-future pending + 50 terminal rows: pending page finds target, history filters stay separate',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 terminal 50');
      final base = clock.now();
      final farId = await host.scheduleText(
        group,
        'far-future',
        base.add(const Duration(hours: 26)),
      );
      final expiredIds = <String>[];
      for (var i = 0; i < 15; i++) {
        expiredIds.add(
          await host.scheduleText(
            group,
            'expired-$i',
            base.add(Duration(minutes: 1, milliseconds: i * 100)),
          ),
        );
      }
      final cancelledIds = <String>[];
      for (var i = 0; i < 15; i++) {
        cancelledIds.add(
          await host.scheduleText(
            group,
            'cancelled-$i',
            base.add(Duration(hours: 2, seconds: i)),
          ),
        );
      }
      for (final id in cancelledIds) {
        final response = await host.deleteScheduled(
          group,
          id,
          host.memberToken,
        );
        expect(response.status, 200);
      }

      // No tick runs for 25h: the 15 rows due at +1min are more than 24h
      // late and expire, while the far-future row and cancelled rows are
      // untouched by the due batch.
      clock.advance(const Duration(hours: 25));
      expect(await host.scheduled.deliverDue(), 0);
      await host.relogin();

      // Then 20 rows due within the next two minutes are delivered.
      final deliveredIds = <String>[];
      for (var i = 0; i < 20; i++) {
        deliveredIds.add(
          await host.scheduleText(
            group,
            'delivered-$i',
            clock.now().add(Duration(minutes: 1, milliseconds: i * 100)),
          ),
        );
      }
      clock.advance(const Duration(minutes: 2));
      expect(await host.scheduled.deliverDue(), 20);
      await host.relogin();

      // Pending page finds the one far-future target directly.
      final pendingPage =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '50',
              })).json!
              as Map<String, Object?>;
      expect(idsOf(pendingPage), [farId]);
      expect(pendingPage['hasMore'], false);
      expect(pendingPage.containsKey('nextCursor'), isFalse);
      final pendingItem = itemsOf(pendingPage).single;
      expect(pendingItem['status'], 'pending');
      expect(pendingItem['pendingState'], 'scheduled');

      // Terminal filters are independent and cover 50 terminal rows in total.
      final deliveredPage =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'delivered',
                'limit': '50',
              })).json!
              as Map<String, Object?>;
      final cancelledPage =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'cancelled',
                'limit': '50',
              })).json!
              as Map<String, Object?>;
      final expiredPage =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'expired',
                'limit': '50',
              })).json!
              as Map<String, Object?>;
      expect(idsOf(deliveredPage), deliveredIds);
      expect(idsOf(cancelledPage), cancelledIds);
      expect(idsOf(expiredPage), expiredIds);
      for (final page in [deliveredPage, cancelledPage, expiredPage]) {
        expect(page['hasMore'], false);
        expect(page.containsKey('nextCursor'), isFalse);
      }
      expect({
        ...idsOf(deliveredPage),
        ...idsOf(cancelledPage),
        ...idsOf(expiredPage),
      }, hasLength(50));
      expect([
        ...idsOf(deliveredPage),
        ...idsOf(cancelledPage),
        ...idsOf(expiredPage),
      ], isNot(contains(farId)));

      // Terminal history also pages with the same cursor contract.
      final (deliveredAll, deliveredRequests) = await collectPages(
        group,
        host.memberToken,
        'delivered',
        limit: 7,
      );
      expect(deliveredRequests, 3);
      expect([for (final item in deliveredAll) item['id']], deliveredIds);
      final (cancelledAll, _) = await collectPages(
        group,
        host.memberToken,
        'cancelled',
        limit: 7,
      );
      expect([for (final item in cancelledAll) item['id']], cancelledIds);
      final (expiredAll, _) = await collectPages(
        group,
        host.memberToken,
        'expired',
        limit: 7,
      );
      expect([for (final item in expiredAll) item['id']], expiredIds);
      final (pendingAll, _) = await collectPages(
        group,
        host.memberToken,
        'pending',
        limit: 7,
      );
      expect([for (final item in pendingAll) item['id']], [farId]);
    },
  );

  test(
    'M3 100k far-future pending + 10 due: bounded due batch and indexed cursor paging',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 100k');
      final base = clock.now();
      final farAt = DateTime.utc(2031, 1, 1);
      final farUs = farAt.microsecondsSinceEpoch;
      final farIso = farAt.toIso8601String();

      final insertWatch = Stopwatch()..start();
      await host.db.execute(
        '''
WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<100000)
INSERT INTO scheduled_messages(id,conversation_id,sender_id,kind,body,deliver_at,deliver_at_us,status,created_at)
SELECT 'far_'||printf('%06d',i), ?, ?, 'text', '', ?, ?, 'pending', ? FROM n
''',
        [group, host.memberId, farIso, farUs, base.toIso8601String()],
      );
      final dueIds = <String>[];
      for (var i = 0; i < 10; i++) {
        final id = 'due_${i.toString().padLeft(2, '0')}';
        dueIds.add(id);
        final due = base.subtract(Duration(seconds: 60 - i));
        await insertRaw(
          id: id,
          conversationId: group,
          senderId: host.memberId,
          status: 'pending',
          deliverAt: due.toIso8601String(),
          deliverAtUs: due.microsecondsSinceEpoch,
          body: cipher.encrypt(
            jsonEncode({'text': 'due-$i'}),
            aad: 'scheduled_messages:body:$id',
          ),
        );
      }
      final insertMs = insertWatch.elapsedMilliseconds;
      expect(
        (await host.db.query(
          "SELECT COUNT(*) AS n FROM scheduled_messages WHERE status='pending'",
        )).single['n'],
        100010,
      );

      // The due lookup stays on the status/due index with a bounded LIMIT.
      final duePlan = (await host.db.query(
        '''EXPLAIN QUERY PLAN SELECT id,deliver_at,deliver_at_us FROM scheduled_messages
WHERE status=? AND deliver_at_us IS NOT NULL AND deliver_at_us <= ?
ORDER BY deliver_at_us, id LIMIT ?''',
        ['pending', base.microsecondsSinceEpoch + 1000 * 1000, 100],
      )).map((row) => row['detail']).join('\n');
      expect(duePlan, contains('idx_scheduled_due_us'));
      expect(duePlan, isNot(contains('TEMP B-TREE')));

      // First tick: exactly the 10 due rows are appended; no far-future row
      // is touched and the other 100k stay pending.
      final deliverWatch = Stopwatch()..start();
      final delivered = await host.scheduled.deliverDue();
      final deliverMs = deliverWatch.elapsedMilliseconds;
      expect(delivered, 10);
      expect(await host.scheduled.deliverDue(), 0);
      expect(
        (await host.db.query('SELECT COUNT(*) AS n FROM messages')).single['n'],
        10,
      );
      expect(
        (await host.db.query(
          "SELECT COUNT(*) AS n FROM scheduled_messages WHERE status='pending'",
        )).single['n'],
        100000,
      );
      expect(
        (await host.db.query(
          "SELECT COUNT(*) AS n FROM scheduled_messages WHERE id LIKE 'far_%' AND status<>'pending'",
        )).single['n'],
        0,
      );
      expect(
        (await host.db.query(
          "SELECT COUNT(*) AS n FROM scheduled_messages WHERE status='delivered' AND id LIKE 'due_%'",
        )).single['n'],
        10,
      );
      expect([
        for (final row in await host.db.query(
          "SELECT id FROM scheduled_messages WHERE status='delivered' ORDER BY deliver_at_us, id",
        ))
          row['id'],
      ], dueIds);

      // First pending page: 50 rows + hasMore + nextCursor; continues at the
      // next 50 rows.
      final page1Watch = Stopwatch()..start();
      final page1Response = await host.readScheduled(group, host.memberToken, {
        'status': 'pending',
        'limit': '50',
      });
      final page1Ms = page1Watch.elapsedMilliseconds;
      expect(page1Response.status, 200);
      final page1 = page1Response.json! as Map<String, Object?>;
      expect(idsOf(page1), [
        for (var i = 1; i <= 50; i++) 'far_${i.toString().padLeft(6, '0')}',
      ]);
      expect(page1['hasMore'], true);
      final cursor1 = page1['nextCursor'];
      expect(cursor1, isA<String>());

      final page2Watch = Stopwatch()..start();
      final page2 =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '50',
                'cursor': cursor1! as String,
              })).json!
              as Map<String, Object?>;
      final page2Ms = page2Watch.elapsedMilliseconds;
      expect(idsOf(page2), [
        for (var i = 51; i <= 100; i++) 'far_${i.toString().padLeft(6, '0')}',
      ]);
      expect(page2['hasMore'], true);
      expect(page2['nextCursor'], isA<String>());

      // Deep page near the end of the 100k pending rows: the cursor's
      // (deliver_at_us, id) range starts at that key, so the last page costs
      // the same as the first instead of walking/sorting 100k rows.
      final deepCursor = encodeCursor(
        status: 'pending',
        us: farUs,
        id: 'far_099950',
      );
      final deepWatch = Stopwatch()..start();
      final deep =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '50',
                'cursor': deepCursor,
              })).json!
              as Map<String, Object?>;
      final deepMs = deepWatch.elapsedMilliseconds;
      expect(idsOf(deep), [
        for (var i = 99951; i <= 100000; i++)
          'far_${i.toString().padLeft(6, '0')}',
      ]);
      expect(deep['hasMore'], false);
      expect(deep.containsKey('nextCursor'), isFalse);

      // History page for the 10 delivered rows.
      final historyWatch = Stopwatch()..start();
      final history =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'delivered',
                'limit': '50',
              })).json!
              as Map<String, Object?>;
      final historyMs = historyWatch.elapsedMilliseconds;
      expect(idsOf(history), dueIds);
      expect(history['hasMore'], false);

      final sqliteVersion = (await host.db.query(
        'SELECT sqlite_version() AS v',
      )).single['v'];
      stdout.writeln(
        '[M3 perf 100k+10] sqlite=$sqliteVersion (package:sqlite3 3.9.3) '
        'rows=100000 pending + 10 due | insert=${insertMs}ms '
        'deliverDue=${deliverMs}ms page1=${page1Ms}ms page2=${page2Ms}ms '
        'deep(offset 99950)=${deepMs}ms history=${historyMs}ms',
      );
      // Loose same-machine sanity bounds only; the EXPLAIN assertions above
      // are the real index guarantee.
      expect(insertMs, lessThan(30000));
      expect(deliverMs, lessThan(5000));
      expect(page1Ms, lessThan(2000));
      expect(page2Ms, lessThan(2000));
      expect(deepMs, lessThan(2000));
      expect(historyMs, lessThan(2000));
    },
  );

  test(
    'M3 status paging matches the legacy COALESCE order for 303 mixed rows at limits 1/7/50/100',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 oracle');
      final baseUs = clock.now().microsecondsSinceEpoch;
      final tieUs = baseUs + const Duration(hours: 3).inMicroseconds;
      final rows = <({String id, int? us})>[];
      for (var i = 0; i < 303; i++) {
        final id = 'o_${i.toString().padLeft(3, '0')}';
        int? us;
        if (i % 11 == 0) {
          us = null; // legacy rows whose due-time backfill stayed NULL
        } else if (i % 7 == 0) {
          us = 0; // real due time 0 shares the NULL key group
        } else if (i % 13 == 0) {
          us = -50; // pre-epoch legacy backfill sorts before 0
        } else if (i % 5 == 0) {
          us = tieUs; // many rows share one microsecond
        } else {
          us = baseUs + (i % 4) * 1000000; // four positive due buckets
        }
        rows.add((id: id, us: us));
      }
      final ordered = [...rows]
        ..sort((a, b) {
          final byDue = (a.us ?? 0).compareTo(b.us ?? 0);
          if (byDue != 0) return byDue;
          return a.id.compareTo(b.id);
        });
      final expected = [for (final row in ordered) row.id];

      // Insert in reverse id order so rowid order is unrelated to page order.
      await host.db.transaction((tx) async {
        for (final row in rows.reversed) {
          final deliverAt = row.us == null
              ? '2030-01-01T00:00:00.000Z'
              : DateTime.fromMicrosecondsSinceEpoch(
                  row.us!,
                  isUtc: true,
                ).toIso8601String();
          await tx.execute(
            'INSERT INTO scheduled_messages(id,conversation_id,sender_id,kind,body,deliver_at,deliver_at_us,status,created_at) '
            'VALUES (?,?,?,?,?,?,?,?,?)',
            [
              row.id,
              group,
              host.memberId,
              'text',
              '',
              deliverAt,
              row.us,
              'pending',
              clock.now().toUtc().toIso8601String(),
            ],
          );
        }
      });

      // The oracle is the legacy COALESCE(deliver_at_us,0), id ordering; every
      // page size must reproduce it exactly with no gap or duplicate.
      for (final limit in [1, 7, 50, 100]) {
        final (items, _) = await collectPages(
          group,
          host.memberToken,
          'pending',
          limit: limit,
          description: 'oracle limit $limit',
        );
        expect(
          [for (final item in items) item['id']],
          expected,
          reason: 'limit $limit',
        );
      }
    },
  );

  test(
    'M3 status page plans use the owner/status/due index without a temp sort',
    () async {
      await host.open(bootstrap: true);
      Future<String> plan(String sql, List<Object?> args) async =>
          (await host.db.query(
            'EXPLAIN QUERY PLAN $sql',
            args,
          )).map((row) => row['detail']).join('\n');

      final first = await plan(
        '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NOT NULL
ORDER BY deliver_at_us, id LIMIT ?''',
        ['c', 's', 'pending', 51],
      );
      expect(first, contains('idx_scheduled_owner_status_due'));
      expect(first, isNot(contains('TEMP B-TREE')));
      expect(first, isNot(contains('SCAN scheduled_messages')));

      final next = await plan(
        '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NOT NULL
  AND (deliver_at_us, id) > (?, ?)
ORDER BY deliver_at_us, id LIMIT ?''',
        ['c', 's', 'pending', 5, 'x', 51],
      );
      expect(next, contains('idx_scheduled_owner_status_due'));
      expect(next, contains('(deliver_at_us,id)'));
      expect(next, isNot(contains('TEMP B-TREE')));
      expect(next, isNot(contains('SCAN scheduled_messages')));

      final legacyFirst = await plan(
        '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NULL
ORDER BY id LIMIT ?''',
        ['c', 's', 'pending', 51],
      );
      expect(legacyFirst, contains('idx_scheduled_owner_status_due'));
      expect(legacyFirst, isNot(contains('TEMP B-TREE')));
      expect(legacyFirst, isNot(contains('SCAN scheduled_messages')));

      final legacyNext = await plan(
        '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NULL AND id > ?
ORDER BY id LIMIT ?''',
        ['c', 's', 'pending', 'x', 51],
      );
      expect(legacyNext, contains('idx_scheduled_owner_status_due'));
      expect(legacyNext, contains('id>?'));
      expect(legacyNext, isNot(contains('TEMP B-TREE')));
      expect(legacyNext, isNot(contains('SCAN scheduled_messages')));
    },
  );

  test(
    'M3 delivery commits first: late cancel is 400 invalid_argument, by-ID read is delivered, append stays unique',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 delivery first');
      final id = await host.scheduleText(
        group,
        'won by delivery',
        clock.now().add(const Duration(minutes: 1)),
      );
      clock.advance(const Duration(minutes: 2));
      expect(await host.scheduled.deliverDue(), 1);

      // Delivery already committed: cancel only accepts pending -> cancelled.
      final late = await host.deleteScheduled(group, id, host.memberToken);
      expect(late.status, 400);
      expect(late.json, {'error': 'invalid_argument'});

      // The known-ID read returns the terminal state to reconcile the client.
      final byId = await host.readScheduled(group, host.memberToken, {
        'scheduledId': id,
      });
      expect(byId.status, 200);
      final item = itemsOf(byId.json! as Map).single;
      expect(item['status'], 'delivered');
      expect(item['pendingState'], 'delivered');
      expect(item['lastSkipReason'], isNull);

      // A repeated cancel hits the same terminal rejection.
      final again = await host.deleteScheduled(group, id, host.memberToken);
      expect(again.status, 400);
      expect(again.json, {'error': 'invalid_argument'});

      // Repeated ticks/readback never append `scheduled:<id>` twice.
      expect(await host.scheduled.deliverDue(), 0);
      final synced = await host.syncMessages(group, host.memberToken);
      expect(synced, hasLength(1));
      expect(textsOf(synced), ['won by delivery']);
      expect(
        (await host.db.query(
          'SELECT COUNT(*) AS n FROM messages WHERE client_msg_id=?',
          ['scheduled:$id'],
        )).single['n'],
        1,
      );
      expect(await host.scheduled.deliverDue(), 0);
      expect(await host.syncMessages(group, host.memberToken), hasLength(1));

      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'delivered',
              })).json!
              as Map,
        ),
        [id],
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
              })).json!
              as Map,
        ),
        isEmpty,
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'cancelled',
              })).json!
              as Map,
        ),
        isEmpty,
      );
    },
  );

  test(
    'M3 pagination boundaries: same microsecond ties, NULL/zero/negative due keys, isolation and cursor binding',
    () async {
      await host.open(bootstrap: true);
      final group = await host.createGroup('M3 boundaries');
      final otherGroup = await host.createGroup('M3 other group');
      final tieAt = DateTime.utc(2030, 1, 1, 0, 0, 0, 0, 500);
      final tieUs = tieAt.microsecondsSinceEpoch;

      // Inserted out of order on purpose. Legacy rows with deliver_at_us NULL
      // sort as due time 0 together with real 0 rows; negative due time rows
      // sort before them and are only reachable from a negative cursor or the
      // first page.
      await insertRaw(
        id: 'tie_b',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: tieAt.toIso8601String(),
        deliverAtUs: tieUs,
      );
      await insertRaw(
        id: 'n3',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '2030-01-01T00:00:00.000Z',
        legacyNullUs: true,
      );
      await insertRaw(
        id: 'n2',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '1970-01-01T00:00:00.000Z',
        deliverAtUs: 0,
      );
      await insertRaw(
        id: 'tie_e',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: tieAt.toIso8601String(),
        deliverAtUs: tieUs,
      );
      await insertRaw(
        id: 'neg',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '1969-12-31T23:59:59.999995Z',
        deliverAtUs: -5,
      );
      await insertRaw(
        id: 'n1',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '2030-01-01T00:00:00.000Z',
        legacyNullUs: true,
      );
      await insertRaw(
        id: 'tie_a',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: tieAt.toIso8601String(),
        deliverAtUs: tieUs,
      );
      await insertRaw(
        id: 'n4',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '1970-01-01T00:00:00.000Z',
        deliverAtUs: 0,
      );
      await insertRaw(
        id: 'tie_d',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: tieAt.toIso8601String(),
        deliverAtUs: tieUs,
      );
      await insertRaw(
        id: 'p1',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '1970-01-01T00:00:00.000100Z',
        deliverAtUs: 100,
      );
      await insertRaw(
        id: 'tie_c',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: tieAt.toIso8601String(),
        deliverAtUs: tieUs,
      );
      await insertRaw(
        id: 'p2',
        conversationId: group,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '1970-01-01T00:00:00.000100Z',
        deliverAtUs: 100,
      );
      // Another sender in the same group, another conversation for the same
      // sender, and terminal rows must never leak into this pending page.
      await insertRaw(
        id: 'x_other',
        conversationId: group,
        senderId: host.otherId,
        status: 'pending',
        deliverAt: '2030-01-01T00:00:00.000000Z',
        deliverAtUs: 50,
      );
      await insertRaw(
        id: 'x_group2',
        conversationId: otherGroup,
        senderId: host.memberId,
        status: 'pending',
        deliverAt: '2030-01-01T00:00:00.000000Z',
        deliverAtUs: 50,
      );
      await insertRaw(
        id: 'done1',
        conversationId: group,
        senderId: host.memberId,
        status: 'delivered',
        deliverAt: '2030-01-01T00:00:00.000000Z',
        deliverAtUs: 60,
      );
      await insertRaw(
        id: 'canc1',
        conversationId: group,
        senderId: host.memberId,
        status: 'cancelled',
        deliverAt: '2030-01-01T00:00:00.000000Z',
        deliverAtUs: 70,
      );
      await insertRaw(
        id: 'exp1',
        conversationId: group,
        senderId: host.memberId,
        status: 'expired',
        deliverAt: '2030-01-01T00:00:00.000000Z',
        deliverAtUs: 80,
      );

      const expectedOrder = [
        'neg',
        'n1',
        'n2',
        'n3',
        'n4',
        'p1',
        'p2',
        'tie_a',
        'tie_b',
        'tie_c',
        'tie_d',
        'tie_e',
      ];

      // Whole stream in pages of 2: splits NULL/0/real keys and same-us ties
      // across pages, keeps stable (due, id) order, and loses/duplicates none.
      final (all, requests) = await collectPages(
        group,
        host.memberToken,
        'pending',
        limit: 2,
        description: 'boundaries',
      );
      expect(requests, 6);
      expect([for (final item in all) item['id']], expectedOrder);

      // Page 1 alone: negative due row first, then the first NULL row.
      final firstPage =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '2',
              })).json!
              as Map<String, Object?>;
      expect(idsOf(firstPage), ['neg', 'n1']);
      expect(firstPage['hasMore'], true);

      // A cursor with u == 0 only resumes NULL rows with id > afterId while
      // real 0 and positive due rows continue through the main index range.
      final afterZeroCursor = encodeCursor(status: 'pending', us: 0, id: 'n1');
      final afterZero =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '3',
                'cursor': afterZeroCursor,
              })).json!
              as Map<String, Object?>;
      expect(idsOf(afterZero), ['n2', 'n3', 'n4']);

      // A negative cursor keeps every NULL row (its key (0, id) is greater
      // than any negative due time) plus all non-null rows after that key,
      // while ordering them by the same merged (us ?? 0, id) key.
      final negativeCursor = encodeCursor(status: 'pending', us: -1, id: 'n4');
      final (afterNegative, _) = await collectPages(
        group,
        host.memberToken,
        'pending',
        limit: 3,
        afterCursor: negativeCursor,
        description: 'negative cursor',
      );
      expect(
        [for (final item in afterNegative) item['id']],
        [
          'n1',
          'n2',
          'n3',
          'n4',
          'p1',
          'p2',
          'tie_a',
          'tie_b',
          'tie_c',
          'tie_d',
          'tie_e',
        ],
      );
      // A cursor before the negative row's key includes that row again.
      final beforeNegative =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '3',
                'cursor': encodeCursor(status: 'pending', us: -10, id: 'n4'),
              })).json!
              as Map<String, Object?>;
      expect(idsOf(beforeNegative), ['neg', 'n1', 'n2']);

      // Tie boundary: a cursor inside the same microsecond resumes strictly
      // by the greater id, never repeating the cursor row.
      final tieCursor = encodeCursor(status: 'pending', us: tieUs, id: 'tie_b');
      final afterTie =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '10',
                'cursor': tieCursor,
              })).json!
              as Map<String, Object?>;
      expect(idsOf(afterTie), ['tie_c', 'tie_d', 'tie_e']);
      expect(afterTie['hasMore'], false);

      // The cursor is bound to the status it was issued for.
      final pendingCursor =
          (await host.readScheduled(group, host.memberToken, {
                'status': 'pending',
                'limit': '1',
              })).json!
              as Map<String, Object?>;
      expect(pendingCursor['nextCursor'], isA<String>());
      final crossStatus = await host.readScheduled(group, host.memberToken, {
        'status': 'cancelled',
        'cursor': pendingCursor['nextCursor'] as String,
      });
      expect(crossStatus.status, 400);
      expect(crossStatus.json, {'error': 'invalid_argument'});

      // Isolation: other sender / other conversation / other statuses.
      expect(
        idsOf(
          (await host.readScheduled(group, host.otherToken, {
                'status': 'pending',
              })).json!
              as Map,
        ),
        ['x_other'],
      );
      expect(
        idsOf(
          (await host.readScheduled(otherGroup, host.memberToken, {
                'status': 'pending',
              })).json!
              as Map,
        ),
        ['x_group2'],
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'delivered',
              })).json!
              as Map,
        ),
        ['done1'],
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'cancelled',
              })).json!
              as Map,
        ),
        ['canc1'],
      );
      expect(
        idsOf(
          (await host.readScheduled(group, host.memberToken, {
                'status': 'expired',
              })).json!
              as Map,
        ),
        ['exp1'],
      );

      // Single-ID readback still keeps its exact shape and ownership rules.
      final byId = await host.readScheduled(group, host.memberToken, {
        'scheduledId': 'n1',
      });
      expect(byId.status, 200);
      final byIdPage = byId.json! as Map<String, Object?>;
      expect(idsOf(byIdPage), ['n1']);
      expect(byIdPage['hasMore'], false);
      expect(byIdPage.containsKey('nextCursor'), isFalse);
      expect(
        (await host.readScheduled(group, host.memberToken, {
          'scheduledId': 'x_other',
        })).status,
        404,
      );
    },
  );
}
