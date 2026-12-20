import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/scheduled_messages_dialog.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../test/m3_scheduled_messages_host.dart';
import '../../../../test/support/scheduled_messages_fixture.dart'
    show pinsChat, scheduleKey;

/// R3/M3 Before/After evidence for the scheduled-messages page.
///
/// 同一驱动、同一视口（390×844、DPR 1、文本缩放 1）、同一浅色主题、同一字体、
/// 同一固定数据，两阶段只换宿主模式：
/// - BEFORE 必须在**基线客户端**（`main@87142df4` 的 dialog/API）上跑，宿主用
///   [M3HostMode.legacy]（旧宿主：入库倒序取最近 50 条、无游标）。
/// - AFTER 在 M3 客户端上跑，宿主用 [M3HostMode.modern]（`status`/`limit`/
///   `cursor`/`nextCursor`）。
///
/// 驱动只依赖基线与 M3 两版都存在的夹具入口（`showScheduleChat` /
/// `tapScheduleAndWait` / `scheduleKey` / `revealHeaderAction`），其余滚动与等待
/// 都是本文件自带的，因此同一份文件在两个 revision 上都能编译运行。
///
/// 固定数据（定义在 `test/m3_scheduled_messages_host.dart`）：
/// - 场景 A：51 条待发送（`m3-far-future` 最先入库 + `m3-pending-00..49`）。
/// - 场景 B：51 条待发送 + 50 条终态（25 已发送 + 25 已取消）。
/// - 场景 C：3 条待发送（取消回执异常 → 核对中 → 按 ID 回读）。
/// - 场景 D：旧宿主（待发在窗口内 / 最近 50 条里没有待发）。
///
/// Run from `apps/client_flutter`:
///   flutter test --no-pub --update-goldens \
///     evidence/r3/batch2/M3/m3_scheduled_messages_capture_test.dart \
///     --dart-define=CAPTURE_STAGE=before|after \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=`<Flutter SDK>`\bin\cache\artifacts\material_fonts\materialicons-regular.otf
Future<void> loadCaptureFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT is required');
  expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT is required');
  for (final (family, font) in [
    ('Roboto', cjk),
    ('Ahem', cjk),
    ('FlutterTest', cjk),
    ('MaterialIcons', icons),
  ]) {
    final data = File(font).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(data)))).load();
  }
}

void setCaptureViewport(WidgetTester t) {
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  t.view.physicalSize = const Size(390, 844);
  t.view.devicePixelRatio = 1;
  t.platformDispatcher.textScaleFactorTestValue = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
}

