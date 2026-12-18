/// M2 独立验收（verify-m2）：隐藏闪照缺号与账号离开删除缺号混在同一页。
///
/// 差集响应必须同时给出扫描上界（闪照隐藏行）与已证明删除序号，两者互不冒充：
/// 隐藏闪照绝不进入 `deletedSeqs`、没有删除记录的缺号仍然失败、可见行保持顺序
/// 且每条只出现一次。使用真实 SQLite 消息存储、真实闪照服务与真实删除标记
/// （账号离开流程），而不是替身。
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/flash_photos.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/message_seq_deletions.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _AllowAll implements MembershipCheck, HistoryMembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => true;

  @override
  Future<bool> canRead(String accountId, String conversationId) async => true;

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) async =>
      1;
}

void main() {
  late SqliteDatabase db;
  late SqliteMessageStore store;
  late FlashPhotoService flash;
  late FakeClock clock;
  late MessagesModule module;
  late Directory mediaDir;

  setUp(() async {
    mediaDir = await Directory.systemTemp.createTemp('m2-gap-mix-');
    addTearDown(() => mediaDir.delete(recursive: true));
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    final cipher = AesGcmColumnCipher.dartBackend(
      List<int>.generate(32, (i) => i),
    );
    clock = FakeClock(DateTime.utc(2026, 12, 15));
    store = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    flash = FlashPhotoService(
      database: db,
      cipher: cipher,
      clock: clock,
      attachments: AttachmentService(
        database: db,
        cipher: cipher,
        mediaDir: '${mediaDir.path}/media',
        clock: clock,
      ),
    );
    for (final id in ['admin', 'b', 'viewer']) {
      await db.execute(
        'INSERT INTO account(id, display_name, kind, is_admin, disabled, '
        'password_hash, failed_passwords, locked_until) '
        "VALUES (?, ?, 'human', ?, 0, 'hash', 0, 0)",
        [id, id, id == 'admin' ? 1 : 0],
      );
    }
    await db.execute(
      'INSERT INTO social_conversations'
      '(id, owner_account_id, name, history_visibility, created_at) '
      "VALUES ('g', 'admin', '群', 'all', 0)",
    );
    for (final member in ['admin', 'b', 'viewer']) {
      await db.execute(
        'INSERT INTO social_members'
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, 0, 1)',
        ['g', member],
      );
    }
    final services = HostServices();
    final membership = _AllowAll();
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    module = MessagesModule(
      store: store,
      flash: flash,
      deletions: SqliteMessageDeletionLog(database: db),
    );
    await module.configure(services);
  });

  tearDown(() => db.close());

  Future<int> text(String sender, String body) async => (await store.append(
    conversationId: 'g',
    senderId: sender,
    clientMsgId: 'cm-$body',
    kind: MessageKind.text,
    body: {'text': body},
  )).value.message.seq;

  /// 追加一条闪照并对 [viewer] 焚毁（5 秒展示窗口已过）。
  Future<int> burnedFlash(String sender, String tag) async {
    final message = (await store.append(
      conversationId: 'g',
      senderId: sender,
      clientMsgId: 'cm-flash-$tag',
      kind: MessageKind.flash,
      body: {'attachmentId': 'att-$tag'},
    )).value.message;
    await flash.register(
      messageId: message.messageId,
      conversationId: 'g',
      senderId: sender,
      attachmentId: 'att-$tag',
    );
    await db.execute(
      'INSERT INTO flash_photo_views(message_id, viewer_id, opened_at, consumed_at) '
      'VALUES (?, ?, ?, ?)',
      [
        message.messageId,
        'viewer',
        clock.now().toUtc().toIso8601String(),
        clock.now().toUtc().toIso8601String(),
      ],
    );
    return message.seq;
  }

  Future<Map<String, Object?>> sync(Map<String, String> query) async {
    final router = Router();
    module.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'viewer', deviceId: 'device'),
    );
    final response = await pipeline.handle(
      HostRequest(
        method: 'GET',
        path: Routes.sync.replaceFirst('{conversationId}', 'g'),
        query: query,
      ),
    );
    return {
      'status': response.status,
      if (response.json is Map)
        ...(response.json as Map).cast<String, Object?>(),
    };
  }

  List<int> seqsOf(Map<String, Object?> page) => [
    for (final row in (page['messages'] as List).cast<Map<String, Object?>>())
      row['seq']! as int,
  ];

  test('P0-01：游标 1，隐藏 2、保留 3/4，扫描上界 4 一并下发', () async {
    expect(await text('admin', 'one'), 1);
    expect(await burnedFlash('admin', 'two'), 2);
    expect(await text('admin', 'three'), 3);
    expect(await text('admin', 'four'), 4);

    final page = await sync(const {'afterSeq': '1'});
    expect(page['status'], 200, reason: '$page');
    expect(seqsOf(page), [3, 4]);
    expect(page['nextAfterSeq'], 4);
    expect(page.containsKey('deletedSeqs'), isFalse);
    expect(page['hasMore'], isFalse);
    expect(page['accountReadSeq'], isNull);
  });

  test('整页隐藏：跨过隐藏页提交扫描上界并继续给出可见行', () async {
    expect(await text('admin', 'one'), 1);
    expect(await burnedFlash('admin', 'two'), 2);
    expect(await burnedFlash('admin', 'three'), 3);
    expect(await text('admin', 'four'), 4);

    final page = await sync(const {'afterSeq': '1', 'limit': '2'});
    expect(page['status'], 200, reason: '$page');
    expect(seqsOf(page), [4]);
    expect(page['nextAfterSeq'], 4);
    expect(page['hasMore'], isFalse);
  });

  test('隐藏闪照与离开删除同页：两类缺号分别标明', () async {
    expect(await text('admin', 'one'), 1); // 1
    expect(await burnedFlash('admin', 'two'), 2); // 2 hidden flash
    expect(await text('b', 'three'), 3); // 3 deleted by departure
    expect(await burnedFlash('admin', 'four'), 4); // 4 hidden flash
    expect(await text('admin', 'five'), 5); // 5 visible

    await SqliteDepartureStore(
      database: db,
    ).purge('b', aiDisposition: AiDisposition.delete);

    final page = await sync(const {'afterSeq': '0'});
    expect(page['status'], 200, reason: '$page');
    expect(seqsOf(page), [1, 5]);
    expect(page['nextAfterSeq'], 5);
    expect(page['deletedSeqs'], [3], reason: '只有删除记录，没有闪照序号');
    expect(page['hasMore'], isFalse);

    // 小页跨页：隐藏页与删除缺号交错时仍然能一路推进到尾部。
    final first = await sync(const {'afterSeq': '0', 'limit': '1'});
    expect(seqsOf(first), [1]);
    expect(first['hasMore'], isTrue);
    expect(first.containsKey('nextAfterSeq'), isFalse);
    final second = await sync(const {'afterSeq': '1', 'limit': '1'});
    expect(second['status'], 200, reason: '$second');
    expect(seqsOf(second), [5]);
    expect(second['nextAfterSeq'], 5);
    expect(second['deletedSeqs'], [3]);
    expect(second['hasMore'], isFalse);
  });

  test('首行即缺号 + 多条缺口：可见行各自一次，删除序号不重复', () async {
    expect(await burnedFlash('admin', 'one'), 1); // hidden first row
    expect(await text('b', 'two'), 2); // deleted
    expect(await burnedFlash('admin', 'three'), 3); // hidden
    expect(await text('admin', 'four'), 4); // visible
    expect(await text('b', 'five'), 5); // deleted
    expect(await text('admin', 'six'), 6); // visible

    await SqliteDepartureStore(
      database: db,
    ).purge('b', aiDisposition: AiDisposition.delete);

    final page = await sync(const {'afterSeq': '0'});
    expect(page['status'], 200, reason: '$page');
    expect(seqsOf(page), [4, 6]);
    expect(page['nextAfterSeq'], 6);
    expect(page['deletedSeqs'], [2, 5]);
  });

  test('尾部缺号：有删除标记继续同步（新消息到达时随页下发），无标记显式失败', () async {
    expect(await text('admin', 'one'), 1);
    expect(await text('admin', 'two'), 2);
    expect(await text('b', 'three'), 3);
    expect(await text('b', 'four'), 4);
    expect(await text('b', 'five'), 5);
    await SqliteDepartureStore(
      database: db,
    ).purge('b', aiDisposition: AiDisposition.delete);

    // 已记录的尾空洞不阻断：可见行 1、2 正常返回。
    final tail = await sync(const {'afterSeq': '0'});
    expect(tail['status'], 200, reason: '$tail');
    expect(seqsOf(tail), [1, 2]);

    // 新消息 6 到达：扫描越过尾部删除空洞，一并下发 deletedSeqs。
    expect(await text('admin', 'six'), 6);
    final next = await sync(const {'afterSeq': '2'});
    expect(next['status'], 200, reason: '$next');
    expect(seqsOf(next), [6]);
    expect(next['deletedSeqs'], [3, 4, 5]);
  });

  test('没有删除记录的尾部缺号：差集不再静默返回 200，而是显式失败', () async {
    expect(await text('admin', 'one'), 1);
    expect(await text('admin', 'two'), 2);
    expect(await text('admin', 'three'), 3);
    // 尾部损坏：没有任何删除证据地删掉最后一条。
    await db.execute('DELETE FROM messages WHERE seq = 3');
    expect(await store.headSeq('g'), 3);

    final page = await sync(const {'afterSeq': '0'});
    expect(page['status'], 500, reason: '$page');
    expect(page['error'], 'internal');
  });

  test('没有删除记录的缺号即使混有隐藏闪照也失败', () async {
    expect(await text('admin', 'one'), 1);
    expect(await burnedFlash('admin', 'two'), 2);
    expect(await text('admin', 'three'), 3);
    expect(await text('admin', 'four'), 4);
    // 存储损坏：没有离开/删除证据地删掉一条可见消息。
    await db.execute('DELETE FROM messages WHERE seq = 3');

    final page = await sync(const {'afterSeq': '0'});
    expect(page['status'], 500, reason: '$page');
    expect(page['error'], 'internal');
  });
}
