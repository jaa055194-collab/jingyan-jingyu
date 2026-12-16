import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/messages/accepted_message_dispatcher.dart';
import 'package:jingyu_host/src/messages/accepted_message_observer.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/message_dispatch.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/scheduled.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/message_append_port.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _Membership implements MembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => true;

  @override
  Future<bool> canRead(String accountId, String conversationId) async => true;
}

class _Observer implements AcceptedMessageObserver {
  _Observer(this.id, {this.failuresRemaining = 0});

  final String id;
  int failuresRemaining;
  int calls = 0;
  final List<StoredMessage> seen = <StoredMessage>[];
  Completer<void>? gate;

  @override
  Future<void> onAccepted(StoredMessage message) async {
    calls++;
    final blocked = gate;
    if (blocked != null) await blocked.future;
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('observer $id failure');
    }
    seen.add(message);
  }
}

class _Events implements MessageEventPublisher, MessageRevisionPublisher {
  final List<Map<String, Object?>> messages = <Map<String, Object?>>[];
  final List<Map<String, Object?>> revisions = <Map<String, Object?>>[];

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    messages.add(messagePayload);
  }

  @override
  void publishMessageRevision(Map<String, Object?> messagePayload) {
    revisions.add(messagePayload);
  }

  @override
  void publishAiReplyDelta({
    required String conversationId,
    required String requestId,
    required String senderId,
    required String delta,
    required bool done,
    String? errorCode,
  }) {}
}

Future<void> _waitFor(
  Future<bool> Function() check, {
  FakeClock? clock,
  Duration timeout = const Duration(seconds: 8),
  String? reason,
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await check()) return;
    clock?.advance(const Duration(seconds: 1));
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  throw TimeoutException('condition not reached: ${reason ?? ''}');
}

final class _Stack {
  _Stack({
    required this.database,
    required this.cipher,
    required this.clock,
    required this.store,
    required this.dispatcher,
    required this.blind,
    required this.events,
    required this.observers,
    required this.module,
    required this.pipeline,
    this.scheduled,
  });

  final SqliteDatabase database;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final SqliteMessageStore store;
  final AcceptedMessageDispatcher dispatcher;
  final BlindIndexService? blind;
  final _Events events;
  final List<_Observer> observers;
  final MessagesModule module;
  final Pipeline pipeline;
  final ScheduledMessageService? scheduled;

  Future<HostResponse> send({
    String clientMsgId = 'm1',
    String text = 'hello dispatch',
    bool authenticated = true,
  }) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messages.replaceFirst('{conversationId}', 'c1'),
      headers: authenticated
          ? const {'authorization': 'Bearer test-token'}
          : const {},
      body: <String, Object?>{
        'clientMsgId': clientMsgId,
        'kind': 'text',
        'body': <String, Object?>{'text': text},
      },
    ),
  );

  Future<HostResponse> edit(String messageId, String text) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messageEdit
          .replaceFirst('{conversationId}', 'c1')
          .replaceFirst('{messageId}', messageId),
      headers: const {'authorization': 'Bearer test-token'},
      body: <String, Object?>{
        'body': <String, Object?>{'text': text},
      },
    ),
  );

  Future<HostResponse> recall(String messageId) => pipeline.handle(
    HostRequest(
      method: 'POST',
      path: Routes.messageRecall
          .replaceFirst('{conversationId}', 'c1')
          .replaceFirst('{messageId}', messageId),
      headers: const {'authorization': 'Bearer test-token'},
      body: const <String, Object?>{},
    ),
  );

  Future<List<Map<String, Object?>>> jobs({String? messageId}) =>
      database.query(
        'SELECT * FROM message_dispatch_jobs${messageId == null ? '' : ' WHERE message_id = ?'} ORDER BY rowid',
        [?messageId],
      );

  Future<void> close() async {
    await module.stop();
    await database.close();
    cipher.dispose();
  }
}

