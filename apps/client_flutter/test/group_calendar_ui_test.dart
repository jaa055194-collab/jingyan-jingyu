import 'package:client_flutter/features/group_tools/group_calendar_screen.dart';
import 'package:client_flutter/net/group_calendar_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

GroupCalendarEvent event({
  String id = 'event-1',
  String creatorId = 'alice',
  String title = '周会',
  String? note = '讨论阶段六',
  DateTime? startsAt,
  DateTime? endsAt,
  int utcOffsetMinutes = 0,
  String? sourceCommitmentId,
}) {
  final start = (startsAt ?? DateTime(2026, 11, 30, 14)).toUtc();
  return GroupCalendarEvent(
    id: id,
    conversationId: 'group-1',
    creatorId: creatorId,
    title: title,
    note: note,
    startsAt: start,
    endsAt: (endsAt ?? start.add(const Duration(hours: 1))).toUtc(),
    utcOffsetMinutes: utcOffsetMinutes,
    sourceCommitmentId: sourceCommitmentId,
    createdAt: DateTime.utc(2026, 11, 29),
  );
}

Future<void> pumpCalendar(
  WidgetTester tester, {
  GroupCalendarLoader? loadEvents,
  GroupCalendarCreator? createEvent,
  GroupCalendarDeleter? deleteEvent,
  GroupCommitmentLoader? loadCommitments,
  String? myAccountId = 'alice',
  bool canModerate = false,
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: GroupCalendarScreen(
        key: UniqueKey(),
        conversationId: 'group-1',
        myAccountId: myAccountId,
        canModerate: canModerate,
        loadEvents: loadEvents,
        createEvent: createEvent,
        deleteEvent: deleteEvent,
        loadCommitments: loadCommitments,
        sessionContext: sessionContext,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// Bounded settle: fails fast (with a stack trace) instead of hanging for the
/// 10-minute default when a surface never settles.
Future<void> settleBounded(WidgetTester tester) => tester.pumpAndSettle(
  const Duration(milliseconds: 100),
  EnginePhase.sendSemanticsUpdate,
  const Duration(seconds: 30),
);

void main() {
  testWidgets('without a host loader the surface is an honest unbound state', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: GroupCalendarScreen(conversationId: 'group-1')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('calendar-create')), findsNothing);
  });

  testWidgets('empty calendar is reported honestly', (tester) async {
    await pumpCalendar(tester, loadEvents: ({required DateTime from, required DateTime to}) async => const []);
    expect(find.byKey(const Key('calendar-empty')), findsOneWidget);
    expect(find.textContaining('还没有群日历事件'), findsOneWidget);
  });

  testWidgets('events are grouped by local month with a bounded summary', (
    tester,
  ) async {
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => [
        event(id: 'event-1', startsAt: DateTime(2026, 11, 30, 14)),
        event(id: 'event-2', startsAt: DateTime(2026, 12, 1, 9)),
      ],
    );
    expect(find.byKey(const Key('calendar-list')), findsOneWidget);
    expect(find.byKey(const Key('calendar-summary')), findsOneWidget);
    expect(find.textContaining('近 90 天 · 共 2 个事件'), findsOneWidget);
    expect(find.byKey(const Key('calendar-month-2026年11月')), findsOneWidget);
    expect(find.byKey(const Key('calendar-month-2026年12月')), findsOneWidget);
    expect(find.byKey(const Key('calendar-event-event-1')), findsOneWidget);
    expect(find.byKey(const Key('calendar-event-event-2')), findsOneWidget);
    expect(find.text('周会'), findsNWidgets(2));
    expect(find.text('14:00'), findsOneWidget);
  });

  testWidgets('loads the default ±90 day UTC window', (tester) async {
    DateTime? capturedFrom;
    DateTime? capturedTo;
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async {
        capturedFrom = from;
        capturedTo = to;
        return const [];
      },
    );
    expect(capturedFrom, isNotNull);
    expect(capturedTo, isNotNull);
    expect(capturedTo!.difference(capturedFrom!).inDays, 181);
  });

  testWidgets('create posts a host draft and appends the confirmed event', (
    tester,
  ) async {
    final drafts = <GroupCalendarDraft>[];
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      createEvent: (draft) async {
        drafts.add(draft);
        return event(id: 'event-9', title: draft.title, note: draft.note);
      },
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('calendar-title')), '  周会  ');
    await tester.enterText(find.byKey(const Key('calendar-note')), '  讨论阶段六  ');
    await tester.tap(find.byKey(const Key('calendar-submit')));
    await tester.pumpAndSettle();
    expect(drafts, hasLength(1));
    expect(drafts.single.title, '周会');
    expect(drafts.single.note, '讨论阶段六');
    expect(drafts.single.sourceCommitmentId, isNull);
    expect(drafts.single.utcOffsetMinutes, DateTime.now().timeZoneOffset.inMinutes);
    expect(find.byKey(const Key('calendar-event-event-9')), findsOneWidget);
    expect(find.text('事件已创建'), findsOneWidget);
  });

  testWidgets('create requires a title and keeps the dialog open', (
    tester,
  ) async {
    var creates = 0;
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      createEvent: (draft) async {
        creates++;
        return event();
      },
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('calendar-submit')));
    await tester.pumpAndSettle();
    expect(find.text('请填写事件标题。'), findsOneWidget);
    expect(creates, 0);
    expect(find.byKey(const Key('calendar-title')), findsOneWidget);
  });

  testWidgets('host refusal keeps the dialog with the input retained', (
    tester,
  ) async {
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      createEvent: (draft) async => throw const HostRequestException(
        Failure(FailureCode.invalidArgument, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('calendar-title')), '周会');
    await tester.tap(find.byKey(const Key('calendar-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-create-error')), findsOneWidget);
    expect(find.text('参数无效，请检查输入。'), findsOneWidget);
    expect(
      (tester.widget<TextField>(find.byKey(const Key('calendar-title')))).controller?.text,
      '周会',
    );
  });

  testWidgets('imports a confirmed commitment into the create draft', (
    tester,
  ) async {
    final drafts = <GroupCalendarDraft>[];
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      loadCommitments: () async => [
        GroupCommitmentCandidate(
          id: 'commitment-1',
          title: '和 AI 的周会',
          note: '线上',
          startsAt: DateTime(2026, 12, 2, 10),
          endsAt: DateTime(2026, 12, 2, 11),
          utcOffsetMinutes: 480,
        ),
      ],
      createEvent: (draft) async {
        drafts.add(draft);
        return event(id: 'event-9', title: draft.title);
      },
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await settleBounded(tester);
    await tester.ensureVisible(
      find.byKey(const Key('calendar-import-commitment')),
    );
    await tester.tap(find.byKey(const Key('calendar-import-commitment')));
    await settleBounded(tester);
    expect(find.byKey(const Key('calendar-commitment-commitment-1')), findsOneWidget);
    await tester.tap(find.byKey(const Key('calendar-commitment-commitment-1')));
    await settleBounded(tester);
    expect(find.byKey(const Key('calendar-import-source')), findsOneWidget);
    expect(
      (tester.widget<TextField>(find.byKey(const Key('calendar-title')))).controller?.text,
      '和 AI 的周会',
    );
    await tester.tap(find.byKey(const Key('calendar-submit')));
    await settleBounded(tester);
    expect(drafts.single.sourceCommitmentId, 'commitment-1');
    expect(drafts.single.utcOffsetMinutes, 480);
  });

  testWidgets('import reports an empty commitment list honestly', (
    tester,
  ) async {
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      loadCommitments: () async => const [],
      createEvent: (draft) async => event(),
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('calendar-import-commitment')),
    );
    await tester.tap(find.byKey(const Key('calendar-import-commitment')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-import-empty')), findsOneWidget);
    expect(find.textContaining('没有可导入的已确认约定'), findsOneWidget);
  });

  testWidgets('import failure offers an explicit retry', (tester) async {
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => const [],
      loadCommitments: () async => throw const HostRequestException(
        Failure(FailureCode.unavailable, 'upstream-secret'),
      ),
      createEvent: (draft) async => event(),
    );
    await tester.tap(find.byKey(const Key('calendar-create')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.byKey(const Key('calendar-import-commitment')),
    );
    await tester.tap(find.byKey(const Key('calendar-import-commitment')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-import-error')), findsOneWidget);
    expect(find.byKey(const Key('calendar-import-retry')), findsOneWidget);
  });

  testWidgets('delete shows only for the creator and removes after host ack', (
    tester,
  ) async {
    final deleted = <String>[];
    var current = [
      event(id: 'event-1', creatorId: 'alice'),
      event(id: 'event-2', creatorId: 'bob'),
    ];
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => current,
      deleteEvent: (id) async {
        deleted.add(id);
        current = current.where((row) => row.id != id).toList();
      },
    );
    expect(find.byKey(const Key('calendar-delete-event-1')), findsOneWidget);
    expect(find.byKey(const Key('calendar-delete-event-2')), findsNothing);
    await tester.tap(find.byKey(const Key('calendar-delete-event-1')));
    await tester.pumpAndSettle();
    expect(find.text('删除这个事件？'), findsOneWidget);
    await tester.tap(find.byKey(const Key('calendar-delete-confirm')));
    await tester.pumpAndSettle();
    expect(deleted, ['event-1']);
    expect(find.byKey(const Key('calendar-event-event-1')), findsNothing);
    expect(find.text('事件已删除'), findsOneWidget);
  });

  testWidgets('group owner may delete any event', (tester) async {
    await pumpCalendar(
      tester,
      canModerate: true,
      loadEvents: ({required DateTime from, required DateTime to}) async =>
          [event(id: 'event-2', creatorId: 'bob')],
      deleteEvent: (_) async {},
    );
    expect(find.byKey(const Key('calendar-delete-event-2')), findsOneWidget);
  });

  testWidgets('delete refusal keeps the event', (tester) async {
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => [event()],
      deleteEvent: (_) async => throw const HostRequestException(
        Failure(FailureCode.forbidden, 'upstream-secret'),
      ),
    );
    await tester.tap(find.byKey(const Key('calendar-delete-event-1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('calendar-delete-confirm')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-event-event-1')), findsOneWidget);
    expect(find.text('宿主拒绝了该操作（无权执行）。'), findsOneWidget);
  });

  testWidgets('denied, offline and malformed reads stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key) async {
      await pumpCalendar(
        tester,
        loadEvents: ({required DateTime from, required DateTime to}) async => throw HostRequestException(
          Failure(code, 'upstream-secret'),
        ),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.byKey(const Key('calendar-retry')), findsOneWidget);
    }

    await pumpFailure(FailureCode.forbidden, const Key('calendar-denied'));
    await pumpFailure(FailureCode.unavailable, const Key('calendar-offline'));
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => throw const FormatException('bad'),
    );
    expect(find.byKey(const Key('calendar-malformed')), findsOneWidget);
  });

  testWidgets('rate limiting, budget and internal failures stay distinct', (
    tester,
  ) async {
    Future<void> pumpFailure(FailureCode code, Key key, String title) async {
      await pumpCalendar(
        tester,
        loadEvents: ({required DateTime from, required DateTime to}) async =>
            throw HostRequestException(Failure(code, 'upstream-secret')),
      );
      expect(find.byKey(key), findsOneWidget);
      expect(find.text(title), findsOneWidget);
      expect(find.byKey(const Key('calendar-offline')), findsNothing);
      expect(find.byKey(const Key('calendar-retry')), findsOneWidget);
    }

    await pumpFailure(
      FailureCode.rateLimited,
      const Key('calendar-rateLimited'),
      '请求过于频繁，请稍后重试',
    );
    await pumpFailure(
      FailureCode.budgetExhausted,
      const Key('calendar-budgetExhausted'),
      '额度不足',
    );
    await pumpFailure(
      FailureCode.internal,
      const Key('calendar-internal'),
      '宿主内部错误，请稍后重试',
    );
  });

  testWidgets('refresh reloads from the host', (tester) async {
    var loads = 0;
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async {
        loads++;
        return [event()];
      },
    );
    expect(loads, 1);
    await tester.tap(find.byKey(const Key('calendar-refresh')));
    await tester.pumpAndSettle();
    expect(loads, 2);
  });

  testWidgets('session change hides loaded events and disables creation', (
    tester,
  ) async {
    final session = ValueNotifier<bool>(true);
    addTearDown(session.dispose);
    var creates = 0;
    await pumpCalendar(
      tester,
      loadEvents: ({required DateTime from, required DateTime to}) async => [event()],
      createEvent: (draft) async {
        creates++;
        return event(id: 'event-9');
      },
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('calendar-event-event-1')), findsOneWidget);
    session.value = false;
    session.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('calendar-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('calendar-event-event-1')), findsNothing);
    expect(find.byKey(const Key('calendar-create')), findsNothing);
    expect(creates, 0);
  });
}
