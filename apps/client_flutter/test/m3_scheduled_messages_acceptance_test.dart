import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/scheduled_messages_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'm3_scheduled_messages_host.dart';
import 'support/scheduled_messages_fixture.dart' show pinsChat, scheduleKey;

/// R3/M3 客户端独立验收（verify-m3 自带，不改既有测试）。
///
/// 与 lead 的 `scheduled_messages_m3_ui_test.dart` 分开：这里用自己的假宿主
/// （`test/m3_scheduled_messages_host.dart`，已由契约自检验证）驱动真实运行时与
/// 真实 `ScheduledMessagesScreen`，并对请求序列做断言。
///
/// 覆盖：51 条翻页取消、同微秒并列边界、50 条终态三筛选独立、旧宿主「最近 50 条
/// 里没有待发仍提示且只回退一次」、取消 400（投递先赢）自动按 ID 回读 delivered、
/// 取消 409 自动回读仍 pending、异常回执「正在核对发送状态」+ 自动回读一次 +
/// 重新查询、切筛选废弃在途响应。
Finder key(String id) => scheduleKey(id);

List<String> readUris(M3ScheduledHost host) => [
  for (final call in host.calls)
    if (call.$1 == 'GET') call.$2,
];

List<String> deleteUris(M3ScheduledHost host) => [
  for (final call in host.calls)
    if (call.$1 == 'DELETE') call.$2,
];

ThemeData captureTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
    dialogTheme: base.dialogTheme.copyWith(
      titleTextStyle: base.dialogTheme.titleTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
      contentTextStyle: base.dialogTheme.contentTextStyle?.copyWith(
        fontFamily: 'Roboto',
      ),
    ),
  );
}

Future<void> revealInList(WidgetTester t, Finder target) async {
  if (target.evaluate().isEmpty) {
    final inner = find.descendant(
      of: key('schedule-list'),
      matching: find.byType(Scrollable),
    );
    final scrollable = inner.evaluate().isNotEmpty
        ? inner
        : find.byType(Scrollable).last;
    try {
      await t.scrollUntilVisible(
        target,
        280,
        scrollable: scrollable,
        maxScrolls: 80,
      );
    } on StateError {
      await t.scrollUntilVisible(
        target,
        -280,
        scrollable: scrollable,
        maxScrolls: 160,
      );
    }
    await t.pump();
  }
  if (target.evaluate().isNotEmpty) {
    await t.ensureVisible(target);
    await t.pump();
  }
}

Future<void> tapKey(WidgetTester t, String id) async {
  final target = key(id);
  await revealInList(t, target);
  expect(target, findsOneWidget, reason: 'missing $id');
  expect(target.hitTestable(), findsOneWidget, reason: 'not hittable $id');
  await t.tap(target);
  await t.pump();
  await t.pump(const Duration(milliseconds: 100));
}