Future<_Stack> _openStack({
  String path = ':memory:',
  FakeClock? clock,
  List<_Observer> observers = const <_Observer>[],
  bool namedObservers = true,
  bool withBlindIndex = true,
  int maxAttempts = 5,
  bool startNow = true,
  bool withScheduled = false,
}) async {
  final database = await SqliteDatabase.open(
    path,
    migrations: [...allMigrations, ...messagesMigrations],
  );
  final cipher = AesGcmColumnCipher(List<int>.filled(32, 21));
  final c = clock ?? FakeClock(DateTime.utc(2026, 12, 16, 12));
  final store = SqliteMessageStore(database: database, cipher: cipher, clock: c);
  final blind = withBlindIndex
      ? BlindIndexService(database: database, cipher: cipher)
      : null;
  final events = _Events();
  final membership = _Membership();
  final dispatcher = AcceptedMessageDispatcher(
    database: database,
    clock: c,
    messages: store,
    blindIndex: blind,
    maxAttempts: maxAttempts,
    pollInterval: const Duration(milliseconds: 15),
    recoveryInterval: const Duration(milliseconds: 40),
    retryBackoff: (_) => const Duration(milliseconds: 20),
  );
  final services = HostServices()
    ..provide<MembershipCheck>(membership, owner: 'test')
    ..provide<MessageEventPublisher>(events, owner: 'test')
    ..provide<MessageRevisionPublisher>(events, owner: 'test');
  if (namedObservers) {
    services.provide<AcceptedMessageObservers>(
      AcceptedMessageObservers([
        for (final observer in observers)
          AcceptedMessageObserverEntry(observer.id, observer),
      ]),
      owner: 'test',
    );
  } else if (observers.isNotEmpty) {
    services.provide<AcceptedMessageObserver>(observers.first, owner: 'test');
  }
  final incoming = OwnerAiDirectIncoming(
    database: database,
    messages: store,
  );
  final scheduled = withScheduled
      ? ScheduledMessageService(
          database: database,
          cipher: cipher,
          store: store,
          clock: c,
          historyAccess:
              (tx, account, conversation, {required requirePost}) async => 1,
        )
      : null;
  final module = MessagesModule(
    store: store,
    appendIncoming: incoming.append,
    blind: blind,
    acceptedDispatch: dispatcher,
    scheduled: scheduled,
    clock: c,
  );
  await module.configure(services);
  if (startNow) await module.start();
  final router = Router();
  module.mount(router);
  final pipeline = Pipeline(
    router: router,
    authenticate: (request) async =>
        request.headers['authorization'] == 'Bearer test-token'
        ? const Principal(accountId: 'human', deviceId: 'device')
        : null,
  );
  return _Stack(
    database: database,
    cipher: cipher,
    clock: c,
    store: store,
    dispatcher: dispatcher,
    blind: blind,
    events: events,
    observers: observers,
    module: module,
    pipeline: pipeline,
    scheduled: scheduled,
  );
}

Future<({StoredMessage message, EnqueueReceipt receipt})> _appendWithOrigin(
  _Stack stack,
  String origin, {
  required String clientMsgId,
  required String text,
  String senderId = 'human',
}) => stack.database.transaction((tx) async {
  final appended = await stack.store.appendInTransaction(
    tx,
    conversationId: 'c1',
    senderId: senderId,
    clientMsgId: clientMsgId,
    kind: MessageKind.text,
    body: {'text': text},
    origin: origin,
  );
  expect(appended.isOk, isTrue);
  final message = appended.value.message;
  // Re-registering the same key is idempotent and returns the lane receipt.
  final receipt = await stack.dispatcher.enqueueInTransaction(
    tx,
    message.messageId,
    origin,
    0,
  );
  return (message: message, receipt: receipt);
});

