/// P2-01：账号+会话合并已读上界（保留设备游标）。
///
/// 设备 ACK 仍按 (conversation, device) 单调保存；账号合并位点是该账号所有
/// 设备已读的最大值，经差集响应的可选 `accountReadSeq` 下发（带 `readState=1`
/// 的新客户端才请求），并只前进不后退。旧客户端的 ACK/差集响应形状不变。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

class _RecordingReads implements MessageReadPublisher {
  final published =
      <({String conversationId, String accountId, int accountReadSeq})>[];

  @override
  void publishMessageRead({
    required String conversationId,
    required String accountId,
    required int accountReadSeq,
  }) {
    published.add((
      conversationId: conversationId,
      accountId: accountId,
      accountReadSeq: accountReadSeq,
    ));
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late ConversationService conversations;
  late Pipeline pipeline;
  late _RecordingReads reads;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  late Map<String, DeviceId> devices;
  var messageSerial = 0;
  const password = 'ack-boundary-test-password';

  Future<SqliteDatabase> openDatabase() => SqliteDatabase.open(
    '${directory.path}/host.sqlite',
    migrations: [
      ...allMigrations,
      ...accountsMigrations,
      ...messagesMigrations,
      ...socialMigrations,
      privateConversationMigration,
    ],
  );

  String syncPath(String conversationId) =>
      Routes.sync.replaceFirst('{conversationId}', conversationId);
  String ackPath(String conversationId) =>
      Routes.messageAck.replaceFirst('{conversationId}', conversationId);

  Future<HostResponse> ack(
    String conversationId,
    String bearer,
    int seq, {
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: 'POST',
      path: ackPath(conversationId),
      headers: {'authorization': 'Bearer $bearer'},
      body: {'seq': seq},
    ),
  );

  Future<HostResponse> sync(
    String conversationId,
    String bearer, {
    int afterSeq = 0,
    bool readState = true,
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: 'GET',
      path: syncPath(conversationId),
      headers: {'authorization': 'Bearer $bearer'},
      query: {'afterSeq': '$afterSeq', if (readState) 'readState': '1'},
    ),
  );

  Future<HostResponse> sendMessage(
    String conversationId,
    String bearer,
    String clientMsgId,
  ) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messages.replaceFirst('{conversationId}', conversationId),
      headers: {'authorization': 'Bearer $bearer'},
      body: {
        'clientMsgId': clientMsgId,
        'kind': 'text',
        'body': {'text': clientMsgId},
      },
    ),
  );

  Future<String> newGroupWithMessages(String owner, int count) async {
    final group = (await conversations.createGroup(
      ownerAccountId: ids[owner]!.value,
      name: 'Read state',
    )).value;
    for (var i = 0; i < count; i++) {
      expect(
        (await sendMessage(group.id, tokens['member']!, 'm$i')).status,
        200,
      );
    }
    return group.id;
  }

  /// Builds the authenticated host stack on the current database. Called again
  /// after reopening the file to prove the merged read position survives a
  /// host restart.
  Future<void> buildHost() async {
    final clock = FakeClock(DateTime.utc(2026, 11, 14));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    final messages = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'message-${++messageSerial}',
    );
    conversations = ConversationService(
      database: db,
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
    final direct = PrivateConversations(db: db, clock: clock);
    final membership = CombinedMembership(
      db: db,
      group: conversations,
      direct: direct,
    );
    final router = Router();
    reads = _RecordingReads();
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'read-state-test')
      ..provide<HistoryMembershipCheck>(membership, owner: 'read-state-test')
      ..provide<MessageReadPublisher>(reads, owner: 'read-state-test');
    final module = MessagesModule(
      store: messages,
      authenticate: DbAuthenticator(accounts).call,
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

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('message-read-state-');
    db = await openDatabase();
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    await buildHost();
    ids = {};
    tokens = {};
    devices = {};

    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    final adminTokens = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin device',
    )).value;
    tokens['admin'] = adminTokens.accessToken;
    final admin = (await accounts.scope(tokens['admin']!)).value;
    ids['member'] = (await admin.accounts.createHuman(
      displayName: 'Member',
      password: password,
    )).value;
    ids['other'] = (await admin.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    for (final name in ['member', 'other']) {
      final session = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name first device',
      )).value;
      tokens[name] = session.accessToken;
      devices[name] = session.deviceId;
    }
    final second = (await accounts.login(
      ids['member']!,
      password,
      deviceName: 'member second device',
    )).value;
    tokens['member2'] = second.accessToken;
    devices['member2'] = second.deviceId;
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('差集按 readState 增量下发账号合并上界；同步本身不标记已读', () async {
    final group = await newGroupWithMessages('member', 3);

    // 只有同步、没有 ACK：账号合并位点保持 0，同步不会把消息标为已读。
    final fresh = await sync(group, tokens['member2']!);
    expect(fresh.status, 200);
    expect((fresh.json! as Map)['accountReadSeq'], 0);
    expect(((fresh.json! as Map)['messages']! as List), hasLength(3));

    // 旧客户端不传 readState：差集响应保持原有字段集合，不出现新字段。
    final legacy = await sync(group, tokens['member']!, readState: false);
    expect(legacy.status, 200);
    expect((legacy.json! as Map).containsKey('accountReadSeq'), isFalse);
  });

  test('双端交替 ACK 取账号最大值，设备游标各自保留，事件只在上界前进时发出', () async {
    final group = await newGroupWithMessages('member', 4);

    expect((await ack(group, tokens['member']!, 2)).json, {
      'acknowledgedSeq': 2,
    });
    var data = (await sync(group, tokens['member2']!)).json! as Map;
    expect(data['accountReadSeq'], 2, reason: 'A 读过的位置 B 同步后即可见');

    // B 的低位 ACK 不改变合并上界，也不减少 B 自己的设备游标记录。
    expect((await ack(group, tokens['member2']!, 1)).json, {
      'acknowledgedSeq': 1,
    });
    data = (await sync(group, tokens['member2']!)).json! as Map;
    expect(data['accountReadSeq'], 2);

    // A 继续读到更高位置；B 的空页同步仍带最新账号上界。
    expect((await ack(group, tokens['member']!, 4)).json, {
      'acknowledgedSeq': 4,
    });
    data = (await sync(group, tokens['member2']!, afterSeq: 4)).json! as Map;
    expect(data['messages'], isEmpty);
    expect(data['hasMore'], isFalse);
    expect(data['accountReadSeq'], 4);

    // 设备游标仍按设备维度单调保留（B 的是 1，A 的是 4）。
    final rows = await db.query(
      'SELECT device_id, seq FROM message_acks WHERE conversation_id = ? '
      'ORDER BY device_id',
      [group],
    );
    expect(rows.map((row) => row['seq']).toSet(), {
      1,
      4,
    }, reason: '设备维度最大值不能被账号合并值覆盖');

    // 另一账号的 ACK 不会影响本账号的合并上界（另一个群内互不影响）。
    final otherGroup = (await conversations.createGroup(
      ownerAccountId: ids['other']!.value,
      name: 'Other read state',
    )).value;
    await sendMessage(otherGroup.id, tokens['other']!, 'o1');
    await sendMessage(otherGroup.id, tokens['other']!, 'o2');
    expect((await ack(otherGroup.id, tokens['other']!, 2)).status, 200);
    final unaffected = (await sync(group, tokens['member2']!)).json! as Map;
    expect(unaffected['accountReadSeq'], 4);
  });

  test('设备撤销不会让账号合并已读上界倒退', () async {
    final group = await newGroupWithMessages('member', 3);
    expect((await ack(group, tokens['member']!, 3)).status, 200);

    final scope = (await accounts.scope(tokens['member2']!)).value;
    expect(
      (await scope.devices.revoke(
        ids['member']!,
        DeviceId.parse(devices['member']!.value),
      )).isOk,
      isTrue,
    );

    // 被撤销设备不能再 ACK；另一台设备只读到 1，合并上界仍为 3。
    expect((await ack(group, tokens['member']!, 3)).status, 401);
    expect((await ack(group, tokens['member2']!, 1)).status, 200);
    final data = (await sync(group, tokens['member2']!)).json! as Map;
    expect(data['accountReadSeq'], 3);
  });

  test('升级前的旧 ACK 行按设备归属合并，重启后仍保持', () async {
    final group = await newGroupWithMessages('member', 3);
    // 旧版宿主只写 message_acks，没有账号合并表；用一台现存设备模拟旧行。
    await db.execute(
      'INSERT INTO message_acks(conversation_id, device_id, seq) VALUES (?, ?, ?)',
      [group, devices['member']!.value, 2],
    );

    final data = (await sync(group, tokens['member2']!)).json! as Map;
    expect(data['accountReadSeq'], 2, reason: '旧设备 ACK 必须计入合并上界');

    // 升级后低位的设备 ACK 不能把合并上界拉低。
    expect((await ack(group, tokens['member2']!, 1)).status, 200);
    expect(
      ((await sync(group, tokens['member2']!)).json! as Map)['accountReadSeq'],
      2,
    );

    // 重启（同一 SQLite 文件重新打开、重建宿主栈）后仍保持 2，低位 ACK
    // 也不会把它拉低。
    cipher.dispose();
    await db.close();
    db = await openDatabase();
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    await buildHost();
    expect((await ack(group, tokens['member2']!, 0)).json, {
      'acknowledgedSeq': 1,
    });
    expect(
      ((await sync(group, tokens['member2']!)).json! as Map)['accountReadSeq'],
      2,
    );
  });

  test('账号合并上界前进时发布 message.read，重复或低位 ACK 不重复发布', () async {
    final group = await newGroupWithMessages('member', 3);
    expect(reads.published, isEmpty, reason: '发送消息不产生已读事件');

    await ack(group, tokens['member']!, 2);
    expect(reads.published, [
      (
        conversationId: group,
        accountId: ids['member']!.value,
        accountReadSeq: 2,
      ),
    ]);

    // 另一台设备从 0→1：账号合并上界仍是 2，不重复发布，也不回退。
    await ack(group, tokens['member2']!, 1);
    expect(reads.published, hasLength(1));

    // 另一台设备读到 3：合并上界 2→3，发布一次。
    await ack(group, tokens['member2']!, 3);
    expect(reads.published.last, (
      conversationId: group,
      accountId: ids['member']!.value,
      accountReadSeq: 3,
    ));
    expect(reads.published, hasLength(2));

    // 更低的重复/重放 ACK 不发布、不倒退。
    await ack(group, tokens['member']!, 0);
    await ack(group, tokens['member2']!, 1);
    expect(reads.published, hasLength(2));
  });

  test('并发乱序 ACK 后合并上界等于各设备已读最大值，单调不倒退', () async {
    final group = await newGroupWithMessages('member', 5);
    await Future.wait([
      ack(group, tokens['member']!, 5),
      ack(group, tokens['member2']!, 2),
      ack(group, tokens['member']!, 1),
      ack(group, tokens['member2']!, 4),
      ack(group, tokens['member2']!, 3),
    ]);
    final data = (await sync(group, tokens['member2']!)).json! as Map;
    expect(data['accountReadSeq'], 5);
  });

  test('非法 readState 参数被拒绝', () async {
    final group = await newGroupWithMessages('member', 1);
    final response = await pipeline.handle(
      HostRequest(
        method: 'GET',
        path: syncPath(group),
        headers: {'authorization': 'Bearer ${tokens['member']!}'},
        query: {'afterSeq': '0', 'readState': 'yes'},
      ),
    );
    expect(response.status, 400);
  });
}