/// 等目标出现（不管是否仍在读取/核对中）。
Future<void> waitPresent(
  WidgetTester t,
  Finder target, {
  String? reason,
}) async {
  await t.runAsync(() async {
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 10)) {
      if (target.evaluate().isNotEmpty) break;
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await t.pump(const Duration(milliseconds: 100));
  expect(target, findsOneWidget, reason: reason);
}

/// 等目标出现且读取指示消失。
Future<void> waitFor(WidgetTester t, Finder target, {String? reason}) async {
  await t.runAsync(() async {
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 10)) {
      final busy = key('schedule-loading').evaluate().isNotEmpty;
      if (target.evaluate().isNotEmpty && !busy) break;
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await t.pump(const Duration(milliseconds: 100));
  expect(target, findsOneWidget, reason: reason);
}

/// 等读取/核对指示出现后消失；没观察到指示就安静 1.5 秒放行。
Future<void> waitIdle(WidgetTester t) async {
  await t.runAsync(() async {
    final clock = Stopwatch()..start();
    var sawBusy = false;
    var quietSince = clock.elapsed;
    while (clock.elapsed < const Duration(seconds: 10)) {
      final busy = key('schedule-loading').evaluate().isNotEmpty;
      if (busy) {
        sawBusy = true;
        quietSince = clock.elapsed;
      }
      if (sawBusy && !busy) break;
      if (!sawBusy &&
          clock.elapsed - quietSince > const Duration(milliseconds: 1500)) {
        break;
      }
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await t.pump(const Duration(milliseconds: 100));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late M3ScheduledHost host;
  late ClientRuntime runtime;
  final boundary = GlobalKey();

  void viewport(WidgetTester t) {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
  }

  Future<void> open(
    WidgetTester t, {
    required void Function(Map<String, Map<String, Object?>> rows) seed,
    M3HostMode mode = M3HostMode.modern,
  }) async {
    host = (await t.runAsync(() async {
      final created = await M3ScheduledHost.create(mode: mode);
      seed(created.rows);
      return created;
    }))!;
    runtime = (await t.runAsync(() async {
      final opened = await host.open();
      await opened.selectConversation(pinsChat);
      return opened;
    }))!;
    final scope = runtime.scheduledMessagesScope(pinsChat);
    expect(scope, isNotNull);
    await t.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: captureTheme(),
          home: ScheduledMessagesScreen(
            model: runtime,
            scope: scope!,
            conversationId: pinsChat,
          ),
        ),
      ),
    );
    await t.pump();
    await waitFor(t, key('schedule-compose'));
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    await t.runAsync(host.cleanup);
  }

  testWidgets('51 条待发：第 2 页拿到远期第 51 条并取消，请求带 status/limit/cursor', (t) async {
    viewport(t);
    await open(t, seed: m3SeedPending51);
    expect(key('schedule-row-${m3PendingId(0)}'), findsOneWidget);
    expect(key('schedule-row-$m3FarFutureId'), findsNothing);
    expect(readUris(host).single, '$m3SchedulePath?status=pending&limit=50');

    await tapKey(t, 'schedule-load-more');
    await waitIdle(t);
    await revealInList(t, key('schedule-row-$m3FarFutureId'));
    expect(key('schedule-row-$m3FarFutureId'), findsOneWidget);
    expect(key('schedule-cancel-$m3FarFutureId'), findsOneWidget);
    final cursor = Uri.parse(readUris(host).last).queryParameters['cursor'];
    expect(cursor, isNotNull);
    expect(Uri.parse(readUris(host).last).queryParameters['status'], 'pending');
    expect(key('schedule-load-more'), findsNothing);

    await tapKey(t, 'schedule-cancel-$m3FarFutureId');
    expect(key('schedule-cancel-dialog'), findsOneWidget);
    await tapKey(t, 'schedule-confirm-cancel');
    await waitFor(t, key('schedule-cancelled'));
    expect(key('schedule-row-$m3FarFutureId'), findsNothing);
    expect(deleteUris(host), ['$m3SchedulePath/$m3FarFutureId']);
    expect(host.rows[m3FarFutureId]!['status'], 'cancelled');
    await close(t);
  });

  testWidgets('同微秒并列：翻页边界按 id 稳定，续页不丢不重', (t) async {
    viewport(t);
    // 49 条各不相同 + 边界上两条同微秒：第 1 页 50 条，第 2 页只剩并列的后一条。
    await open(
      t,
      seed: (rows) {
        for (var i = 0; i < 49; i++) {
          final id = 'm3-tie-${i.toString().padLeft(2, '0')}';
          rows[id] = m3Row(id, m3DueAt(i), 'pending');
        }
        rows['m3-tie-49'] = m3Row('m3-tie-49', m3DueAt(49), 'pending');
        rows['m3-tie-50'] = m3Row('m3-tie-50', m3DueAt(49), 'pending');
      },
    );
    await revealInList(t, key('schedule-row-m3-tie-49'));
    expect(key('schedule-row-m3-tie-49'), findsOneWidget);
    expect(key('schedule-row-m3-tie-50'), findsNothing);

    await tapKey(t, 'schedule-load-more');
    await waitIdle(t);
    await revealInList(t, key('schedule-row-m3-tie-50'));
    expect(key('schedule-row-m3-tie-50'), findsOneWidget);
    expect(key('schedule-load-more'), findsNothing);
    expect(key('schedule-load-more-error'), findsNothing);
    await close(t);
  });

  testWidgets('50 条终态：三个历史筛选各自独立，待发页不受影响', (t) async {
    viewport(t);
    await open(
      t,
      seed: (rows) {
        for (var i = 0; i < 25; i++) {
          rows[m3DeliveredId(i)] = m3Row(
            m3DeliveredId(i),
            m3HistoryAt(i),
            'delivered',
          );
          rows[m3CancelledId(i)] = m3Row(
            m3CancelledId(i),
            m3HistoryAt(25 + i),
            'cancelled',
          );
          final expiredId = 'm3-expired-${i.toString().padLeft(2, '0')}';
          rows[expiredId] = m3Row(expiredId, m3HistoryAt(50 + i), 'expired');
        }
        rows['m3-only-pending'] = m3Row(
          'm3-only-pending',
          m3DueAt(0),
          'pending',
        );
      },
    );
    expect(key('schedule-row-m3-only-pending'), findsOneWidget);
    expect(key('schedule-row-${m3DeliveredId(0)}'), findsNothing);

    await tapKey(t, 'schedule-tab-history');
    await waitFor(t, key('schedule-row-${m3DeliveredId(0)}'));
    expect(key('schedule-row-${m3CancelledId(0)}'), findsNothing);

    await tapKey(t, 'schedule-history-cancelled');
    await waitFor(t, key('schedule-row-${m3CancelledId(0)}'));
    expect(key('schedule-row-${m3DeliveredId(0)}'), findsNothing);

    await tapKey(t, 'schedule-history-expired');
    await waitFor(t, key('schedule-row-m3-expired-00'));
    expect(key('schedule-row-${m3CancelledId(0)}'), findsNothing);

    await tapKey(t, 'schedule-tab-pending');
    await waitFor(t, key('schedule-row-m3-only-pending'));
    expect(
      [
        for (final uri in readUris(host))
          Uri.parse(uri).queryParameters['status'],
      ],
      ['pending', 'delivered', 'cancelled', 'expired'],
    );
    await close(t);
  });

  testWidgets('旧宿主：最近 50 条里没有待发仍显示范围提示，且只回退一次', (t) async {
    viewport(t);
    await open(t, seed: m3SeedLegacyNoPendingInWindow, mode: M3HostMode.legacy);
    expect(key('schedule-legacy-scope'), findsOneWidget);
    expect(find.textContaining('当前宿主仅支持查看最近 50 条定时消息记录'), findsOneWidget);
    await revealInList(t, key('schedule-empty'));
    expect(key('schedule-empty'), findsOneWidget);
    expect(key('schedule-load-more'), findsNothing);
    // 首次合法 status 查询被 400 拒绝后，只回退一次无筛选旧列表。
    expect(readUris(host), [
      '$m3SchedulePath?status=pending&limit=50',
      m3SchedulePath,
    ]);

    // 页签/筛选只做本地筛选，不再发请求（旧宿主按入库倒序，delivered-00 排在后面）。
    await tapKey(t, 'schedule-tab-history');
    await waitIdle(t);
    await revealInList(t, key('schedule-row-${m3DeliveredId(0)}'));
    expect(key('schedule-row-${m3DeliveredId(0)}'), findsOneWidget);
    expect(key('schedule-legacy-scope'), findsOneWidget);
    await tapKey(t, 'schedule-history-cancelled');
    await waitIdle(t);
    await revealInList(t, key('schedule-row-${m3CancelledId(0)}'));
    expect(key('schedule-row-${m3CancelledId(0)}'), findsOneWidget);
    expect(readUris(host), hasLength(2));
    await close(t);
  });

  testWidgets('取消被拒 400（投递先赢）：自动按 ID 回读一次并显示已经发出', (t) async {
    viewport(t);
    await open(t, seed: m3SeedSmallPending);
    // 投递先提交：宿主里这行已经是 delivered，DELETE 只能回 400 not pending。
    host.rows[m3PendingId(1)]!['status'] = 'delivered';

    await tapKey(t, 'schedule-cancel-${m3PendingId(1)}');
    await tapKey(t, 'schedule-confirm-cancel');
    await waitFor(t, key('schedule-cancel-terminal'));
    expect(find.textContaining('已经发出'), findsOneWidget);
    expect(key('schedule-cancelled'), findsNothing);
    expect(key('schedule-row-${m3PendingId(1)}'), findsNothing);
    expect(deleteUris(host), ['$m3SchedulePath/${m3PendingId(1)}']);
    expect(
      readUris(host).last,
      '$m3SchedulePath?scheduledId=${m3PendingId(1)}',
    );
    expect(
      readUris(host).where((uri) => uri.contains('scheduledId=')),
      hasLength(1),
    );
    await close(t);
  });

  testWidgets('取消 409 冲突：自动按 ID 回读仍 pending，不自动重试取消', (t) async {
    viewport(t);
    await open(t, seed: m3SeedSmallPending);
    host.cancelMode = M3CancelMode.conflict;

    await tapKey(t, 'schedule-cancel-${m3PendingId(1)}');
    await tapKey(t, 'schedule-confirm-cancel');
    await waitIdle(t);
    expect(
      readUris(host).where((uri) => uri.contains('scheduledId=')),
      hasLength(1),
      reason: '409 状态冲突应自动按 ID 回读一次',
    );
    // 状态冲突且回读仍 pending：按定稿显示「取消结果待确认」，并说明宿主拒绝了
    // 本次取消请求（与异常回执路径不同，行仍可再次发起取消）。
    expect(find.textContaining('当前仍为待发送，取消结果待确认'), findsOneWidget);
    expect(find.textContaining('宿主拒绝了本次取消请求'), findsOneWidget);
    expect(key('schedule-row-${m3PendingId(1)}'), findsOneWidget);
    expect(deleteUris(host), hasLength(1));
    expect(host.rows[m3PendingId(1)]!['status'], 'pending');
    await close(t);
  });

  testWidgets('异常回执：正在核对发送状态 + 自动回读一次 + 重新查询', (t) async {
    viewport(t);
    final gate = Completer<void>();
    await open(t, seed: m3SeedSmallPending);
    host.cancelMode = M3CancelMode.unknownReceiptKeepsPending;
    host.beforeResponse = (method, uri) async {
      if (method == 'GET' && uri.contains('scheduledId=')) await gate.future;
    };

    await tapKey(t, 'schedule-cancel-${m3PendingId(1)}');
    await tapKey(t, 'schedule-confirm-cancel');
    await waitPresent(t, key('schedule-cancel-unknown-row'));
    expect(find.textContaining('正在核对发送状态'), findsWidgets);

    gate.complete();
    await waitIdle(t);
    expect(find.textContaining('当前仍为待发送，取消结果待确认'), findsOneWidget);
    expect(key('schedule-refresh'), findsOneWidget);
    expect(deleteUris(host), hasLength(1));
    expect(
      readUris(host).where((uri) => uri.contains('scheduledId=')),
      hasLength(1),
    );
    await close(t);
  });

  testWidgets('切筛选废弃在途响应：迟到的已发送页不会污染已取消页', (t) async {
    viewport(t);
    final gate = Completer<void>();
    await open(t, seed: m3SeedMixedHistory);
    host.beforeResponse = (method, uri) async {
      if (method == 'GET' && uri.contains('status=delivered')) {
        await gate.future;
      }
    };

    await tapKey(t, 'schedule-tab-history');
    await waitPresent(t, key('schedule-loading'));
    // 在途的已发送页还没回来就切到已取消。
    await tapKey(t, 'schedule-history-cancelled');
    gate.complete();
    await waitFor(t, key('schedule-row-${m3CancelledId(0)}'));
    expect(key('schedule-row-${m3DeliveredId(0)}'), findsNothing);
    expect(key('schedule-load-more-error'), findsNothing);
    expect(
      readUris(host).where((uri) => uri.contains('status=delivered')),
      hasLength(1),
    );
    await close(t);
  });
}