void main() {
  test(
    'HTTP send registers per-destination jobs in the commit transaction and ACKs before observers',
    () async {
      final rules = _Observer('rules');
      final replies = _Observer('ownerReplies', failuresRemaining: 0);
      final stack = await _openStack(observers: [_Observer('unused'), rules, replies]);
      addTearDown(stack.close);
      rules.gate = Completer<void>();

      final pending = stack.send(clientMsgId: 'human-1');
      await Future<void>.delayed(const Duration(milliseconds: 150));
      final response = await pending;
      expect(response.status, 200);
      final payload = response.json as Map<String, Object?>;
      expect(payload['duplicate'], isFalse);
      final messageId =
          (payload['message'] as Map<String, Object?>)['messageId'] as String;

      // Atomic registration: the message and all of its destination rows exist
      // even though the observer fanout has not completed.
      expect(rules.seen, isEmpty);
      expect(replies.seen, isEmpty);
      final rows = await stack.jobs();
      expect(
        rows.map((row) => row['destination']).toSet(),
        {
          DispatchDestination.index,
          'observer:unused',
          'observer:rules',
          'observer:ownerReplies',
        },
      );
      expect(rows.every((row) => row['origin'] == MessageOrigin.human), isTrue);
      expect(rows.every((row) => row['operation'] == MessageOperation.append), isTrue);
      expect(rows.every((row) => row['revision'] == 0), isTrue);
      expect(
        await stack.database.query('SELECT 1 FROM accepted_message_jobs'),
        isEmpty,
      );
      // Ordinary ACK keeps the existing synchronous real-time push.
      expect(stack.events.messages, hasLength(1));
      expect(stack.events.messages.single['messageId'], messageId);

      rules.gate!.complete();
      await stack.dispatcher.waitForIdle(
        timeout: const Duration(seconds: 8),
      );
      expect(rules.seen.map((m) => m.messageId), [messageId]);
      expect(replies.seen.map((m) => m.messageId), [messageId]);
      expect(stack.observers.first.seen.map((m) => m.messageId), [messageId]);
      final done = await stack.jobs(messageId: messageId);
      expect(done.every((row) => row['state'] == 'done'), isTrue);
      expect(done.every((row) => row['failure_code'] == null), isTrue);
      expect(done.every((row) => row['attempts'] == 1), isTrue);
      expect(
        (await stack.blind!.candidates('dispatch')).value,
        [messageId],
      );
    },
  );

  test(
    'a rolled-back transaction commits neither the message nor its dispatch jobs',
    () async {
      final observer = _Observer('rules');
      final stack = await _openStack(observers: [observer]);
      addTearDown(stack.close);

      await expectLater(
        stack.database.transaction((tx) async {
          final appended = await stack.store.appendInTransaction(
            tx,
            conversationId: 'c1',
            senderId: 'human',
            clientMsgId: 'rolled-back',
            kind: MessageKind.text,
            body: const {'text': 'never committed'},
            origin: MessageOrigin.human,
          );
          expect(appended.isOk, isTrue);
          final inTx = await tx.query('SELECT * FROM message_dispatch_jobs');
          expect(inTx, isNotEmpty);
          throw StateError('rollback after append+enqueue');
        }),
        throwsStateError,
      );
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(await stack.database.query('SELECT * FROM messages'), isEmpty);
      expect(await stack.jobs(), isEmpty);
      expect(observer.seen, isEmpty);
      expect(stack.events.messages, isEmpty);
    },
  );

  test(
    'a crash after commit and before wake replays ready jobs after restart',
    () async {
      final dir = await Directory.systemTemp.createTemp('jingyu-m1-crash-');
      final path = '${dir.path}/host.sqlite';
      addTearDown(() => dir.delete(recursive: true));
      final clock = FakeClock(DateTime.utc(2026, 12, 16, 12));

      final first = await _openStack(
        path: path,
        clock: clock,
        observers: [_Observer('rules')],
        namedObservers: false,
        startNow: false,
      );
      final message = await first.database.transaction((tx) async {
        final appended = await first.store.appendInTransaction(
          tx,
          conversationId: 'c1',
          senderId: 'human',
          clientMsgId: 'crash-after-commit',
          kind: MessageKind.text,
          body: const {'text': 'committed before crash'},
          origin: MessageOrigin.human,
        );
        expect(appended.isOk, isTrue);
        return appended.value.message;
      });
      final beforeCrash = await first.jobs();
      expect(beforeCrash.map((row) => row['destination']).toSet(), {
        DispatchDestination.index,
        DispatchDestination.observer,
      });
      expect(beforeCrash.every((row) => row['state'] == 'ready'), isTrue);
      expect(beforeCrash.every((row) => row['attempts'] == 0), isTrue);
      await first.module.stop();
      await first.database.close();
      first.cipher.dispose();

      final observer = _Observer('rules');
      final second = await _openStack(
        path: path,
        clock: clock,
        observers: [observer],
        namedObservers: false,
        startNow: false,
      );
      addTearDown(second.close);
      await second.module.start();
      await _waitFor(
        () async => observer.seen.length == 1,
        reason: 'replayed observer after restart',
      );
      expect(observer.seen.single.messageId, message.messageId);
      await second.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      final after = await second.jobs();
      expect(after.every((row) => row['state'] == 'done'), isTrue);
      expect(after.every((row) => row['failure_code'] == null), isTrue);
      expect(
        (await second.blind!.candidates('committed')).value,
        [message.messageId],
      );
    },
  );

  test(
    'stale append jobs are skipped after recall; revision jobs remove the index and publish the revision',
    () async {
      final observer = _Observer('rules');
      final stack = await _openStack(
        observers: [observer],
        namedObservers: false,
        startNow: false,
      );
      addTearDown(stack.close);

      final message = await stack.database.transaction((tx) async {
        final appended = await stack.store.appendInTransaction(
          tx,
          conversationId: 'c1',
          senderId: 'human',
          clientMsgId: 'recalled-before-dispatch',
          kind: MessageKind.text,
          body: const {'text': 'soon recalled'},
          origin: MessageOrigin.human,
        );
        expect(appended.isOk, isTrue);
        return appended.value.message;
      });
      final recalled = await stack.store.recall(
        conversationId: 'c1',
        messageId: message.messageId,
        senderId: 'human',
      );
      expect(recalled.isOk, isTrue);

      await stack.module.start();
      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));

      expect(observer.seen, isEmpty, reason: 'recalled input has no observer effect');
      final rows = await stack.jobs(messageId: message.messageId);
      final appendRows = rows.where((row) => row['operation'] == MessageOperation.append);
      final recallRows = rows.where((row) => row['operation'] == MessageOperation.recall);
      expect(appendRows, isNotEmpty);
      expect(
        appendRows.every((row) => row['failure_code'] == 'stale_revision'),
        isTrue,
      );
      expect(appendRows.every((row) => row['state'] == 'done'), isTrue);
      expect(
        recallRows.map((row) => row['destination']).toSet(),
        {DispatchDestination.index, DispatchDestination.event},
      );
      expect(recallRows.every((row) => row['state'] == 'done'), isTrue);
      expect(recallRows.every((row) => row['failure_code'] == null), isTrue);
      expect(await stack.database.query('SELECT * FROM message_search_tokens'), isEmpty);
      expect(stack.events.revisions, hasLength(1));
      expect(stack.events.revisions.single['messageId'], message.messageId);
      expect(stack.events.revisions.single['revision'], 1);
      expect(stack.events.revisions.single['body'], {'recalled': true});
      expect(stack.events.messages, isEmpty);
    },
  );

  test(
    'destinations retry and complete independently; a persistently failing observer does not re-run or block others',
    () async {
      final healthy = _Observer('healthy');
      final flaky = _Observer('flaky', failuresRemaining: 1);
      final broken = _Observer('broken', failuresRemaining: 99);
      final clock = FakeClock(DateTime.utc(2026, 12, 16, 12));
      final stack = await _openStack(
        clock: clock,
        observers: [healthy, flaky, broken],
        maxAttempts: 2,
      );
      addTearDown(stack.close);

      final response = await stack.send(clientMsgId: 'partial-failure', text: 'partial failure');
      expect(response.status, 200);
      final messageId =
          ((response.json as Map)['message'] as Map)['messageId'] as String;

      await _waitFor(
        () async {
          final rows = await stack.jobs(messageId: messageId);
          return rows.isNotEmpty && rows.every((row) => row['state'] == 'done');
        },
        clock: clock,
        reason: 'all destinations reach a terminal receipt',
      );

      final rows = await stack.jobs(messageId: messageId);
      Map<String, Object?> row(String destination) =>
          rows.singleWhere((r) => r['destination'] == destination);
      expect(row(DispatchDestination.index)['failure_code'], isNull);
      expect(row(DispatchDestination.index)['attempts'], 1);
      expect(row('observer:healthy')['failure_code'], isNull);
      expect(row('observer:healthy')['attempts'], 1);
      expect(row('observer:flaky')['failure_code'], isNull);
      expect(row('observer:flaky')['attempts'], 2);
      expect(row('observer:broken')['failure_code'], 'observer');
      expect(row('observer:broken')['attempts'], 2);

      expect(healthy.calls, 1);
      expect(healthy.seen, hasLength(1));
      expect(flaky.calls, 2);
      expect(flaky.seen, hasLength(1), reason: 'one effect after a retried failure');
      expect(broken.calls, 2);
      expect(broken.seen, isEmpty);
      expect(healthy.seen.single.messageId, messageId);
      expect(
        (await stack.blind!.candidates('partial')).value,
        [messageId],
      );
      expect(stack.observers.length, 3);
    },
  );

  test(
    'origin dispatch table registers only the documented destination lanes',
    () async {
      final rules = _Observer('rules');
      final stack = await _openStack(observers: [rules]);
      addTearDown(stack.close);

      final human = await _appendWithOrigin(
        stack,
        MessageOrigin.human,
        clientMsgId: 'origin-human',
        text: 'human lane',
      );
      final greeting = await _appendWithOrigin(
        stack,
        MessageOrigin.ruleGreeting,
        clientMsgId: 'origin-greeting',
        text: 'greeting lane',
        senderId: 'ai',
      );
      final proactive = await _appendWithOrigin(
        stack,
        MessageOrigin.modelProactive,
        clientMsgId: 'origin-proactive',
        text: 'proactive lane',
        senderId: 'ai',
      );
      final scheduled = await _appendWithOrigin(
        stack,
        MessageOrigin.scheduled,
        clientMsgId: 'origin-scheduled',
        text: 'scheduled lane',
        senderId: 'ai',
      );
      final groupAi = await _appendWithOrigin(
        stack,
        MessageOrigin.groupAi,
        clientMsgId: 'origin-group-ai',
        text: 'group ai lane',
        senderId: 'ai',
      );
      final agent = await _appendWithOrigin(
        stack,
        MessageOrigin.agent,
        clientMsgId: 'origin-agent',
        text: 'agent lane',
        senderId: 'ai',
      );

      expect(human.receipt.indexAck, isTrue);
      expect(human.receipt.eventAck, isFalse);
      expect(greeting.receipt.indexAck, isFalse);
      expect(greeting.receipt.eventAck, isTrue);
      expect(proactive.receipt.indexAck, isFalse);
      expect(proactive.receipt.eventAck, isTrue);
      expect(scheduled.receipt.indexAck, isTrue);
      expect(scheduled.receipt.eventAck, isTrue);
      expect(groupAi.receipt.indexAck, isTrue);
      expect(groupAi.receipt.eventAck, isTrue);
      expect(agent.receipt.indexAck, isTrue);
      expect(agent.receipt.eventAck, isFalse);

      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      Future<Set<Object?>> destinations(StoredMessage message) async =>
          (await stack.jobs(messageId: message.messageId))
              .map((row) => row['destination'])
              .toSet();
      expect(await destinations(human.message), {
        DispatchDestination.index,
        'observer:rules',
      });
      expect(await destinations(greeting.message), {DispatchDestination.event});
      expect(await destinations(proactive.message), {DispatchDestination.event});
      expect(await destinations(scheduled.message), {
        DispatchDestination.index,
        DispatchDestination.event,
      });
      expect(await destinations(groupAi.message), {
        DispatchDestination.index,
        DispatchDestination.event,
      });
      expect(await destinations(agent.message), {DispatchDestination.index});

      // Only the human message reaches accepted-message observers.
      expect(rules.seen.map((m) => m.messageId), [human.message.messageId]);
      // Event lane published exactly the four sources whose plan has an event.
      expect(
        stack.events.messages.map((e) => (e['body'] as Map)['text']).toSet(),
        {'greeting lane', 'proactive lane', 'scheduled lane', 'group ai lane'},
      );
      expect(stack.events.revisions, isEmpty);
      expect(
        (await stack.blind!.candidates('scheduled')).value,
        [scheduled.message.messageId],
      );
      expect(
        (await stack.blind!.candidates('greeting')).value,
        isEmpty,
        reason: 'rule greeting plan has no index lane',
      );

      // Unknown origins are forward-compatible: no rows, false receipt, and
      // never a rollback of the committed message.
      final unknown = await stack.database.transaction((tx) async {
        final appended = await stack.store.appendInTransaction(
          tx,
          conversationId: 'c1',
          senderId: 'human',
          clientMsgId: 'origin-unknown',
          kind: MessageKind.text,
          body: const {'text': 'unknown origin'},
        );
        expect(appended.isOk, isTrue);
        return stack.dispatcher.enqueueInTransaction(
          tx,
          appended.value.message.messageId,
          'future_origin',
          0,
        );
      });
      expect(unknown.indexAck, isFalse);
      expect(unknown.eventAck, isFalse);
    },
  );

  test(
    'independent scheduled delivery registers its scheduled index and event lanes inside the delivery transaction',
    () async {
      final rules = _Observer('rules');
      final stack = await _openStack(
        observers: [rules],
        withScheduled: true,
      );
      addTearDown(stack.close);
      final scheduled = stack.scheduled!;

      final created = await scheduled.schedule(
        conversationId: 'c1',
        senderId: 'human',
        kind: MessageKind.text,
        body: const {'text': 'scheduled dispatch'},
        deliverAt: stack.clock.now().add(const Duration(seconds: 2)),
      );
      expect(created.isOk, isTrue);
      final id = created.value['id']! as String;
      stack.clock.advance(const Duration(seconds: 3));
      expect(await scheduled.deliverDue(), 1);

      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      final message = (await stack.database.query(
        'SELECT message_id FROM messages WHERE client_msg_id = ?',
        ['scheduled:$id'],
      )).single;
      final messageId = message['message_id']! as String;
      final rows = await stack.jobs(messageId: messageId);
      expect(rows.map((row) => row['destination']).toSet(), {
        DispatchDestination.index,
        DispatchDestination.event,
      });
      expect(rows.every((row) => row['origin'] == MessageOrigin.scheduled), isTrue);
      expect(rows.every((row) => row['operation'] == MessageOperation.append), isTrue);
      expect(rows.every((row) => row['state'] == 'done'), isTrue);
      expect(rows.every((row) => row['failure_code'] == null), isTrue);
      // The queue is the only post-commit path: one real-time event, one index,
      // no accepted-message observer effect, and the recovery marker is set.
      expect(stack.events.messages, hasLength(1));
      expect(stack.events.messages.single['messageId'], messageId);
      expect(stack.events.revisions, isEmpty);
      expect((await stack.blind!.candidates('scheduled')).value, [messageId]);
      expect(rules.seen, isEmpty);
      final published = (await stack.database.query(
        'SELECT delivered_published_at FROM scheduled_messages WHERE id = ?',
        [id],
      )).single['delivered_published_at'];
      expect(published, isNotNull);
    },
  );

  test(
    'edit and recall register revision jobs atomically without re-triggering observers',
    () async {
      final rules = _Observer('rules');
      final stack = await _openStack(observers: [rules]);
      addTearDown(stack.close);

      final response = await stack.send(clientMsgId: 'rev-1', text: 'original text');
      expect(response.status, 200);
      final messageId =
          ((response.json as Map)['message'] as Map)['messageId'] as String;
      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      expect(rules.seen, hasLength(1));
      expect((await stack.blind!.candidates('original')).value, [messageId]);

      final edited = await stack.edit(messageId, 'edited text');
      expect(edited.status, 200, reason: '${edited.json}');
      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      final afterEdit = await stack.jobs(messageId: messageId);
      final editRows = afterEdit.where((row) => row['operation'] == MessageOperation.edit);
      expect(editRows.map((row) => row['destination']).toSet(), {
        DispatchDestination.index,
        DispatchDestination.event,
      });
      expect(editRows.every((row) => row['state'] == 'done'), isTrue);
      expect(editRows.every((row) => row['failure_code'] == null), isTrue);
      expect(editRows.every((row) => row['revision'] == 1), isTrue);
      expect(rules.calls, 1, reason: 'edit never re-runs accepted observers');
      expect(stack.events.revisions, hasLength(1));
      expect(stack.events.revisions.single['revision'], 1);
      expect((stack.events.revisions.single['body'] as Map)['text'], 'edited text');
      expect((await stack.blind!.candidates('edited')).value, [messageId]);
      expect((await stack.blind!.candidates('original')).value, isEmpty);

      final recalled = await stack.recall(messageId);
      expect(recalled.status, 200, reason: '${recalled.json}');
      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      final afterRecall = await stack.jobs(messageId: messageId);
      final recallRows = afterRecall.where(
        (row) => row['operation'] == MessageOperation.recall,
      );
      expect(recallRows.map((row) => row['destination']).toSet(), {
        DispatchDestination.index,
        DispatchDestination.event,
      });
      expect(recallRows.every((row) => row['state'] == 'done'), isTrue);
      expect(recallRows.every((row) => row['revision'] == 2), isTrue);
      expect(rules.calls, 1, reason: 'recall never re-runs accepted observers');
      expect(stack.events.revisions, hasLength(2));
      expect(stack.events.revisions.last['revision'], 2);
      expect(stack.events.revisions.last['body'], {'recalled': true});
      expect((await stack.blind!.candidates('edited')).value, isEmpty);
    },
  );

  test(
    'duplicate idempotent sends register one set of destination jobs',
    () async {
      final rules = _Observer('rules');
      final stack = await _openStack(observers: [rules]);
      addTearDown(stack.close);

      final first = await stack.send(clientMsgId: 'dup-1', text: 'once');
      final second = await stack.send(clientMsgId: 'dup-1', text: 'once');
      expect(first.status, 200);
      expect(second.status, 200);
      expect((second.json as Map)['duplicate'], isTrue);
      await stack.dispatcher.waitForIdle(timeout: const Duration(seconds: 8));
      final rows = await stack.jobs();
      expect(rows.map((row) => row['destination']).toSet(), {
        DispatchDestination.index,
        'observer:rules',
      });
      expect(rows.every((row) => row['attempts'] == 1), isTrue);
      expect(rules.calls, 1);
      expect(stack.events.messages, hasLength(1));
    },
  );

  test('a rejected append registers no dispatch jobs', () async {
    final database = await SqliteDatabase.open(
      ':memory:',
      migrations: [...allMigrations, ...messagesMigrations],
    );
    final cipher = AesGcmColumnCipher(List<int>.filled(32, 22));
    final clock = FakeClock(DateTime.utc(2026, 12, 16, 12));
    final store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final observer = _Observer('rules');
    final dispatcher = AcceptedMessageDispatcher(
      database: database,
      clock: clock,
      messages: store,
    );
    final module = MessagesModule(
      store: store,
      appendIncoming:
          ({
            required conversationId,
            required senderId,
            required clientMsgId,
            required kind,
            required body,
            String? origin,
          }) async => err(FailureCode.internal, 'append rejected'),
      acceptedDispatch: dispatcher,
      clock: clock,
    );
    final services = HostServices()
      ..provide<MembershipCheck>(_Membership(), owner: 'test')
      ..provide<AcceptedMessageObserver>(observer, owner: 'test');
    await module.configure(services);
    await module.start();
    addTearDown(() async {
      await module.stop();
      await database.close();
      cipher.dispose();
    });
    final router = Router();
    module.mount(router);
    final pipeline = Pipeline(
      router: router,
      authenticate: (request) async =>
          request.headers['authorization'] == 'Bearer test-token'
          ? const Principal(accountId: 'human', deviceId: 'device')
          : null,
    );
    final response = await pipeline.handle(
      HostRequest(
        method: 'POST',
        path: Routes.messages.replaceFirst('{conversationId}', 'c1'),
        headers: const {'authorization': 'Bearer test-token'},
        body: const {
          'clientMsgId': 'rejected-append',
          'kind': 'text',
          'body': {'text': 'x'},
        },
      ),
    );
    expect(response.status, isNot(200));
    await Future<void>.delayed(const Duration(milliseconds: 60));
    expect(await database.query('SELECT * FROM message_dispatch_jobs'), isEmpty);
    expect(await database.query('SELECT * FROM accepted_message_jobs'), isEmpty);
    expect(observer.seen, isEmpty);
  });
}