/// 长列表懒构建：先滚到目标被构建，再确保可见。新界面的列表是
/// `Key('schedule-list')`，基线只有页面级 ListView。
Future<void> revealInList(WidgetTester t, Finder target) async {
  if (target.evaluate().isEmpty) {
    final inner = find.descendant(
      of: scheduleKey('schedule-list'),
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

Future<void> tapKey(WidgetTester t, String key) async {
  final target = scheduleKey(key);
  await revealInList(t, target);
  expect(target, findsOneWidget, reason: 'missing $key');
  expect(target.hitTestable(), findsOneWidget, reason: 'not hittable $key');
  await t.tap(target);
  await t.pump();
  await t.pump(const Duration(milliseconds: 100));
}

/// 等待读取/核对指示出现后消失（真实回环 HTTP，需要 runAsync）。
/// 若请求很快没观察到指示，安静 1.5 秒后也放行。
Future<void> waitIdle(WidgetTester t) async {
  await t.runAsync(() async {
    final clock = Stopwatch()..start();
    var sawBusy = false;
    var quietSince = clock.elapsed;
    while (clock.elapsed < const Duration(seconds: 10)) {
      final busy = scheduleKey('schedule-loading').evaluate().isNotEmpty;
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

/// 等待目标出现且读取指示消失（真实回环 HTTP，需要 runAsync）。
Future<void> waitFor(WidgetTester t, Finder target, {String? reason}) async {
  await t.runAsync(() async {
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 10)) {
      final busy = scheduleKey('schedule-loading').evaluate().isNotEmpty;
      if (target.evaluate().isNotEmpty && !busy) break;
      await t.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
  });
  await t.pump(const Duration(milliseconds: 100));
  expect(target, findsOneWidget, reason: reason);
}

/// 捕获用主题：与应用的 `buildAppTheme(Brightness.light)` 完全一致，只把
/// Chip 标签与弹窗标题/正文的字体族钉到 `Roboto`（测试环境里 fontFamily 为 null
/// 的样式会落到内置 Ahem 方块字，截图会出现豆腐块；这与 batch1/T3 的做法一致）。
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

/// 直接渲染生产 widget `ScheduledMessagesScreen`（真实运行时 + 回环宿主）。
/// 两个阶段用同一入口，避免聊天壳层的窄屏头部差异影响对照。
Future<void> pumpScreen(
  WidgetTester t,
  ClientRuntime runtime,
  GlobalKey boundary,
) async {
  final scope = runtime.scheduledMessagesScope(pinsChat);
  expect(scope, isNotNull, reason: '需要先选中群聊并保持在线');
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
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const after = stage == 'after';

  Future<void> capture(WidgetTester t, GlobalKey boundary, String name) async {
    expect(t.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile('$stage/$name.png'),
    );
  }

  Future<M3ScheduledHost> openStage(
    WidgetTester t, {
    required void Function(Map<String, Map<String, Object?>> rows) seed,
    M3HostMode? mode,
  }) async {
    final host = (await t.runAsync(() async {
      final host = await M3ScheduledHost.create(
        mode: mode ?? (after ? M3HostMode.modern : M3HostMode.legacy),
      );
      seed(host.rows);
      return host;
    }))!;
    return host;
  }

  Future<ClientRuntime> openRuntime(
    WidgetTester t,
    M3ScheduledHost host,
  ) async => (await t.runAsync(() async {
    final runtime = await host.open();
    await runtime.selectConversation(pinsChat);
    return runtime;
  }))!;

  Future<void> finish(
    WidgetTester t,
    M3ScheduledHost host,
    ClientRuntime runtime,
  ) async {
    await t.pumpWidget(const SizedBox.shrink());
    runtime.dispose();
    await t.runAsync(host.cleanup);
  }

  /// BEFORE 只能在基线客户端上成立：M3 的页签/提示 key 必须不存在。
  void expectBaselineClient() {
    expect(
      scheduleKey('schedule-tab-pending'),
      findsNothing,
      reason: 'BEFORE 必须在基线客户端上跑；当前 revision 已是 M3 界面',
    );
    expect(scheduleKey('schedule-legacy-scope'), findsNothing);
  }

  testWidgets('M3 第 51 条：待发送超过最近 50 条', (t) async {
    expect(stage, anyOf('before', 'after'));
    await loadCaptureFonts();
    setCaptureViewport(t);
    final host = await openStage(t, seed: m3SeedPending51);
    final runtime = await openRuntime(t, host);
    final boundary = GlobalKey();
    try {
      await pumpScreen(t, runtime, boundary);
      await waitFor(t, scheduleKey('schedule-compose'));

      if (!after) {
        expectBaselineClient();
        // BEFORE：最近 50 条（pending-49 → pending-00），第 51 条被截断。
        expect(scheduleKey('schedule-row-${m3PendingId(49)}'), findsOneWidget);
        expect(scheduleKey('schedule-row-$m3FarFutureId'), findsNothing);
        await capture(t, boundary, 'scheduled-51-pending-top');
        await revealInList(t, find.text('只显示最近 50 条。'));
        expect(find.text('只显示最近 50 条。'), findsOneWidget);
        expect(scheduleKey('schedule-row-${m3PendingId(0)}'), findsOneWidget);
        expect(scheduleKey('schedule-row-$m3FarFutureId'), findsNothing);
        await capture(t, boundary, 'scheduled-51-pending');
        return;
      }

      // AFTER：待发送按到期升序分页，第 1 页是最早的 50 条。
      expect(scheduleKey('schedule-row-${m3PendingId(0)}'), findsOneWidget);
      expect(scheduleKey('schedule-row-$m3FarFutureId'), findsNothing);
      expect(scheduleKey('schedule-legacy-scope'), findsNothing);
      await capture(t, boundary, 'scheduled-51-pending-top');

      await revealInList(t, scheduleKey('schedule-load-more'));
      expect(scheduleKey('schedule-load-more'), findsOneWidget);
      await capture(t, boundary, 'scheduled-51-pending');

      await tapKey(t, 'schedule-load-more');
      await waitIdle(t);
      await revealInList(t, scheduleKey('schedule-row-$m3FarFutureId'));
      expect(scheduleKey('schedule-row-$m3FarFutureId'), findsOneWidget);
      expect(scheduleKey('schedule-cancel-$m3FarFutureId'), findsOneWidget);
      expect(scheduleKey('schedule-load-more'), findsNothing);
      await capture(t, boundary, 'scheduled-51-pending-page2');

      await tapKey(t, 'schedule-cancel-$m3FarFutureId');
      expect(scheduleKey('schedule-cancel-dialog'), findsOneWidget);
      await capture(t, boundary, 'scheduled-cancel-confirm');

      await tapKey(t, 'schedule-confirm-cancel');
      await waitFor(t, scheduleKey('schedule-cancelled'));
      expect(scheduleKey('schedule-row-$m3FarFutureId'), findsNothing);
      await capture(t, boundary, 'scheduled-cancelled');
    } finally {
      await finish(t, host, runtime);
    }
  });

  testWidgets('M3 待发送与终态历史混排', (t) async {
    expect(stage, anyOf('before', 'after'));
    await loadCaptureFonts();
    setCaptureViewport(t);
    final host = await openStage(t, seed: m3SeedMixedHistory);
    final runtime = await openRuntime(t, host);
    final boundary = GlobalKey();
    try {
      await pumpScreen(t, runtime, boundary);
      await waitFor(t, scheduleKey('schedule-compose'));

      if (!after) {
        expectBaselineClient();
        // BEFORE：同一列表里混着 已发送 / 待发送 / 已取消。
        expect(scheduleKey('schedule-row-${m3DeliveredId(0)}'), findsOneWidget);
        expect(scheduleKey('schedule-row-${m3CancelledId(0)}'), findsOneWidget);
        expect(scheduleKey('schedule-row-${m3PendingId(49)}'), findsOneWidget);
        expect(scheduleKey('schedule-row-$m3FarFutureId'), findsNothing);
        await capture(t, boundary, 'scheduled-mixed-history');
        await revealInList(t, find.text('只显示最近 50 条。'));
        expect(find.text('只显示最近 50 条。'), findsOneWidget);
        await capture(t, boundary, 'scheduled-mixed-history-bottom');
        return;
      }

      // AFTER：待发送页只有待发送；终态在历史页按状态各自独立。
      expect(scheduleKey('schedule-row-${m3PendingId(0)}'), findsOneWidget);
      expect(scheduleKey('schedule-row-${m3DeliveredId(0)}'), findsNothing);
      expect(scheduleKey('schedule-row-${m3CancelledId(0)}'), findsNothing);
      await capture(t, boundary, 'scheduled-mixed-history');

      await tapKey(t, 'schedule-tab-history');
      await waitIdle(t);
      await revealInList(t, scheduleKey('schedule-row-${m3DeliveredId(0)}'));
      expect(scheduleKey('schedule-row-${m3DeliveredId(0)}'), findsOneWidget);
      await capture(t, boundary, 'scheduled-history-delivered');

      await tapKey(t, 'schedule-history-cancelled');
      await waitIdle(t);
      await revealInList(t, scheduleKey('schedule-row-${m3CancelledId(0)}'));
      expect(scheduleKey('schedule-row-${m3CancelledId(0)}'), findsOneWidget);
      expect(scheduleKey('schedule-row-${m3DeliveredId(0)}'), findsNothing);
      await capture(t, boundary, 'scheduled-history-cancelled');
    } finally {
      await finish(t, host, runtime);
    }
  });

  testWidgets('M3 取消核对中：回执异常后按 ID 回读', (t) async {
    expect(stage, anyOf('before', 'after'));
    await loadCaptureFonts();
    setCaptureViewport(t);
    final host = await openStage(t, seed: m3SeedSmallPending);
    final runtime = await openRuntime(t, host);
    final boundary = GlobalKey();
    final gate = Completer<void>();
    try {
      host.cancelMode = M3CancelMode.unknownReceipt;
      if (after) {
        // 卡住按 ID 的回读，让「正在核对发送状态」停在屏幕上。
        host.beforeResponse = (method, uri) async {
          if (method == 'GET' && uri.contains('scheduledId=')) {
            await gate.future;
          }
        };
      }
      await pumpScreen(t, runtime, boundary);
      await waitFor(t, scheduleKey('schedule-compose'));
      await tapKey(t, 'schedule-cancel-${m3PendingId(1)}');

      if (!after) {
        expectBaselineClient();
        await tapKey(t, 'schedule-confirm-cancel');
        await waitFor(t, scheduleKey('schedule-cancel-unknown'));
        expect(scheduleKey('schedule-cancel-unknown-row'), findsOneWidget);
        await capture(t, boundary, 'scheduled-verifying');
        return;
      }

      await tapKey(t, 'schedule-confirm-cancel');
      await waitFor(
        t,
        scheduleKey('schedule-cancel-unknown-row'),
        reason: '回读被卡住时应停在行内「正在核对发送状态」',
      );
      expect(find.textContaining('正在核对发送状态'), findsWidgets);
      await capture(t, boundary, 'scheduled-verifying');

      gate.complete();
      await waitFor(t, scheduleKey('schedule-cancel-terminal'));
      expect(scheduleKey('schedule-row-${m3PendingId(1)}'), findsNothing);
      await capture(t, boundary, 'scheduled-verified');
    } finally {
      if (!gate.isCompleted) gate.complete();
      await finish(t, host, runtime);
    }
  });

  testWidgets('M3 旧宿主范围提示', (t) async {
    expect(stage, anyOf('before', 'after'));
    await loadCaptureFonts();
    setCaptureViewport(t);

    for (final (name, seed, emptyPending) in [
      ('scheduled-legacy-scope', m3SeedLegacyMixed, false),
      ('scheduled-legacy-scope-empty', m3SeedLegacyNoPendingInWindow, true),
    ]) {
      final host = await openStage(t, seed: seed, mode: M3HostMode.legacy);
      final runtime = await openRuntime(t, host);
      final boundary = GlobalKey();
      try {
        await pumpScreen(t, runtime, boundary);
        await waitFor(
          t,
          after
              ? scheduleKey('schedule-legacy-scope')
              : scheduleKey('schedule-compose'),
        );

        if (!after) {
          expectBaselineClient();
          if (emptyPending) {
            await revealInList(t, find.text('只显示最近 50 条。'));
            expect(find.text('只显示最近 50 条。'), findsOneWidget);
          }
          await capture(t, boundary, name);
          continue;
        }

        expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
        expect(find.textContaining('当前宿主仅支持查看最近 50 条定时消息记录'), findsOneWidget);
        expect(scheduleKey('schedule-load-more'), findsNothing);
        if (emptyPending) {
          await revealInList(t, scheduleKey('schedule-empty'));
          expect(scheduleKey('schedule-empty'), findsOneWidget);
          expect(scheduleKey('schedule-legacy-scope'), findsOneWidget);
        } else {
          expect(
            scheduleKey('schedule-row-m3-legacy-pending-0'),
            findsOneWidget,
          );
          expect(scheduleKey('schedule-row-m3-legacy-delivered'), findsNothing);
        }
        await capture(t, boundary, name);
      } finally {
        await finish(t, host, runtime);
      }
    }
  });
}
