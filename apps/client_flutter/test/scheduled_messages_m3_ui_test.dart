import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scheduled_messages_fixture.dart';

/// R3/M3 acceptance for the scheduled messages page: independent status
/// cursors, the 51st pending item, terminal filters, old-host range hint and
/// cancel race / verifying semantics.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late ScheduledMessagesFixture fixture;
  late ClientRuntime runtime;
  setUp(() async {
    fixture = await ScheduledMessagesFixture.create();
    runtime = await fixture.open();
  });
  tearDown(() async {
    runtime.dispose();
    await fixture.cleanup();
  });
  const open = 'open-scheduled-messages';
  const compose = 'schedule-compose';

  Future<void> chat(WidgetTester t, {double width = 390}) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.physicalSize = Size(width, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await showScheduleChat(t, runtime);
  }

  DateTime atMinute(int i) => DateTime.utc(2090, 6, 15, 1, i);

  void seed51({int extraPending = 0}) {
    fixture.seed('m3-far-future', 'pending', at: DateTime.utc(2090, 12, 31, 9));
    for (var i = 0; i < 50 + extraPending; i++) {
      fixture.seed(
        'm3-pending-${i.toString().padLeft(2, '0')}',
        'pending',
        at: atMinute(i),
      );
    }
  }

  Future<void> expectVisible(WidgetTester t, String key) async {
    await revealSchedule(t, scheduleKey(key));
    expect(scheduleKey(key), findsOneWidget);
  }

  testWidgets('51 条待发：第二页翻到远期第 51 条并取消，历史独立', (t) async {
    seed51();
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    expect(scheduleKey('schedule-row-m3-pending-00'), findsOneWidget);
    expect(scheduleKey('schedule-legacy-scope'), findsNothing);
    expect(fixture.calls.single.$2, '$schedulePath?status=pending&limit=50');

    await tapLoadMoreAndWait(t);
    expect(
      Uri.parse(fixture.calls.last.$2).queryParameters['status'],
      'pending',
    );
    expect(
      Uri.parse(fixture.calls.last.$2).queryParameters.containsKey('cursor'),
      isTrue,
    );
    await expectVisible(t, 'schedule-row-m3-far-future');
    expect(scheduleKey('schedule-cancel-m3-far-future'), findsOneWidget);
    expect(scheduleKey('schedule-load-more'), findsNothing);

    await tapSchedule(t, 'schedule-cancel-m3-far-future');
    await tapScheduleAndWait(
      t,
      'schedule-confirm-cancel',
      'schedule-cancelled',
    );
    expect(
      fixture.calls.where((call) => call.$1 == 'DELETE').single.$2,
      '$schedulePath/m3-far-future',
    );
    expect(scheduleKey('schedule-row-m3-far-future'), findsNothing);

    // 历史按终态独立：已取消里能读回这条远期记录，已发送里没有。
    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-history-cancelled',
    );
    await tapScheduleAndWait(
      t,
      'schedule-history-cancelled',
      'schedule-row-m3-far-future',
    );
    expect(scheduleKey('schedule-row-m3-pending-00'), findsNothing);
    expect(
      Uri.parse(fixture.calls.last.$2).queryParameters,
      containsPair('status', 'cancelled'),
    );
    expect(find.textContaining('已取消/未发送'), findsWidgets);
  });

  testWidgets('同微秒并列待发按 id 排序续页', (t) async {
    final at = DateTime.utc(2090, 6, 15, 1);
    for (var i = 0; i < 52; i++) {
      fixture.seed(
        'm3-same-${i.toString().padLeft(2, '0')}',
        'pending',
        at: at,
      );
    }
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    expect(scheduleKey('schedule-row-m3-same-00'), findsOneWidget);
    await expectVisible(t, 'schedule-row-m3-same-49');
    expect(scheduleKey('schedule-row-m3-same-50'), findsNothing);
    await tapLoadMoreAndWait(t);
    await expectVisible(t, 'schedule-row-m3-same-51');
    await expectVisible(t, 'schedule-row-m3-same-50');
    expect(scheduleKey('schedule-load-more'), findsNothing);
  });

  testWidgets('50 条终态按状态独立筛选，互不影响待发页', (t) async {
    for (var i = 0; i < 50; i++) {
      fixture.seed(
        'm3-delivered-${i.toString().padLeft(2, '0')}',
        'delivered',
        at: atMinute(i),
      );
    }
    for (var i = 0; i < 30; i++) {
      fixture.seed(
        'm3-cancelled-${i.toString().padLeft(2, '0')}',
        'cancelled',
        at: atMinute(i),
      );
    }
    for (var i = 0; i < 20; i++) {
      fixture.seed(
        'm3-expired-${i.toString().padLeft(2, '0')}',
        'expired',
        at: atMinute(i),
      );
    }
    fixture.seed('m3-only-pending', 'pending');
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    expect(scheduleKey('schedule-row-m3-only-pending'), findsOneWidget);
    expect(scheduleKey('schedule-row-m3-delivered-00'), findsNothing);
    expect(scheduleKey('schedule-legacy-scope'), findsNothing);

    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-row-m3-delivered-00',
    );
    await expectVisible(t, 'schedule-row-m3-delivered-49');
    expect(scheduleKey('schedule-load-more'), findsNothing);
    await tapScheduleAndWait(
      t,
      'schedule-history-cancelled',
      'schedule-row-m3-cancelled-00',
    );
    expect(scheduleKey('schedule-row-m3-delivered-00'), findsNothing);
    await tapScheduleAndWait(
      t,
      'schedule-history-expired',
      'schedule-row-m3-expired-00',
    );
    expect(scheduleKey('schedule-row-m3-cancelled-00'), findsNothing);
    await tapScheduleAndWait(
      t,
      'schedule-tab-pending',
      'schedule-row-m3-only-pending',
    );
    expect(
      fixture.calls.map((call) => Uri.parse(call.$2).queryParameters['status']),
      ['pending', 'delivered', 'cancelled', 'expired'],
    );
  });

  testWidgets('远期待发 + 50 条终态：待发页直接找到并取消目标项', (t) async {
    fixture.seed('m3-far-future', 'pending', at: DateTime.utc(2090, 12, 31, 9));
    for (var i = 0; i < 25; i++) {
      fixture.seed('m3-delivered-$i', 'delivered', at: atMinute(i));
      fixture.seed('m3-cancelled-$i', 'cancelled', at: atMinute(i));
    }
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    await expectVisible(t, 'schedule-row-m3-far-future');
    expect(scheduleKey('schedule-load-more'), findsNothing);
    await tapSchedule(t, 'schedule-cancel-m3-far-future');
    await tapScheduleAndWait(
      t,
      'schedule-confirm-cancel',
      'schedule-cancelled',
    );
    expect(scheduleKey('schedule-row-m3-far-future'), findsNothing);
    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-history-cancelled',
    );
    await tapScheduleAndWait(
      t,
      'schedule-history-cancelled',
      'schedule-row-m3-cancelled-0',
    );
    await expectVisible(t, 'schedule-row-m3-far-future');
  });

  testWidgets('旧宿主：400 回退无筛选列表，本地筛选且保留范围提示', (t) async {
    fixture.legacyHost = true;
    fixture.seed('legacy-pending-a', 'pending', at: atMinute(0));
    fixture.seed('legacy-pending-b', 'pending', at: atMinute(1));
    fixture.seed('legacy-delivered', 'delivered', at: atMinute(2));
    fixture.seed('legacy-cancelled', 'cancelled', at: atMinute(3));
    await chat(t);
    await tapScheduleAndWait(t, open, 'schedule-legacy-scope');
    expect(find.textContaining('当前宿主仅支持查看最近 50 条定时消息记录'), findsOneWidget);
    expect(scheduleKey('schedule-row-legacy-pending-a'), findsOneWidget);
    expect(scheduleKey('schedule-row-legacy-delivered'), findsNothing);
    expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
    expect(scheduleKey(compose), findsOneWidget);
    expect(fixture.calls.map((call) => call.$2), [
      '$schedulePath?status=pending&limit=50',
      schedulePath,
    ]);

    // 本地历史筛选，不发起新的 status 请求。
    await tapSchedule(t, 'schedule-tab-history');
    expect(scheduleKey('schedule-row-legacy-delivered'), findsOneWidget);
    expect(scheduleKey('schedule-row-legacy-cancelled'), findsNothing);
    await tapSchedule(t, 'schedule-history-cancelled');
    expect(scheduleKey('schedule-row-legacy-cancelled'), findsOneWidget);
    expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
    expect(fixture.calls, hasLength(2));

    // 旧宿主上取消待发，行从待发移到本地已取消历史。
    await tapSchedule(t, 'schedule-tab-pending');
    await tapSchedule(t, 'schedule-cancel-legacy-pending-a');
    await tapScheduleAndWait(
      t,
      'schedule-confirm-cancel',
      'schedule-cancelled',
    );
    expect(scheduleKey('schedule-row-legacy-pending-a'), findsNothing);
    expect(scheduleKey('schedule-row-legacy-pending-b'), findsOneWidget);
    await tapSchedule(t, 'schedule-tab-history');
    await tapSchedule(t, 'schedule-history-cancelled');
    expect(scheduleKey('schedule-row-legacy-pending-a'), findsOneWidget);
    expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
  });

  testWidgets('旧宿主：返回的 50 条里没有待发，范围提示仍保留', (t) async {
    fixture.legacyHost = true;
    for (var i = 0; i < 25; i++) {
      fixture.seed('legacy-delivered-$i', 'delivered', at: atMinute(i));
      fixture.seed('legacy-cancelled-$i', 'cancelled', at: atMinute(i));
    }
    await chat(t);
    await tapScheduleAndWait(t, open, 'schedule-legacy-scope');
    await expectVisible(t, 'schedule-empty');
    expect(find.textContaining('当前宿主仅支持查看最近 50 条定时消息记录'), findsOneWidget);
    expect(scheduleKey('schedule-load-more'), findsNothing);
    await tapSchedule(t, 'schedule-tab-history');
    await expectVisible(t, 'schedule-row-legacy-delivered-24');
    expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
  });

  testWidgets('取消被拒 400：自动按 ID 回读 delivered 并移出待发', (t) async {
    fixture.seed(scheduleId, 'pending');
    fixture.deliverFirstIds.add(scheduleId);
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    await tapSchedule(t, 'schedule-cancel-$scheduleId');
    await tapScheduleAndWait(
      t,
      'schedule-confirm-cancel',
      'schedule-cancel-terminal',
    );
    expect(find.textContaining('已经发出'), findsOneWidget);
    expect(scheduleKey('schedule-row-$scheduleId'), findsNothing);
    expect(scheduleKey('schedule-cancelled'), findsNothing);
    expect(fixture.calls, [
      ('GET', '$schedulePath?status=pending&limit=50', ''),
      ('DELETE', '$schedulePath/$scheduleId', ''),
      ('GET', '$schedulePath?scheduledId=$scheduleId', ''),
    ]);
    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-row-$scheduleId',
    );
  });

  testWidgets('取消回执异常且回读仍 pending：核对中可重新查询', (t) async {
    fixture.seed(scheduleId, 'pending');
    fixture.cancelApplies = false;
    fixture.loseCancelReceipt = true;
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    await tapSchedule(t, 'schedule-cancel-$scheduleId');
    await tapScheduleAndWait(
      t,
      'schedule-confirm-cancel',
      'schedule-cancel-unknown',
    );
    expect(scheduleKey('schedule-cancel-unknown-row'), findsOneWidget);
    expect(find.textContaining('当前仍为待发送，取消结果待确认'), findsOneWidget);
    expect(fixture.calls, [
      ('GET', '$schedulePath?status=pending&limit=50', ''),
      ('DELETE', '$schedulePath/$scheduleId', ''),
      ('GET', '$schedulePath?scheduledId=$scheduleId', ''),
    ]);
    await tapScheduleAndWait(t, 'schedule-refresh', 'schedule-cancel-unknown');
    expect(scheduleKey('schedule-row-$scheduleId'), findsOneWidget);
    expect(fixture.calls.where((call) => call.$1 == 'DELETE'), hasLength(1));
    expect(fixture.calls, hasLength(4));
  });

  testWidgets('续页重复游标/重复记录：保留已加载并显示加载异常', (t) async {
    seed51(extraPending: 50);
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    fixture.repeatCursor = true;
    await tapLoadMoreAndWait(t);
    await expectVisible(t, 'schedule-load-more-error');
    expect(scheduleKey('schedule-row-m3-pending-49'), findsOneWidget);
    expect(scheduleKey('schedule-row-m3-pending-50'), findsNothing);

    fixture.repeatCursor = false;
    fixture.duplicateNextPage = true;
    await tapLoadMoreAndWait(t);
    await expectVisible(t, 'schedule-load-more-error');
    expect(scheduleKey('schedule-row-m3-pending-49'), findsOneWidget);
    expect(scheduleKey('schedule-row-m3-pending-50'), findsNothing);

    fixture.duplicateNextPage = false;
    await tapLoadMoreAndWait(t);
    await expectVisible(t, 'schedule-row-m3-pending-50');
    await expectVisible(t, 'schedule-row-m3-pending-99');
    await expectVisible(t, 'schedule-load-more');
    await tapLoadMoreAndWait(t);
    await expectVisible(t, 'schedule-row-m3-far-future');
    expect(scheduleKey('schedule-load-more'), findsNothing);
  });

  testWidgets('切页签废弃在途页响应，迟到结果不覆盖新列表', (t) async {
    seed51();
    fixture.seed('m3-delivered-a', 'delivered');
    await chat(t);
    await tapScheduleAndWait(t, open, compose);
    final gate = Completer<void>();
    fixture.beforeResponse = () => gate.future;
    Future<void> tapNoWait(String key) async {
      final target = scheduleKey(key);
      await revealSchedule(t, target);
      expect(target.hitTestable(), findsOneWidget);
      await t.tap(target);
      await t.pump();
    }

    // 历史页首次读取被挂起；切回待发后，迟到的历史响应必须被丢弃。
    await t.runAsync(() async {
      await tapNoWait('schedule-tab-history');
      await tapNoWait('schedule-tab-pending');
      gate.complete();
      await Future<void>.delayed(const Duration(milliseconds: 600));
    });
    await t.pumpAndSettle();
    expect(scheduleKey('schedule-row-m3-pending-00'), findsOneWidget);
    expect(scheduleKey('schedule-row-m3-delivered-a'), findsNothing);
    expect(scheduleKey('schedule-loading'), findsNothing);

    // 再次进入历史：重新发起请求，能看到已发送记录。
    fixture.beforeResponse = null;
    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-row-m3-delivered-a',
    );
    expect(scheduleKey('schedule-row-m3-pending-00'), findsNothing);
  });
}
