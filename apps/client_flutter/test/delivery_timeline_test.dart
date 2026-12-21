import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/notifications/delivery_timeline.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/push_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// R3/N2 local receipt ledger: durable offline queue, bounded batches, bounded
/// backoff, idempotent/rejected handling, restart resend and account isolation.
void main() {
  late HttpServer server;
  late HostConnection connection;
  late PushApi api;
  late Directory root;
  late PushDeliveryLedger ledger;
  late List<List<Map<String, Object?>>> batches;
  late (int, Object?) Function(int call, List<Map<String, Object?>> receipts)
  responder;

  Map<String, Object?> defaultResults(List<Map<String, Object?>> receipts) => {
    'results': [
      for (var i = 0; i < receipts.length; i++)
        {
          'index': i,
          'status': 'recorded',
          'deliveryId': receipts[i]['deliveryId'],
          'kind': receipts[i]['kind'],
          'state': 'received',
        },
    ],
  };

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'access-token',
    );
    api = PushApi(connection);
    root = await Directory.systemTemp.createTemp('push-ledger-');
    ledger = PushDeliveryLedger(root);
    batches = [];
    responder = (call, receipts) => (200, defaultResults(receipts));
    server.listen((request) async {
      final text = await utf8.decoder.bind(request).join();
      final body = jsonDecode(text) as Map<String, Object?>;
      final receipts = (body['receipts']! as List)
          .cast<Map<String, Object?>>();
      batches.add(receipts);
      final (status, payload) = responder(batches.length - 1, receipts);
      request.response.statusCode = status;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(payload));
      await request.response.close();
    });
  });

  tearDown(() async {
    await connection.close();
    await server.close(force: true);
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<bool> received(int seq, {String account = 'alice'}) => ledger
      .recordBusiness(
        accountId: account,
        kind: PushReceiptKind.received,
        intentKey: 'msg:$account:conv-1:$seq',
        revision: 0,
        conversationId: 'conv-1',
        messageId: 'm-$seq',
        seq: seq,
        occurredAt: DateTime.utc(2026, 12, 21, 0, 0, seq % 60),
      );

  Future<bool> displayed(int seq, {String account = 'alice', int revision = 0}) =>
      ledger.recordBusiness(
        accountId: account,
        kind: PushReceiptKind.displayed,
        intentKey: 'msg:$account:conv-1:$seq',
        revision: revision,
        conversationId: 'conv-1',
        messageId: 'm-$seq',
        seq: seq,
        occurredAt: DateTime.utc(2026, 12, 21, 0, 1, seq % 60),
      );

  Future<bool> hint(String ref, {String account = 'alice'}) => ledger.recordHint(
    accountId: account,
    deliveryId: ref,
    occurredAt: DateTime.utc(2026, 12, 21, 0, 2),
  );

  File queueFile() =>
      File('${root.path}${Platform.pathSeparator}${PushDeliveryLedger.fileName}');

  test('persists only neutral metadata and flushes in batches of at most 50', () async {
    await ledger.adoptAccount('alice');
    for (var seq = 1; seq <= 55; seq++) {
      expect(await received(seq), isTrue);
    }
    expect(await displayed(1), isTrue);
    expect(await hint('pd_12345678'), isTrue);
    expect(ledger.pendingCount, 57);

    // The durable file is neutral and holds only the documented keys.
    final raw = await queueFile().readAsString();
    final decoded = jsonDecode(raw) as Map<String, Object?>;
    expect(decoded.keys.toSet(), {'v', 'accountId', 'receipts'});
    expect(decoded['v'], 1);
    expect(decoded['accountId'], 'alice');
    final entries = decoded['receipts']! as List;
    expect(entries, hasLength(57));
    for (final entry in entries.cast<Map<String, Object?>>()) {
      expect(entry.keys.toSet(), {'fact', 'accountId', 'attempts'});
      final fact = entry['fact']! as Map<String, Object?>;
      expect(
        fact.keys.toSet().difference({
          'kind',
          'occurredAt',
          'deliveryId',
          'intentKey',
          'revision',
          'conversationId',
          'messageId',
          'seq',
        }),
        isEmpty,
      );
    }
    for (final forbidden in ['text', 'body', 'title', 'token', 'content']) {
      expect(raw.contains('"$forbidden"'), isFalse);
    }

    final outcome = await ledger.flush(api);
    expect(outcome.failed, isFalse);
    expect(outcome.recorded, 57);
    expect(outcome.remaining, 0);
    expect(batches.map((batch) => batch.length), [50, 7]);
    expect(ledger.pendingCount, 0);
    expect(await queueFile().exists(), isTrue);
    final after = jsonDecode(await queueFile().readAsString()) as Map;
    expect(after['receipts'], isEmpty);

    // The first batch carries both reference shapes, in insertion order.
    expect(batches.first[0]['kind'], 'received');
    expect(batches.first[0]['intentKey'], 'msg:alice:conv-1:1');
    expect(batches.first[0].containsKey('deliveryId'), isFalse);
    expect(batches.first[49]['seq'], 50);
    final last = batches.last;
    expect(last, hasLength(7));
    expect(last[0]['seq'], 51);
    expect(last[4]['seq'], 55);
    expect(last[5]['kind'], 'displayed');
    expect(last[6]['kind'], 'hint');
    expect(last[6]['deliveryId'], 'pd_12345678');
  });

  test('a second batch failure keeps the remainder and a later flush sends exactly once', () async {
    await ledger.adoptAccount('alice');
    for (var seq = 1; seq <= 55; seq++) {
      await received(seq);
    }
    responder = (call, receipts) {
      // First batch succeeds, the immediate retry is transiently unavailable,
      // the later forced retry after the host recovers succeeds.
      if (call == 1) return (503, {'error': 'unavailable'});
      return (200, defaultResults(receipts));
    };
    final failed = await ledger.flush(api, now: DateTime.utc(2026, 12, 21, 1));
    expect(failed.recorded, 50);
    expect(failed.failed, isTrue);
    expect(failed.remaining, 5);
    expect(failed.retryAt, DateTime.utc(2026, 12, 21, 1, 0, 30));
    expect(batches.map((batch) => batch.length), [50, 5]);
    expect(ledger.pendingCount, 5);

    // Before the backoff is due a non-forced flush sends nothing.
    final early = await ledger.flush(api, now: DateTime.utc(2026, 12, 21, 1, 0, 10));
    expect(early.failed, isFalse);
    expect(early.remaining, 5);
    expect(batches, hasLength(2));

    // A forced flush (new session / proven reconnect) retries immediately.
    final forced = await ledger.flush(api, force: true, now: DateTime.utc(2026, 12, 21, 1, 0, 10));
    expect(forced.recorded, 5);
    expect(forced.remaining, 0);
    expect(batches, hasLength(3));
    expect(batches.last.map((fact) => fact['seq']), [51, 52, 53, 54, 55]);
  });

  test('failed receipts back off exponentially with a bounded delay', () async {
    await ledger.adoptAccount('alice');
    await hint('pd_12345678');
    responder = (call, receipts) => (503, {'error': 'unavailable'});
    final now = DateTime.utc(2026, 12, 21, 2);
    PushReceiptFlushOutcome? last;
    for (var attempt = 1; attempt <= 10; attempt++) {
      last = await ledger.flush(api, force: true, now: now);
      expect(last.failed, isTrue);
      expect(last.remaining, 1);
      final delay = last.retryAt!.difference(now);
      expect(delay.inSeconds, pushRetryDelay(attempt).inSeconds);
      if (attempt >= 7) {
        expect(delay, pushRetryDelay(attempt));
      }
      expect(delay <= pushMaxRetryDelay, isTrue);
    }
    expect(batches, hasLength(10), reason: 'no extra retries beyond the forced rounds');
    expect(batches.every((batch) => batch.length == 1), isTrue);

    // The persisted attempt/next-retry bookkeeping survives a restart.
    final restored = PushDeliveryLedger(root);
    await restored.adoptAccount('alice');
    expect(restored.pendingCount, 1);
    final early = await restored.flush(api, now: now);
    expect(early.failed, isFalse);
    expect(batches, hasLength(10), reason: 'the persisted backoff is honoured');
  });

  test('recorded, duplicate and rejected results all settle; rejected is never retried', () async {
    await ledger.adoptAccount('alice');
    for (var seq = 1; seq <= 3; seq++) {
      await received(seq);
    }
    responder = (call, receipts) => (
      200,
      {
        'results': [
          {'index': 0, 'status': 'recorded', 'deliveryId': null, 'kind': 'received', 'state': 'received'},
          {'index': 1, 'status': 'duplicate', 'deliveryId': null, 'kind': 'received', 'state': 'received'},
          {'index': 2, 'status': 'rejected', 'deliveryId': null, 'kind': 'received', 'state': 'received'},
        ],
      },
    );
    final outcome = await ledger.flush(api);
    expect(outcome.recorded, 1);
    expect(outcome.duplicate, 1);
    expect(outcome.rejected, 1);
    expect(outcome.remaining, 0);
    expect(ledger.pendingCount, 0);
    await ledger.flush(api);
    expect(batches, hasLength(1));
  });

  test('an interrupted upload is retried and the host confirms it as a duplicate', () async {
    await ledger.adoptAccount('alice');
    await received(1);
    // The host applied the fact but the response is lost (500).
    responder = (call, receipts) => (500, {'error': 'unavailable'});
    final lost = await ledger.flush(api);
    expect(lost.failed, isTrue);
    expect(ledger.pendingCount, 1);
    // Retry: the host is idempotent and now answers duplicate.
    responder = (call, receipts) => (
      200,
      {
        'results': [
          {'index': 0, 'status': 'duplicate', 'deliveryId': null, 'kind': 'received', 'state': 'received'},
        ],
      },
    );
    final retried = await ledger.flush(api, force: true);
    expect(retried.duplicate, 1);
    expect(retried.remaining, 0);
    expect(batches, hasLength(2));
    expect(batches[0], batches[1], reason: 'the same fact is resent idempotently');
    expect(ledger.pendingCount, 0);
  });

  test('a malformed 200 response keeps facts for a retry; a 400 batch is dropped', () async {
    await ledger.adoptAccount('alice');
    await received(1);
    await received(2);

    // A 200 whose results do not cover the batch: keep and back off.
    responder = (call, receipts) => (200, {'results': []});
    final malformed = await ledger.flush(api, now: DateTime.utc(2026, 12, 21, 3));
    expect(malformed.failed, isTrue);
    expect(malformed.remaining, 2);
    expect(ledger.pendingCount, 2);

    // A whole-batch 400 is permanent for these locally validated facts.
    responder = (call, receipts) => (400, {'error': 'invalid_argument'});
    final bad = await ledger.flush(api, force: true);
    expect(bad.failed, isFalse);
    expect(bad.droppedMalformed, 2);
    expect(bad.remaining, 0);
    expect(ledger.pendingCount, 0);
    await ledger.flush(api, force: true);
    expect(batches, hasLength(2), reason: 'a dropped batch is not retried');
  });

  test('duplicate observations collapse to one pending fact; a higher displayed revision replaces an unsent one', () async {
    await ledger.adoptAccount('alice');
    expect(await received(1), isTrue);
    expect(await received(1), isFalse, reason: 'same received fact twice');
    expect(await displayed(1, revision: 0), isTrue);
    expect(await displayed(1, revision: 2), isTrue, reason: 'unsent displayed is upgraded');
    expect(await displayed(1, revision: 1), isFalse, reason: 'older revision never replaces');
    expect(await hint('pd_12345678'), isTrue);
    expect(await hint('pd_12345678'), isFalse);
    expect(ledger.pendingCount, 3);

    final facts = await ledger.flush(api).then((_) => batches.single.cast<Map<String, Object?>>());
    expect(facts.map((fact) => fact['kind']), ['received', 'displayed', 'hint']);
    expect(facts[1]['revision'], 2);
    expect(facts[2]['deliveryId'], 'pd_12345678');
  });

  test('the durable queue survives a restart and is cleared by adopt/clear for another account', () async {
    await ledger.adoptAccount('alice');
    expect(await received(1), isTrue);
    expect(await hint('pd_12345678'), isTrue);

    // Restart: same account reloads its pending facts and flushes them.
    final restored = PushDeliveryLedger(root);
    await restored.adoptAccount('alice');
    expect(restored.pendingCount, 2);
    final outcome = await restored.flush(PushApi(connection));
    expect(outcome.recorded, 2);
    expect(restored.pendingCount, 0);

    // Another account adopting the directory drops alice's file entirely.
    final other = PushDeliveryLedger(root);
    await other.adoptAccount('bob');
    expect(await queueFile().exists(), isFalse);
    await restored.adoptAccount('alice');
    expect(await received(1, account: 'alice'), isFalse);
    expect(restored.pendingCount, 0);
    expect(
      await restored.recordHint(accountId: 'alice', deliveryId: 'pd_12345678', occurredAt: DateTime.utc(2026)),
      isTrue,
    );
    expect(restored.pendingCount, 1);

    // Clear (logout/switch) drops memory and the durable file immediately.
    await restored.clear();
    expect(restored.pendingCount, 0);
    expect(restored.accountId, isNull);
    expect(await queueFile().exists(), isFalse);
    expect(
      await restored.recordHint(accountId: 'alice', deliveryId: 'pd_12345678', occurredAt: DateTime.utc(2026)),
      isFalse,
    );
    // A file left by another account is never adopted.
    await queueFile().writeAsString(jsonEncode({
      'v': 1,
      'accountId': 'mallory',
      'receipts': [
        {
          'fact': {
            'kind': 'hint',
            'occurredAt': '2026-12-21T00:00:00.000Z',
            'deliveryId': 'pd_12345678',
          },
          'accountId': 'mallory',
          'attempts': 0,
        },
      ],
    }));
    await other.adoptAccount('alice');
    expect(other.pendingCount, 0);
    expect(await queueFile().exists(), isFalse);

    // A corrupt file is discarded rather than guessed at.
    await queueFile().writeAsString('{not json');
    await other.adoptAccount('alice');
    expect(other.pendingCount, 0);
    expect(await queueFile().exists(), isFalse);
  });

  test('account mismatch drops receipts instead of queueing them', () async {
    await ledger.adoptAccount('alice');
    expect(await received(1, account: 'bob'), isFalse);
    expect(await displayed(1, account: 'bob'), isFalse);
    expect(await hint('pd_12345678', account: 'bob'), isFalse);
    expect(ledger.pendingCount, 0);

    await ledger.adoptAccount('bob');
    expect(await received(1, account: 'bob'), isTrue);
    expect(ledger.pendingCount, 1);
    // A stale alice fact arriving after the switch is refused.
    expect(await received(2, account: 'alice'), isFalse);
    expect(ledger.pendingCount, 1);
  });
}
