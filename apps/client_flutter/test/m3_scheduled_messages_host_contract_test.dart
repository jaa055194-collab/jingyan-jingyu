import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'm3_scheduled_messages_host.dart';

/// R3/M3：假宿主自身的契约自检（独立 oracle）。
///
/// AFTER 的截图与验收都建立在这套假宿主上，所以先单独验证它与
/// `main@87142df4` 宿主契约一致：`status`/`limit`/`cursor`/`nextCursor`、单 ID、
/// 旧宿主 400 回退、取消的 400/409/500/空回执，以及同微秒并列的稳定排序。
/// 这里不经过客户端 UI，只打真实回环 HTTP。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late M3ScheduledHost host;

  Future<(int, Map<String, Object?>)> get(String query) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse('${host.chat.host.origin}$m3SchedulePath$query');
      final response = await (await client.getUrl(uri)).close();
      final text = await utf8.decoder.bind(response).join();
      return (
        response.statusCode,
        text.isEmpty
            ? const <String, Object?>{}
            : jsonDecode(text) as Map<String, Object?>,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<(int, Map<String, Object?>)> delete(String id) async {
    final client = HttpClient();
    try {
      final uri = Uri.parse('${host.chat.host.origin}$m3SchedulePath/$id');
      final response = await (await client.deleteUrl(uri)).close();
      final text = await utf8.decoder.bind(response).join();
      return (
        response.statusCode,
        text.isEmpty
            ? const <String, Object?>{}
            : jsonDecode(text) as Map<String, Object?>,
      );
    } finally {
      client.close(force: true);
    }
  }

  List<String> idsOf(Map<String, Object?> body) => [
    for (final row in body['scheduledMessages'] as List)
      (row as Map<String, Object?>)['id'] as String,
  ];

  tearDown(() async => host.cleanup());

  group('modern host', () {
    setUp(() async {
      host = await M3ScheduledHost.create();
      m3SeedMixedHistory(host.rows);
    });

    test(
      'pending page 1 is the earliest 50 and page 2 holds the 51st',
      () async {
        final (status, page1) = await get('?status=pending&limit=50');
        expect(status, 200);
        expect(idsOf(page1), [for (var i = 0; i < 50; i++) m3PendingId(i)]);
        expect(page1['hasMore'], isTrue);
        final cursor = page1['nextCursor'] as String;
        expect(cursor, isNotEmpty);

        final (status2, page2) = await get(
          '?status=pending&limit=50&cursor=${Uri.encodeQueryComponent(cursor)}',
        );
        expect(status2, 200);
        expect(idsOf(page2), [m3FarFutureId]);
        expect(page2['hasMore'], isFalse);
        expect(page2.containsKey('nextCursor'), isFalse);
      },
    );

    test('the legacy unfiltered view truncates the far-future 51st', () async {
      final (status, page) = await get('');
      expect(status, 200);
      expect(idsOf(page), hasLength(50));
      expect(idsOf(page), isNot(contains(m3FarFutureId)));
      expect(page['hasMore'], isTrue);
      // 新宿主的无 status 视图：待发送按到期升序在前。
      expect(idsOf(page).take(3), [
        m3PendingId(0),
        m3PendingId(1),
        m3PendingId(2),
      ]);
    });

    test(
      'terminal filters return their own 25 rows without pending rows',
      () async {
        final (deliveredStatus, delivered) = await get(
          '?status=delivered&limit=50',
        );
        expect(deliveredStatus, 200);
        expect(idsOf(delivered), [
          for (var i = 0; i < 25; i++) m3DeliveredId(i),
        ]);
        expect(delivered['hasMore'], isFalse);

        final (cancelledStatus, cancelled) = await get(
          '?status=cancelled&limit=50',
        );
        expect(cancelledStatus, 200);
        expect(idsOf(cancelled), [
          for (var i = 0; i < 25; i++) m3CancelledId(i),
        ]);
        expect(cancelled['hasMore'], isFalse);
      },
    );

    test('a cursor is bound to its status and rejected otherwise', () async {
      final (_, page1) = await get('?status=pending&limit=50');
      final cursor = page1['nextCursor'] as String;
      final (status, body) = await get(
        '?status=delivered&limit=50&cursor=${Uri.encodeQueryComponent(cursor)}',
      );
      expect(status, 400);
      expect(body['error'], 'invalid_argument');
    });

    test('query validation mirrors the host route', () async {
      expect((await get('?status=pending&scheduledId=$m3FarFutureId')).$1, 400);
      expect((await get('?cursor=abc')).$1, 400);
      expect((await get('?status=pending&limit=0')).$1, 400);
      expect((await get('?status=pending&limit=101')).$1, 400);
      expect((await get('?status=pending&limit=x')).$1, 400);
      expect((await get('?status=unknown')).$1, 400);
      expect((await get('?status=pending&cursor=not-a-cursor')).$1, 400);
      expect((await get('?nope=1')).$1, 400);
    });

    test('single-ID read returns exactly that row', () async {
      final (status, body) = await get('?scheduledId=$m3FarFutureId');
      expect(status, 200);
      expect(idsOf(body), [m3FarFutureId]);
      expect(body['hasMore'], isFalse);
      host.hideKnown = true;
      expect((await get('?scheduledId=$m3FarFutureId')).$1, 404);
    });

    test('walking cursors with limit=1 visits every pending row once', () async {
      final seen = <String>[];
      String? cursor;
      for (var guard = 0; guard < 60; guard++) {
        final query = cursor == null
            ? '?status=pending&limit=1'
            : '?status=pending&limit=1&cursor=${Uri.encodeQueryComponent(cursor)}';
        final (status, body) = await get(query);
        expect(status, 200);
        seen.addAll(idsOf(body));
        if (body['hasMore'] == false) break;
        cursor = body['nextCursor'] as String;
      }
      expect(seen, hasLength(51));
      expect(seen.toSet(), hasLength(51));
      expect(seen.first, m3PendingId(0));
      expect(seen.last, m3FarFutureId);
    });

    test('cancel modes keep the host contract', () async {
      final applied = await delete(m3FarFutureId);
      expect(applied.$1, 200);
      expect(applied.$2['cancelled'], isTrue);
      expect(host.rows[m3FarFutureId]!['status'], 'cancelled');
      // 第二次取消：宿主回 400 not pending。
      final again = await delete(m3FarFutureId);
      expect(again.$1, 400);
      expect(again.$2['error'], 'invalid_argument');

      host.cancelMode = M3CancelMode.notPending;
      final refused = await delete(m3PendingId(0));
      expect(refused.$1, 400);
      expect(host.rows[m3PendingId(0)]!['status'], 'pending');

      host.cancelMode = M3CancelMode.conflict;
      expect((await delete(m3PendingId(1))).$1, 409);
      expect(host.rows[m3PendingId(1)]!['status'], 'pending');

      host.cancelMode = M3CancelMode.unknownReceipt;
      final unknown = await delete(m3PendingId(2));
      expect(unknown.$1, 500);
      // 取消已生效但回执异常：行状态已是 cancelled，客户端只能按 ID 回读。
      expect(host.rows[m3PendingId(2)]!['status'], 'cancelled');

      host.cancelMode = M3CancelMode.emptyReceipt;
      final empty = await delete(m3PendingId(3));
      expect(empty.$1, 200);
      expect(empty.$2, isEmpty);
      expect(host.rows[m3PendingId(3)]!['status'], 'cancelled');

      expect((await delete('m3-missing')).$1, 404);
    });

    test('a hung cancel answers only after the test releases it', () async {
      host.cancelMode = M3CancelMode.hang;
      final pending = delete(m3PendingId(4));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(host.rows[m3PendingId(4)]!['status'], 'pending');
      host.releaseHang();
      final result = await pending;
      expect(result.$1, 200);
      expect(host.rows[m3PendingId(4)]!['status'], 'cancelled');
    });
  });

  group('same-instant ordering', () {
    setUp(() async {
      host = await M3ScheduledHost.create();
      m3SeedSameInstant(host.rows);
    });

    test('equal deliverAt rows page by id without loss or repeats', () async {
      final (status, first) = await get('?status=pending&limit=1');
      expect(status, 200);
      expect(idsOf(first), ['m3-same-a']);
      final cursor = first['nextCursor'] as String;
      final (status2, second) = await get(
        '?status=pending&limit=1&cursor=${Uri.encodeQueryComponent(cursor)}',
      );
      expect(status2, 200);
      expect(idsOf(second), ['m3-same-b']);
      final (status3, third) = await get(
        '?status=pending&limit=1&cursor=${Uri.encodeQueryComponent(second['nextCursor'] as String)}',
      );
      expect(status3, 200);
      expect(idsOf(third), ['m3-same-c']);
      expect(third['hasMore'], isFalse);
    });
  });

  group('old host', () {
    setUp(() async {
      host = await M3ScheduledHost.create(mode: M3HostMode.legacy);
      m3SeedMixedHistory(host.rows);
    });

    test(
      'any query other than scheduledId is rejected with 400 bad query',
      () async {
        for (final query in [
          '?status=pending',
          '?status=pending&limit=50',
          '?limit=50',
          '?cursor=abc',
          '?timeZoneId=Asia%2FShanghai',
        ]) {
          final (status, body) = await get(query);
          expect(status, 400, reason: query);
          expect(body['message'], 'bad query', reason: query);
        }
      },
    );

    test('the unfiltered list is the newest 50 by insertion order', () async {
      final (status, page) = await get('');
      expect(status, 200);
      expect(idsOf(page), hasLength(50));
      expect(idsOf(page).first, m3DeliveredId(0));
      expect(idsOf(page)[1], m3PendingId(49));
      expect(idsOf(page), isNot(contains(m3FarFutureId)));
      expect(page['hasMore'], isTrue);
      expect(page.containsKey('nextCursor'), isFalse);
    });

    test('single-ID reads still work on an old host', () async {
      final (status, body) = await get('?scheduledId=$m3FarFutureId');
      expect(status, 200);
      expect(idsOf(body), [m3FarFutureId]);
    });
  });
}
