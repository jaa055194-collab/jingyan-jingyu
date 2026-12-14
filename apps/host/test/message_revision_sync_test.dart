/// P1-03 回归：编辑/撤回必须增量到达已经同步过的另一台设备。
///
/// 编辑与撤回原地更新正文并保留 `seq`，旧的增量查询只返回 `seq > afterSeq`，
/// 因此另一台设备永远拿不到修订。这里验证：宿主为每次编辑/撤回分配单调修订号，
/// 差集在**非零 afterSeq** 下按 `afterRevision` 返回修订行，并实时发布
/// `message.revision` 帧；旧客户端（不发送 afterRevision）的响应保持原样。
library;

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _AllowAll implements MembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => true;

  @override
  Future<bool> canRead(String accountId, String conversationId) async => true;
}

/// 加入群之前的 1、2 两条历史对该成员不可见（AC-01）。
class _FloorThree implements MembershipCheck, HistoryMembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => true;

  @override
  Future<bool> canRead(String accountId, String conversationId) async => true;

  @override
  Future<int?> firstVisibleSeq(String accountId, String conversationId) async =>
      3;
}

class _RecordingRevisions implements MessageRevisionPublisher {
  final List<Map<String, Object?>> published = <Map<String, Object?>>[];

  @override
  void publishMessageRevision(Map<String, Object?> messagePayload) {
    published.add(messagePayload);
  }
}

