import 'dart:async';
import 'dart:io';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/onboarding_room_host.dart';

/// 新手引导的房间步骤（`step == 2`，界面显示「初次设置 · 3/3 创建你的房间」）：
/// 生成预览 → 确认并进入。
///
/// These tests drive the real [ClientRuntime] against [OnboardingRoomHost], so
/// the preview, the saved villa and the host receipt are compared end to end.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  Future<ClientRuntime> open(OnboardingRoomHost host) async {
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    expect(
      runtime.authenticated,
      isTrue,
      reason: 'fixture session: ${runtime.error}',
    );
    expect(runtime.online, isTrue);
    return runtime;
  }

  Future<void> waitFor(bool Function() condition) async {
    for (var i = 0; i < 200 && !condition(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(condition(), isTrue, reason: 'timed out waiting for the host call');
  }

  List<Map<String, Object?>> roomsOf(Map<String, Object?> put) => [
    for (final room in put['rooms']! as List)
      (room as Map).cast<String, Object?>(),
  ];

  int furnitureCount(Map<String, Object?> put) =>
      [for (final room in roomsOf(put)) (room['furniture']! as List).length]
          .reduce((a, b) => a + b);

  test('generateRoom publishes a readable deterministic preview per preset', () async {
    final host = await OnboardingRoomHost.start();
    final runtime = await open(host);

    final previews = <String, String>{};
    for (final entry in const {
      'quiet': ('安静书房', '现代公寓'),
      'creative': ('创作空间', '赛博小屋'),
      'garden': ('花园小屋', '中式小院'),
    }.entries) {
      await runtime.generateRoom(entry.key);
      expect(runtime.error, isNull);
      final preview = runtime.roomPreview;
      expect(
        preview,
        isNotNull,
        reason: 'preset ${entry.key} must produce a preview',
      );
      expect(preview, contains(entry.value.$1));
      expect(preview, contains(entry.value.$2));
      expect(preview, contains('房间 4 个'));
      expect(preview, contains('家具 5 件'));
      previews[entry.key] = preview!;
    }
    expect(
      previews.values.toSet(),
      hasLength(3),
      reason: 'each preset reads differently',
    );

    // The same preset always previews the same layout, and generating it again
    // does not touch the host.
    await runtime.generateRoom('quiet');
    expect(runtime.error, isNull);
    expect(runtime.roomPreview, previews['quiet']);
    expect(host.puts, isEmpty, reason: 'a preview is local and saves nothing');
    expect(runtime.chatEntered, isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'confirmRoom saves exactly the previewed layout and enters chat',
    () async {
      final host = await OnboardingRoomHost.start();
      final runtime = await open(host);

      await runtime.generateRoom('quiet');
      expect(runtime.error, isNull);
      final preview = runtime.roomPreview!;

      await runtime.confirmRoom();
      expect(runtime.error, isNull);
      expect(runtime.chatEntered, isTrue);
      expect(host.puts, hasLength(1));
      final put = host.puts.single;
      expect(
        put['spaceId'],
        isNull,
        reason: 'the space is the authenticated account',
      );
      expect(put['expectedVersion'], 0, reason: 'the account has no villa yet');
      expect(put['style'], 'modern');
      expect(put['mainColor'], isNull);

      // What the user read is what was saved.
      for (final room in roomsOf(put)) {
        expect(preview, contains(room['name']! as String));
        expect(
          preview,
          contains('${room['name']} ${(room['furniture']! as List).length} 件'),
        );
      }
      expect(preview, contains('家具 ${furnitureCount(put)} 件'));
      expect(host.layout!['style'], 'modern');
      expect(runtime.offlineWorld!.pendingVillaSync, isFalse);
      expect(runtime.offlineWorld!.cachedOwnVilla!.style, 'modern');
      expect(
        runtime.offlineWorld!.cachedOwnVilla!.rooms.length,
        roomsOf(put).length,
      );

      // A confirmed draft is consumed: confirming again must not save twice.
      expect(runtime.roomPreview, isNull);
      await runtime.confirmRoom();
      expect(runtime.error, isNotNull);
      expect(host.puts, hasLength(1));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('confirmRoom without a preview fails and saves nothing', () async {
    final host = await OnboardingRoomHost.start();
    final runtime = await open(host);

    expect(runtime.roomPreview, isNull);
    await runtime.confirmRoom();
    expect(
      runtime.error,
      contains('预览'),
      reason: 'the user is told to generate one',
    );
    expect(runtime.chatEntered, isFalse);
    expect(host.puts, isEmpty);
    expect(runtime.offlineWorld!.pendingVillaSync, isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('an unknown preset fails and leaves no confirmable draft', () async {
    final host = await OnboardingRoomHost.start();
    final runtime = await open(host);

    await runtime.generateRoom('quiet');
    expect(runtime.roomPreview, isNotNull);

    await runtime.generateRoom('unknown');
    expect(runtime.error, isNotNull);
    expect(runtime.roomPreview, isNull);
    await runtime.confirmRoom();
    expect(runtime.error, isNotNull);
    expect(runtime.chatEntered, isFalse);
    expect(host.puts, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a signed-out session drops the preview and refuses to save', () async {
    final host = await OnboardingRoomHost.start();
    final runtime = await open(host);

    await runtime.generateRoom('quiet');
    expect(runtime.roomPreview, isNotNull);

    await runtime.logout();
    expect(runtime.authenticated, isFalse);
    expect(
      runtime.roomPreview,
      isNull,
      reason: 'a draft never outlives its session',
    );
    await runtime.confirmRoom();
    expect(runtime.error, isNotNull);
    expect(runtime.chatEntered, isFalse);
    expect(runtime.offlineWorld, isNull);
    expect(host.puts, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('a rejected session drops the preview and refuses to save', () async {
    final host = await OnboardingRoomHost.start();
    final runtime = await open(host);

    await runtime.generateRoom('quiet');
    expect(runtime.roomPreview, isNotNull);

    host.rejectSession = true;
    await runtime.refreshConversations();
    expect(
      runtime.connectedAccountId,
      isNull,
      reason: 'session: ${runtime.error}',
    );
    expect(runtime.roomPreview, isNull);

    await runtime.confirmRoom();
    expect(runtime.error, isNotNull);
    expect(runtime.chatEntered, isFalse);
    expect(host.puts, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test(
    'a logout during the host save never enters chat for the next session',
    () async {
      final host = await OnboardingRoomHost.start();
      final runtime = await open(host);

      await runtime.generateRoom('quiet');
      host.holdPut = Completer<void>();
      final confirming = runtime.confirmRoom();
      await waitFor(() => host.puts.isNotEmpty);

      // A second tap while the first is running must not start another save.
      await runtime.confirmRoom();
      expect(host.puts, hasLength(1));

      await runtime.logout();
      host.holdPut!.complete();
      await confirming;

      expect(runtime.authenticated, isFalse);
      expect(runtime.chatEntered, isFalse);
      expect(runtime.offlineWorld, isNull);
      final guest = await runtime.storage.read();
      expect(guest?['chatEntered'], isNot(true));
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'a permanent host rejection fails the confirmation and keeps it pending',
    () async {
      final host = await OnboardingRoomHost.start();
      final runtime = await open(host);

      await runtime.generateRoom('quiet');
      host.putStatus = 403;
      await runtime.confirmRoom();
      expect(runtime.error, contains('别墅布局同步失败'));
      expect(runtime.chatEntered, isFalse);
      expect(runtime.offlineWorld!.pendingVillaSync, isTrue);
      expect(runtime.offlineWorld!.cachedOwnVilla!.style, 'modern');

      // The pending villa is not lost: after the host recovers, a fresh preview
      // and confirmation save it.
      host.putStatus = null;
      await runtime.generateRoom('quiet');
      expect(runtime.error, isNull);
      await runtime.confirmRoom();
      expect(runtime.error, isNull);
      expect(runtime.chatEntered, isTrue);
      expect(host.puts, hasLength(2));
      expect(host.puts.last['expectedVersion'], 0);
      expect(runtime.offlineWorld!.pendingVillaSync, isFalse);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'an offline confirmation saves locally and syncs once after reconnecting',
    () async {
      final host = await OnboardingRoomHost.start();
      final runtime = await open(host);

      host.online = false;
      await runtime.refreshConversations();
      expect(runtime.online, isFalse);

      await runtime.generateRoom('garden');
      expect(runtime.error, isNull);
      expect(runtime.roomPreview, contains('中式小院'));
      await runtime.confirmRoom();
      expect(runtime.error, isNull);
      expect(runtime.chatEntered, isTrue);
      expect(
        host.puts,
        isEmpty,
        reason: 'an offline save must not reach the host',
      );
      expect(runtime.offlineWorld!.pendingVillaSync, isTrue);

      host.online = true;
      await runtime.refreshConversations();
      expect(runtime.online, isTrue);
      expect(host.puts, hasLength(1));
      expect(host.puts.single['style'], 'chinese_courtyard');
      expect(host.puts.single['expectedVersion'], 0);
      expect(runtime.offlineWorld!.pendingVillaSync, isFalse);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  testWidgets(
    'the room step previews, confirms and closes the reopened setup',
    (tester) async {
      final host = (await tester.runAsync(OnboardingRoomHost.start))!;
      ClientRuntime? runtime;
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        runtime?.dispose();
      });
      await tester.runAsync(() async {
        final opened = ClientRuntime();
        await opened.initialize();
        opened.reconnect?.cancel();
        await opened.refreshConversations();
        runtime = opened;
      });
      final model = runtime!;
      expect(
        model.authenticated,
        isTrue,
        reason: 'fixture session: ${model.error}',
      );

      var closed = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: OnboardingScreen(
            model: model,
            initialStep: 2,
            onClose: () => closed++,
          ),
        ),
      );
      await tester.pump();
      expect(find.text('尚未生成预览。'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认并进入'))
            .onPressed,
        isNull,
      );

      await tester.tap(find.text('生成预览'));
      await _pumpUntil(tester, () => !model.busy && model.roomPreview != null);
      expect(model.error, isNull);
      expect(find.text('尚未生成预览。'), findsNothing);
      expect(find.textContaining('安静书房 · 现代公寓'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认并进入'))
            .onPressed,
        isNotNull,
      );

      // Changing the preset hides the stale preview and blocks confirmation
      // until that preset has its own preview.
      await tester.tap(find.text('花园小屋'));
      await tester.pump();
      expect(find.text('尚未生成预览。'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, '确认并进入'))
            .onPressed,
        isNull,
      );
      await tester.tap(find.text('安静书房'));
      await tester.pump();

      await tester.tap(find.text('确认并进入'));
      await _pumpUntil(tester, () => !model.busy);
      expect(model.error, isNull);
      expect(model.chatEntered, isTrue);
      expect(closed, 1, reason: 'a confirmed room closes the optional setup');
      expect(host.puts, hasLength(1));
      expect(host.puts.single['style'], 'modern');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// Lets both the widget-test frame queue and the runtime's real-event-loop
/// futures progress until [condition] holds. A save is real file + loopback
/// HTTP work, so a fixed number of rounds is not a reliable wait.
Future<void> _pumpUntil(
  WidgetTester tester,
  bool Function() condition, {
  int rounds = 300,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds && !condition(); i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
  // The condition usually turns true on real async work, after the last pump.
  await tester.pump();
  expect(condition(), isTrue, reason: 'timed out waiting for the runtime');
}
