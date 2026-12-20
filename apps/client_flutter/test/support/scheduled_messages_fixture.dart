import 'dart:convert';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'chat_pins_fixture.dart';
export 'chat_pins_fixture.dart' show pinsChat, otherChat, peerText;

const schedulePath = '/api/v1/conversations/$pinsChat/scheduled-messages';
const scheduleDirect = 'fixture-direct-chat';
const scheduleDraft = '保留这段聊天草稿';
const scheduleText = '带一件备用雨衣。';
const scheduleDate = '2090-06-15';
const scheduleTime = '09:32';
const scheduleId = 'scheduled-fixture-1';
final scheduledInstant = DateTime(2090, 6, 15, 9, 32).toUtc();

/// This replaces only the loopback host's scheduling routes. The application,
/// authenticated session, group selection, draft and HTTP adapter are real.
///
/// R3/M3: the loopback host now implements the paged `status`/`cursor`/`limit`
/// read contract (the same shape the real host serves), while [legacyHost]
/// reproduces the old host that rejects any query except `scheduledId` and
/// returns the newest 50 rows without a cursor.
class ScheduledMessagesFixture {
  ScheduledMessagesFixture._(this.chat);
  final ChatPinsFixture chat;
  final rows = <String, Map<String, Object?>>{};
  final calls = <(String method, String uri, String body)>[];
  bool refuseList = false;
  bool loseCreateReceipt = false;
  bool loseCancelReceipt = false;
  bool cancelApplies = true;
  bool hideKnown = false;

  /// Old host: rejects `status`/`cursor`/`limit`/`timeZoneId` with 400 and
  /// lists the newest 50 rows by insertion order without a cursor.
  bool legacyHost = false;

  /// Rows whose due delivery wins before a racing cancel: DELETE observes a
  /// non-pending row (host 400 `invalid_argument`) and the known-ID read
  /// returns `delivered`.
  final deliverFirstIds = <String>{};

  /// Malformed continuation knobs (R3/M3): a repeated cursor or a page that
  /// repeats an already returned row.
  bool repeatCursor = false;
  bool duplicateNextPage = false;

  Future<void> Function()? beforeResponse;
  bool get hasMutations => calls.any((entry) => entry.$1 != 'GET');

  static Future<ScheduledMessagesFixture> create() async {
    final chat = await ChatPinsFixture.create();
    final fixture = ScheduledMessagesFixture._(chat);
    final original = chat.host.serve!;
    chat.host.serve = (request) async {
      final path = request.uri.path;
      if (path == schedulePath || path.startsWith('$schedulePath/')) {
        await fixture._serve(request);
      } else if (path == '/api/v1/direct-conversations') {
        await request.drain<void>();
        await chat.host.reply(request, {
          'conversations': [
            {
              'id': scheduleDirect,
              'peerAccountId': 'bob',
              'peerDisplayName': '示例联系人',
            },
          ],
        });
      } else if (path == '/api/v1/conversations/$scheduleDirect/sync') {
        await request.drain<void>();
        await chat.host.reply(request, {'messages': [], 'hasMore': false});
      } else {
        await original(request);
      }
    };
    return fixture;
  }

  Future<ClientRuntime> open() => chat.openRuntime();
  Future<void> cleanup() async {
    try {
      await chat.cleanup();
    } on PathAccessException {
      // The host server is already closed. A pending account-snapshot write can
      // briefly retain the OS temp directory; it is unrelated to the app checks.
    }
  }

  void seed(String id, String status, {DateTime? at}) {
    final instant = at ?? scheduledInstant;
    rows[id] = {
      'id': id,
      'conversationId': pinsChat,
      'deliverAt': instant.toUtc().toIso8601String(),
      'status': status,
    };
  }

  static int _atUs(Map<String, Object?> row) =>
      DateTime.parse(row['deliverAt']! as String).microsecondsSinceEpoch;

  static String _cursor(String status, Map<String, Object?> row) =>
      base64Url.encode(
        utf8.encode(
          jsonEncode({'v': 1, 's': status, 'u': _atUs(row), 'i': row['id']}),
        ),
      );

