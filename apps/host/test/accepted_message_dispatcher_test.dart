import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/messages/accepted_message_dispatcher.dart';
import 'package:jingyu_host/src/messages/accepted_message_observer.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _Membership implements MembershipCheck {
  bool allowed = true;

  @override
  Future<bool> canPost(String accountId, String conversationId) async =>
      allowed;

  @override
  Future<bool> canRead(String accountId, String conversationId) async =>
      allowed;
}

class _RecordingObserver implements AcceptedMessageObserver {
  final List<StoredMessage> seen = <StoredMessage>[];
  Completer<void>? gate;
  int failuresRemaining = 0;

  @override
  Future<void> onAccepted(StoredMessage message) async {
    if (failuresRemaining > 0) {
      failuresRemaining--;
      throw StateError('observer failure');
    }
    final blocked = gate;
    if (blocked != null) await blocked.future;
    seen.add(message);
  }
}

class _RecordingPublisher implements MessageEventPublisher {
  final List<Map<String, Object?>> events = <Map<String, Object?>>[];

  @override
  void publishMessageEvent(Map<String, Object?> messagePayload) {
    events.add(messagePayload);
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

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('condition not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

final class _Harness {
  _Harness({
    required this.database,
    required this.cipher,
    required this.clock,
    required this.store,
    required this.observer,
    required this.publisher,
    required this.membership,
    required this.dispatcher,
    required this.module,
    required this.pipeline,
  });

  final SqliteDatabase database;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final SqliteMessageStore store;
  final _RecordingObserver observer;
  final _RecordingPublisher publisher;
  final _Membership membership;
  final AcceptedMessageDispatcher dispatcher;
  final MessagesModule module;
  final Pipeline pipeline;

  Future<HostResponse> send({
    String conversation = 'c1',
    String clientMsgId = 'one',
    bool authenticated = true,
    bool mention = false,
  }) {
    final body = <String, Object?>{
      'clientMsgId': clientMsgId,
      'kind': 'text',
      'body': <String, Object?>{
        'text': 'hello latency',
        if (mention)
          'mentionAccountIds': <String>['ai'],
      },
    };
    return pipeline.handle(
      HostRequest(
        method: 'POST',
        path: Routes.messages.replaceFirst('{conversationId}', conversation),
        headers: authenticated
            ? const {'authorization': 'Bearer test-token'}
            : const {},
        body: body,
      ),
    );
  }

  Future<void> close() async {
    await module.stop();
    await database.close();
    cipher.dispose();
  }
}

Future<_Harness> _harness({
  bool withBlindIndex = false,
  Duration pollInterval = const Duration(milliseconds: 30),
  Duration recoveryInterval = const Duration(seconds: 5),
}) async {
  final database = await SqliteDatabase.open(
    ':memory:',
    migrations: [...allMigrations, ...messagesMigrations],
  );
  final cipher = AesGcmColumnCipher(List<int>.filled(32, 7));
  final clock = FakeClock(DateTime.utc(2026, 12, 8, 16));
  final store = SqliteMessageStore(
    database: database,
    cipher: cipher,
    clock: clock,
  );
  final blind = withBlindIndex
      ? BlindIndexService(database: database, cipher: cipher)
      : null;
  final observer = _RecordingObserver();
  final publisher = _RecordingPublisher();
  final membership = _Membership();
  final dispatcher = AcceptedMessageDispatcher(
    database: database,
    clock: clock,
    messages: store,
    blindIndex: blind,
    pollInterval: pollInterval,
    recoveryInterval: recoveryInterval,
    retryBackoff: (_) => const Duration(milliseconds: 30),
  );
  final services = HostServices()
    ..provide<MembershipCheck>(membership, owner: 'test')
    ..provide<AcceptedMessageObserver>(observer, owner: 'test')
    ..provide<MessageEventPublisher>(publisher, owner: 'test');
  final module = MessagesModule(
    store: store,
    blind: blind,
    acceptedDispatch: dispatcher,
    clock: clock,
  );
  await module.configure(services);
  await module.start();
  final router = Router();
  module.mount(router);
  final pipeline = Pipeline(
    router: router,
    authenticate: (request) async =>
        request.headers['authorization'] == 'Bearer test-token'
        ? const Principal(accountId: 'human', deviceId: 'device')
        : null,
  );
  return _Harness(
    database: database,
    cipher: cipher,
    clock: clock,
    store: store,
    observer: observer,
    publisher: publisher,
    membership: membership,
    dispatcher: dispatcher,
    module: module,
    pipeline: pipeline,
  );
}

void main() {
  test('HTTP ACK returns before the accepted-message observer finishes', () async {
    final harness = await _harness();
    addTearDown(harness.close);
    harness.observer.gate = Completer<void>();

    final pending = harness.send();
    // Give the send path a generous window; a coupled implementation would
    // still be blocked on the observer gate and never complete.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final response = await pending.timeout(const Duration(seconds: 3));

    expect(response.status, 200);
    final payload = response.json as Map<String, Object?>;
    expect(payload['duplicate'], isFalse);
    expect(payload['message'], isA<Map<String, Object?>>());
    expect(harness.observer.seen, isEmpty);
    expect(harness.publisher.events, hasLength(1));
    expect(
      harness.publisher.events.single['messageId'],
      (payload['message'] as Map<String, Object?>)['messageId'],
    );

    harness.observer.gate!.complete();
    await _waitUntil(() => harness.observer.seen.length == 1);
    // R3 M1: new sends register per-destination rows; the legacy intent table
    // only carries rows written by older processes.
    final jobs = await harness.database.query(
      'SELECT state, failure_code FROM message_dispatch_jobs',
    );
    expect(jobs, hasLength(1));
    expect(jobs.single['state'], 'done');
    expect(jobs.single['failure_code'], isNull);
    expect(
      await harness.database.query('SELECT 1 FROM accepted_message_jobs'),
      isEmpty,
    );
  });

  test('duplicate idempotent send never enqueues a second dispatch', () async {
    final harness = await _harness();
    addTearDown(harness.close);

    final first = await harness.send(clientMsgId: 'same');
    final second = await harness.send(clientMsgId: 'same');
    expect(first.status, 200);
    expect(second.status, 200);
    expect((second.json as Map)['duplicate'], isTrue);
    await _waitUntil(() => harness.observer.seen.length == 1);
    final jobs = await harness.database.query(
      'SELECT state, attempts FROM message_dispatch_jobs',
    );
    expect(jobs, hasLength(1));
    expect(jobs.single['attempts'], 1);
    expect(harness.publisher.events, hasLength(1));
  });

  test('crash between append and promotion is recovered after restart', () async {
    final dir = await Directory.systemTemp.createTemp('jingyu-dispatch-');
    final path = '${dir.path}/host.sqlite';
    final clock = FakeClock(DateTime.utc(2026, 12, 8, 16));

    var database = await SqliteDatabase.open(
      path,
      migrations: [...allMigrations, ...messagesMigrations],
    );
    var cipher = AesGcmColumnCipher(List<int>.filled(32, 9));
    var store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final firstDispatcher = AcceptedMessageDispatcher(
      database: database,
      clock: clock,
      messages: store,
    );
    await firstDispatcher.prepare(
      conversationId: 'c1',
      senderId: 'human',
      clientMsgId: 'crash',
    );
    final appended = await store.append(
      conversationId: 'c1',
      senderId: 'human',
      clientMsgId: 'crash',
      kind: MessageKind.text,
      body: const {'text': 'committed before crash'},
    );
    expect(appended.isOk, isTrue);
    // No commit() promotion: the process "crashed" here.
    await database.close();
    cipher.dispose();

    database = await SqliteDatabase.open(
      path,
      migrations: [...allMigrations, ...messagesMigrations],
    );
    cipher = AesGcmColumnCipher(List<int>.filled(32, 9));
    store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final observer = _RecordingObserver();
    final dispatcher = AcceptedMessageDispatcher(
      database: database,
      clock: clock,
      messages: store,
      pollInterval: const Duration(milliseconds: 30),
      pendingRecoveryAfter: Duration.zero,
      maxPendingAge: const Duration(milliseconds: 400),
      recoveryInterval: const Duration(milliseconds: 50),
    );
    final services = HostServices()
      ..provide<AcceptedMessageObserver>(observer, owner: 'test');
    await dispatcher.start(services);
    addTearDown(() async {
      await dispatcher.stop();
      await database.close();
      cipher.dispose();
      await dir.delete(recursive: true);
    });

    await _waitUntil(() => observer.seen.length == 1, timeout: const Duration(seconds: 4));
    expect(observer.seen.single.body, {'text': 'committed before crash'});
    final job = (await database.query(
      'SELECT state, failure_code FROM accepted_message_jobs',
    )).single;
    expect(job['state'], 'done');
    expect(job['failure_code'], isNull);
  });

  test('a failed append cancels the pending intent', () async {
    final harness = await _harness();
    addTearDown(harness.close);
    await harness.dispatcher.prepare(
      conversationId: 'c1',
      senderId: 'human',
      clientMsgId: 'rejected',
    );
    await harness.dispatcher.cancel(
      conversationId: 'c1',
      senderId: 'human',
      clientMsgId: 'rejected',
    );
    expect(
      await harness.database.query(
        'SELECT * FROM accepted_message_jobs',
      ),
      isEmpty,
    );
    expect(harness.observer.seen, isEmpty);
  });

  test('a rejected append from the send seam registers no dispatch', () async {
    final database = await SqliteDatabase.open(
      ':memory:',
      migrations: [...allMigrations, ...messagesMigrations],
    );
    final cipher = AesGcmColumnCipher(List<int>.filled(32, 11));
    final clock = FakeClock(DateTime.utc(2026, 12, 8, 16));
    final store = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final observer = _RecordingObserver();
    final membership = _Membership();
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
          }) async => err(FailureCode.internal, 'append rejected'),
      acceptedDispatch: dispatcher,
      clock: clock,
    );
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'test')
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
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(
      await database.query(
        'SELECT * FROM accepted_message_jobs',
      ),
      isEmpty,
    );
    expect(
      await database.query(
        'SELECT * FROM message_dispatch_jobs',
      ),
      isEmpty,
    );
    expect(observer.seen, isEmpty);
  });

  test('dispatcher retries a throwing observer then completes', () async {
    final harness = await _harness();
    addTearDown(harness.close);
    harness.observer.failuresRemaining = 1;
    final response = await harness.send(clientMsgId: 'retry');
    expect(response.status, 200);
    // Let the first attempt fail and schedule the bounded retry, then advance
    // the injected clock past the backoff so the worker can claim it again.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    harness.clock.advance(const Duration(seconds: 1));
    await _waitUntil(() => harness.observer.seen.length == 1);
    final job = (await harness.database.query(
      'SELECT state, attempts FROM message_dispatch_jobs',
    )).single;
    expect(job['state'], 'done');
    expect(job['attempts'], greaterThanOrEqualTo(2));
  });

  test('search blind index runs on the queue, not on the send response', () async {
    final harness = await _harness(withBlindIndex: true);
    addTearDown(harness.close);
    final response = await harness.send(clientMsgId: 'indexed');
    expect(response.status, 200);
    await _waitUntil(() => harness.observer.seen.length == 1);
    final tokens = await harness.database.query(
      'SELECT * FROM message_search_tokens',
    );
    expect(tokens, isNotEmpty);
  });

  test('flash messages stay out of the blind index', () async {
    final harness = await _harness(withBlindIndex: true);
    addTearDown(harness.close);
    final appended = await harness.store.append(
      conversationId: 'c1',
      senderId: 'human',
      clientMsgId: 'flash-one',
      kind: MessageKind.flash,
      body: const {'attachmentId': 'att-1'},
    );
    expect(appended.isOk, isTrue);
    await harness.dispatcher.commit(appended.value.message);
    await _waitUntil(() => harness.observer.seen.length == 1);
    expect(
      await harness.database.query('SELECT * FROM message_search_tokens'),
      isEmpty,
    );
    expect(harness.publisher.events, isEmpty);
  });
}