void main() {
  late _RecordingRevisions revisions;
  late Pipeline pipeline;

  setUp(() async {
    revisions = _RecordingRevisions();
    final services = HostServices();
    services.provide<MembershipCheck>(_AllowAll(), owner: 'test');
    services.provide<MessageRevisionPublisher>(revisions, owner: 'test');
    final module = MessagesModule();
    await module.configure(services);
    final router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'sender', deviceId: 'device-a'),
    );
  });

  Future<HostResponse> send(
    String conversation,
    String clientMsgId, {
    Pipeline? via,
  }) => (via ?? pipeline).handle(
    HostRequest(
      method: 'POST',
      path: Routes.messages.replaceFirst('{conversationId}', conversation),
      body: {
        'clientMsgId': clientMsgId,
        'kind': 'text',
        'body': {'text': clientMsgId},
      },
    ),
  );

  Future<HostResponse> edit(
    String conversation,
    String messageId,
    String text, {
    Pipeline? via,
  }) => (via ?? pipeline).handle(
    HostRequest(
      method: 'POST',
      path: Routes.messageEdit
          .replaceFirst('{conversationId}', conversation)
          .replaceFirst('{messageId}', messageId),
      body: {
        'body': {'text': text},
      },
    ),
  );

  Future<HostResponse> recall(
    String conversation,
    String messageId, {
    Pipeline? via,
  }) => (via ?? pipeline).handle(
    HostRequest(
      method: 'POST',
      path: Routes.messageRecall
          .replaceFirst('{conversationId}', conversation)
          .replaceFirst('{messageId}', messageId),
    ),
  );

  Future<HostResponse> sync(
    String conversation,
    Map<String, String> query, {
    Pipeline? via,
  }) => (via ?? pipeline).handle(
    HostRequest(
      method: 'GET',
      path: Routes.sync.replaceFirst('{conversationId}', conversation),
      query: query,
    ),
  );

  test('编辑与撤回分配单调修订号并实时发布', () async {
    const conversation = 'c';
    final first = await send(conversation, 'm1');
    final second = await send(conversation, 'm2');
    await send(conversation, 'm3');
    final firstId =
        ((first.json! as Map)['message']! as Map)['messageId']! as String;
    final secondId =
        ((second.json! as Map)['message']! as Map)['messageId']! as String;

    final edited = await edit(conversation, firstId, '改好的内容');
    expect(edited.status, 200);
    expect((edited.json! as Map)['revision'], 1);
    expect((edited.json! as Map)['body'], {'text': '改好的内容'});

    final recalled = await recall(conversation, secondId);
    expect(recalled.status, 200);
    expect(recalled.json! as Map, {'recalled': true});

    expect(revisions.published, hasLength(2));
    expect(revisions.published[0]['revision'], 1);
    expect(revisions.published[0]['messageId'], firstId);
    expect(revisions.published[0]['body'], {'text': '改好的内容'});
    expect(revisions.published[1]['revision'], 2);
    expect(revisions.published[1]['messageId'], secondId);
    expect(revisions.published[1]['body'], {'recalled': true});
  });

  test('非零 afterSeq 下按 afterRevision 增量返回修订行', () async {
    const conversation = 'c';
    final first = await send(conversation, 'm1');
    final second = await send(conversation, 'm2');
    await send(conversation, 'm3');
    final firstId =
        ((first.json! as Map)['message']! as Map)['messageId']! as String;
    final secondId =
        ((second.json! as Map)['message']! as Map)['messageId']! as String;
    await edit(conversation, firstId, '改好的内容');
    await recall(conversation, secondId);

    // 已同步到第 3 条的另一台设备：消息页为空，但修订必须到达。
    final behind = await sync(conversation, {
      'afterSeq': '3',
      'afterRevision': '0',
    });
    expect(behind.status, 200);
    final behindData = behind.json! as Map;
    expect(behindData['messages'], isEmpty);
    expect(behindData['hasMore'], isFalse);
    final rows = (behindData['revisions']! as List)
        .cast<Map<String, Object?>>();
    expect(rows.map((row) => row['seq']), [1, 2]);
    expect(rows.map((row) => row['revision']), [1, 2]);
    expect(rows.map((row) => (row['body']! as Map)['text'] ?? 'recalled'), [
      '改好的内容',
      'recalled',
    ]);

    // 已经合并到修订 1 的设备只拿到之后的修订。
    final next = await sync(conversation, {
      'afterSeq': '3',
      'afterRevision': '1',
    });
    final nextRows = ((next.json! as Map)['revisions']! as List)
        .cast<Map<String, Object?>>();
    expect(nextRows.map((row) => row['revision']), [2]);

    // 没有新修订时不产生多余字段。
    final settled = await sync(conversation, {
      'afterSeq': '3',
      'afterRevision': '2',
    });
    expect((settled.json! as Map).containsKey('revisions'), isFalse);
  });

  test('旧客户端（不发送 afterRevision）的差集响应保持原样', () async {
    const conversation = 'c';
    final first = await send(conversation, 'm1');
    await send(conversation, 'm2');
    final firstId =
        ((first.json! as Map)['message']! as Map)['messageId']! as String;
    await edit(conversation, firstId, '改好的内容');

    final legacy = await sync(conversation, const {'afterSeq': '0'});
    expect(legacy.status, 200);
    final data = legacy.json! as Map;
    expect(data.keys, unorderedEquals(['messages', 'hasMore']));
    expect(
      (data['messages']! as List)
          .cast<Map<String, Object?>>()
          .first['revision'],
      1,
      reason: '正文行携带当前修订号（附加字段，旧客户端忽略）',
    );
  });

  test('非法 afterRevision 被拒绝', () async {
    for (final value in ['-1', 'x']) {
      final response = await sync('c', {
        'afterSeq': '0',
        'afterRevision': value,
      });
      expect(response.status, 400, reason: 'afterRevision=$value');
    }
  });

  test('历史下界之外的消息不会通过修订泄露', () async {
    final services = HostServices();
    final membership = _FloorThree();
    services.provide<MembershipCheck>(membership, owner: 'test');
    services.provide<HistoryMembershipCheck>(membership, owner: 'test');
    final module = MessagesModule();
    await module.configure(services);
    final router = Router();
    module.mount(router);
    final local = Pipeline(
      router: router,
      authenticate: (_) async =>
          const Principal(accountId: 'sender', deviceId: 'device-a'),
    );
    const conversation = 'c';
    final first = await send(conversation, 'm1', via: local);
    await send(conversation, 'm2', via: local);
    final third = await send(conversation, 'm3', via: local);
    await edit(
      conversation,
      ((first.json! as Map)['message']! as Map)['messageId']! as String,
      '下界之外的旧正文',
      via: local,
    );
    await edit(
      conversation,
      ((third.json! as Map)['message']! as Map)['messageId']! as String,
      '可见的新正文',
      via: local,
    );

    final page = await sync(conversation, {
      'afterSeq': '0',
      'afterRevision': '0',
    }, via: local);
    expect(page.status, 200);
    final data = page.json! as Map;
    expect(data['firstVisibleSeq'], 3);
    expect((data['messages']! as List).map((m) => (m as Map)['seq']), [
      3,
    ], reason: '消息页同样从历史下界开始');
    final revisions = (data['revisions']! as List).cast<Map<String, Object?>>();
    expect(revisions.map((row) => row['seq']), [3]);
    expect((revisions.single['body']! as Map)['text'], '可见的新正文');
  });
}