  static ({int us, String id, String status})? _decodeCursor(String raw) {
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(raw))),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['v'] != 1 ||
          decoded['s'] is! String ||
          decoded['u'] is! int ||
          decoded['i'] is! String) {
        return null;
      }
      return (
        us: decoded['u'] as int,
        id: decoded['i'] as String,
        status: decoded['s'] as String,
      );
    } on Object {
      return null;
    }
  }

  Future<void> _serve(HttpRequest req) async {
    final raw = await utf8.decoder.bind(req).join();
    final uri = req.uri;
    calls.add((req.method, uri.toString(), raw));
    switch (req.method) {
      case 'GET':
        await beforeResponse?.call();
        final q = uri.queryParameters;
        const allowed = {
          'scheduledId',
          'status',
          'limit',
          'cursor',
          'timeZoneId',
        };
        final id = q['scheduledId'];
        final status = q['status'];
        final cursor = q['cursor'];
        final limitRaw = q['limit'];
        final badQuery =
            q.keys.any((key) => !allowed.contains(key)) ||
            (legacyHost && q.keys.any((key) => key != 'scheduledId')) ||
            (cursor != null && status == null) ||
            (id != null &&
                (status != null || cursor != null || limitRaw != null));
        if (badQuery) {
          await chat.host.reply(req, {
            'error': 'invalid_argument',
          }, status: 400);
          return;
        }
        if (refuseList ||
            (id != null && (hideKnown || !rows.containsKey(id)))) {
          await chat.host.reply(req, {'error': 'not_found'}, status: 404);
          return;
        }
        if (id != null) {
          await chat.host.reply(req, {
            'scheduledMessages': [rows[id]!],
            'hasMore': false,
          });
          return;
        }
        if (status != null) {
          if (!const {
            'pending',
            'delivered',
            'cancelled',
            'expired',
          }.contains(status)) {
            await chat.host.reply(req, {
              'error': 'invalid_argument',
            }, status: 400);
            return;
          }
          final limit = limitRaw == null ? 50 : int.tryParse(limitRaw);
          if (limit == null || limit < 1 || limit > 100) {
            await chat.host.reply(req, {
              'error': 'invalid_argument',
            }, status: 400);
            return;
          }
          var afterUs = -1;
          var afterId = '';
          var hasCursor = false;
          if (cursor != null) {
            final decoded = _decodeCursor(cursor);
            if (decoded == null || decoded.status != status) {
              await chat.host.reply(req, {
                'error': 'invalid_argument',
              }, status: 400);
              return;
            }
            afterUs = decoded.us;
            afterId = decoded.id;
            hasCursor = true;
          }
          final matching =
              rows.values
                  .where((row) => row['status'] == status)
                  .where(
                    (row) =>
                        !hasCursor ||
                        _atUs(row) > afterUs ||
                        (_atUs(row) == afterUs &&
                            (row['id']! as String).compareTo(afterId) > 0),
                  )
                  .toList()
                ..sort((a, b) {
                  final byTime = _atUs(a).compareTo(_atUs(b));
                  return byTime != 0
                      ? byTime
                      : (a['id']! as String).compareTo(b['id']! as String);
                });
          final page = matching.take(limit).toList();
          final hasMore = matching.length > page.length;
          if (duplicateNextPage && hasCursor && page.isNotEmpty) {
            // Inject an already returned row to exercise the UI dedupe guard.
            final previous = rows['m3-pending-00'];
            if (previous != null) page[0] = previous;
          }
          await chat.host.reply(req, {
            'scheduledMessages': page,
            'hasMore': hasMore,
            if (hasMore)
              'nextCursor': repeatCursor && hasCursor
                  ? cursor
                  : _cursor(status, page.last),
          });
          return;
        }
        // Legacy list: new host returns pending first (due, id), then terminal
        // rows newest-first; the old host only returns newest-first by rowid.
        final all = rows.values.toList();
        final List<Map<String, Object?>> merged;
        if (legacyHost) {
          merged = all.reversed.toList();
        } else {
          final pending =
              all.where((row) => row['status'] == 'pending').toList()
                ..sort((a, b) {
                  final byTime = _atUs(a).compareTo(_atUs(b));
                  return byTime != 0
                      ? byTime
                      : (a['id']! as String).compareTo(b['id']! as String);
                });
          final rest = all
              .where((row) => row['status'] != 'pending')
              .toList()
              .reversed;
          merged = [...pending, ...rest];
        }
        await chat.host.reply(req, {
          'scheduledMessages': merged.take(50).toList(),
          'hasMore': merged.length > 50,
        });
      case 'POST':
        final body = jsonDecode(raw) as Map<String, Object?>;
        expect(body.keys, unorderedEquals(['kind', 'body', 'deliverAt']));
        expect(body['kind'], 'text');
        final text = body['body'] as Map<String, Object?>;
        expect(text.keys, ['text']);
        expect(text['text'], isA<String>());
        final id = 'scheduled-fixture-${rows.length + 1}';
        rows[id] = {
          'id': id,
          'conversationId': pinsChat,
          'deliverAt': body['deliverAt'],
          'status': 'pending',
        };
        await beforeResponse?.call();
        if (loseCreateReceipt) {
          await chat.host.reply(req, {
            'error': 'synthetic ambiguous result',
          }, status: 500);
        } else {
          await chat.host.reply(req, rows[id]!);
        }
      case 'DELETE':
        final id = uri.pathSegments.last;
        final row = rows[id];
        expect(raw, isEmpty);
        if (deliverFirstIds.remove(id) && row != null) {
          row['status'] = 'delivered';
        }
        if (row?['status'] != 'pending') {
          await chat.host.reply(req, {
            'error': 'invalid_argument',
          }, status: 400);
          return;
        }
        if (cancelApplies) row!['status'] = 'cancelled';
        await beforeResponse?.call();
        if (loseCancelReceipt) {
          await chat.host.reply(req, {
            'error': 'synthetic ambiguous result',
          }, status: 500);
        } else {
          await chat.host.reply(req, {'cancelled': true});
        }
      default:
        await chat.host.reply(req, {'error': 'not_found'}, status: 404);
    }
  }
}

