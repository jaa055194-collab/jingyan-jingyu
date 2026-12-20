import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scheduled_messages_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late ScheduledMessagesFixture fixture;
  late ClientRuntime runtime;
  setUp(() async {
    fixture = await ScheduledMessagesFixture.create();
    fixture.rows['t3-pending'] = {
      'id': 't3-pending',
      'conversationId': pinsChat,
      'deliverAt': scheduledInstant.toIso8601String(),
      'status': 'pending',
      'nextDueLocal': '2090-06-15 09:32',
      'catchUpUntilUtc': '2090-06-15T01:47:00.000Z',
      'pendingState': 'due',
      'lastSkipReason': null,
      'lastSkipDetail': null,
    };
    fixture.rows['t3-expired'] = {
      'id': 't3-expired',
      'conversationId': pinsChat,
      'deliverAt': scheduledInstant.toIso8601String(),
      'status': 'expired',
      'lastSkipReason': 'expired',
      'lastSkipDetail': 'validity_elapsed',
    };
    runtime = await fixture.open();
  });
  tearDown(() async {
    runtime.dispose();
    await fixture.cleanup();
  });

  testWidgets('T3 逐 ID 展示下次计划、补发截止、待处理状态与跳过原因', (t) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);

    await showScheduleChat(t, runtime);
    await tapScheduleAndWait(t, 'open-scheduled-messages', 'schedule-compose');

    expect(scheduleKey('schedule-row-t3-pending'), findsOneWidget);
    expect(scheduleKey('schedule-row-t3-expired'), findsNothing);
    // 逐 ID：每条各自展示，不聚合成一条。
    expect(scheduleKey('schedule-next-t3-pending'), findsOneWidget);
    expect(find.text('下次计划（本地）：2090-06-15 09:32'), findsOneWidget);
    expect(find.text('补发截止：2090-06-15T01:47:00.000Z（UTC）'), findsOneWidget);
    expect(find.text('待处理状态：已到期，等待投递检查'), findsOneWidget);
    expect(scheduleKey('schedule-skip-t3-pending'), findsNothing);

    // R3/M3：历史页签按状态独立筛选，过期行在「历史 → 已过期」下。
    await tapScheduleAndWait(
      t,
      'schedule-tab-history',
      'schedule-history-expired',
    );
    await tapScheduleAndWait(
      t,
      'schedule-history-expired',
      'schedule-row-t3-expired',
    );
    expect(scheduleKey('schedule-skip-t3-expired'), findsOneWidget);
    expect(
      find.text('上次跳过：超过有效期未投递，不补发（宿主明细：validity_elapsed）'),
      findsOneWidget,
    );
    // 宿主没给的字段不显示推断值。
    expect(scheduleKey('schedule-next-t3-expired'), findsNothing);
  });
}