Finder scheduleKey(String key) => find.byKey(Key(key));

Future<void> showScheduleChat(
  WidgetTester t,
  ClientRuntime runtime, {
  Key? boundary,
}) async {
  await t.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: WhaleChatApp(model: runtime),
    ),
  );
  await t.pumpAndSettle();
  await t.tap(scheduleKey(pinsChat));
  await t.pumpAndSettle();
  expect(find.text(peerText), findsOneWidget);
  await t.enterText(scheduleKey('composer'), scheduleDraft);
  await t.pumpAndSettle();
  // Let the draft checkpoint finish its real file IO before teardown.
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 200)),
  );
}

/// Scrolls the schedule ListView until [target] is built and visible. Rows in
/// long lists are lazily built, so `find.byKey` alone cannot see the 51st row.
Future<void> revealSchedule(WidgetTester t, Finder target) async {
  if (target.evaluate().isEmpty) {
    final list = find.descendant(
      of: scheduleKey('schedule-list'),
      matching: find.byType(Scrollable),
    );
    if (list.evaluate().isNotEmpty) {
      try {
        await t.scrollUntilVisible(
          target,
          280,
          scrollable: list,
          maxScrolls: 40,
        );
      } on StateError {
        await t.scrollUntilVisible(
          target,
          -280,
          scrollable: list,
          maxScrolls: 80,
        );
      }
      await t.pumpAndSettle();
    }
  }
  if (target.evaluate().isNotEmpty) {
    await t.ensureVisible(target);
    await t.pump();
  }
}

Future<void> tapSchedule(WidgetTester t, String key) async {
  final found = scheduleKey(key);
  await revealSchedule(t, found);
  expect(found, findsOneWidget);
  await t.ensureVisible(found);
  await t.pump();
  expect(found.hitTestable(), findsOneWidget);
  await t.tap(found);
  await t.pumpAndSettle();
}

/// A narrow chat header collapses the schedule entry into the 更多 menu. Open
/// that menu when the entry is not directly hittable.
Future<void> revealHeaderAction(WidgetTester t, String key) async {
  final target = scheduleKey(key);
  if (target.hitTestable().evaluate().isNotEmpty) return;
  final more = scheduleKey('chat-more-actions');
  if (more.evaluate().isEmpty) return;
  expect(more.hitTestable(), findsOneWidget);
  await t.tap(more);
  await t.pumpAndSettle();
}

Future<void> tapScheduleAndWait(
  WidgetTester t,
  String action,
  String result,
) async {
  final target = scheduleKey(action);
  if (action == 'open-scheduled-messages') {
    await revealHeaderAction(t, action);
  }
  await revealSchedule(t, target);
  await t.ensureVisible(target);
  await t.pump();
  expect(target.hitTestable(), findsOneWidget);
  await t.runAsync(() async {
    await t.tap(target);
    await t.pump();
    final clock = Stopwatch()..start();
    var sawBusy = false;
    while (clock.elapsed < const Duration(seconds: 8)) {
      final busy = scheduleKey('schedule-loading').evaluate().isNotEmpty;
      if (busy) sawBusy = true;
      if (sawBusy && !busy && scheduleKey(result).evaluate().isNotEmpty) break;
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    expect(scheduleKey(result), findsOneWidget);
    expect(scheduleKey('schedule-loading'), findsNothing);
  });
  await t.pump(const Duration(milliseconds: 100));
}

/// Taps 加载更多 and waits for the fixed busy indicator to finish, without
/// requiring the newly appended row to be on screen yet.
Future<void> tapLoadMoreAndWait(WidgetTester t) async {
  final target = scheduleKey('schedule-load-more');
  await revealSchedule(t, target);
  expect(target.hitTestable(), findsOneWidget);
  await t.runAsync(() async {
    await t.tap(target);
    await t.pump();
    final clock = Stopwatch()..start();
    var sawBusy = false;
    while (clock.elapsed < const Duration(seconds: 8)) {
      final busy = scheduleKey('schedule-loading').evaluate().isNotEmpty;
      if (busy) sawBusy = true;
      if (sawBusy && !busy) break;
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    expect(sawBusy, isTrue);
    expect(scheduleKey('schedule-loading'), findsNothing);
  });
  await t.pump(const Duration(milliseconds: 100));
}

Future<void> enterScheduleFields(
  WidgetTester t, {
  String date = scheduleDate,
  String time = scheduleTime,
}) async {
  for (final (key, value) in [
    ('schedule-text', scheduleText),
    ('schedule-date', date),
    ('schedule-time', time),
  ]) {
    final field = scheduleKey(key);
    await t.ensureVisible(field);
    await t.enterText(field, value);
    await t.pump();
  }
}
