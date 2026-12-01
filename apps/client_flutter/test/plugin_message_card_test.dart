import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/plugins/plugin_message_card.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';
import 'support/message_actions_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late MessageActionsFixture fixture;
  late ClientRuntime runtime;

  setUp(() async {
    fixture = await MessageActionsFixture.create();
    final now = DateTime.now().toUtc();
    fixture.rows.addAll([
      <String, Object?>{
        'conversationId': chatId,
        'seq': 5,
        'messageId': 'plugin-card',
        'senderId': 'bob',
        'kind': 'card',
        'body': const <String, Object?>{
          'cardType': 'demo.music',
          'title': '示例音乐',
          'text': '安静的海浪',
        },
        'sentAt': now.toIso8601String(),
      },
      <String, Object?>{
        'conversationId': chatId,
        'seq': 6,
        'messageId': 'call-card',
        'senderId': 'bob',
        'kind': 'card',
        'body': const <String, Object?>{'type': 'call', 'topic': '周末通话'},
        'sentAt': now.toIso8601String(),
      },
      <String, Object?>{
        'conversationId': chatId,
        'seq': 7,
        'messageId': 'recalled-card',
        'senderId': 'bob',
        'kind': 'card',
        'body': const <String, Object?>{
          'cardType': 'demo.music',
          'title': '不应出现',
          'recalled': true,
        },
        'sentAt': now.toIso8601String(),
      },
    ]);
    runtime = await fixture.open();
  });
  tearDown(() async {
    runtime.dispose();
    await fixture.host.cleanup();
  });

  test('only an explicit cardType identifies a renderable plugin card', () {
    final card = PluginMessageCardContent.fromBody('m-1', const {
      'cardType': 'demo.music',
      'title': '示例音乐',
      'text': '安静的海浪',
    });
    expect(card?.type, 'demo.music');
    expect(card?.title, '示例音乐');
    expect(card?.text, '安静的海浪');
    expect(
      PluginMessageCardContent.fromBody('m-2', const {
        'type': 'call',
        'topic': '周末通话',
      }),
      isNull,
    );
    expect(
      PluginMessageCardContent.fromBody('m-3', const {'text': 'plain'}),
      isNull,
    );
    expect(
      PluginMessageCardContent.fromBody('m-4', const {
        'cardType': 'demo.music',
        'title': '不应出现',
        'recalled': true,
      }),
      isNull,
    );
  });

  testWidgets('registered host card renders; other cards keep their fallback', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await tester.runAsync(() => rig.install(
      buildTestPluginPackage(
        permissions: const ['ui.slot'],
        slots: const ['conversation.message.card.demo.music'],
      ),
    ));
    final installed = rig.controller.installed.single;
    final entry = installed.entries.single;
    rig.controller.slots.register(
      pluginId: entry.id,
      bundleId: installed.bundleId,
      params: const <String, Object?>{
        'slot': 'conversation.message.card.demo.music',
        'handle': 'music-card',
        'kind': 'host',
        'props': <String, Object?>{'label': '插件音乐卡片'},
      },
      policy: PluginSandboxPolicy.forEntry(
        bundleId: installed.bundleId,
        entry: entry,
      ),
      entry: entry,
    );

    tester.view.physicalSize = const Size(412, 915);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: ChatPane(model: runtime, plugins: rig.controller),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('插件音乐卡片'), findsOneWidget);
    expect(find.text('示例音乐'), findsOneWidget);
    expect(find.text('安静的海浪'), findsOneWidget);
    expect(
      find.text('[card]'),
      findsOneWidget,
      reason: 'call summary fallback',
    );
    expect(find.text('周末通话'), findsNothing);
    expect(find.text('不应出现'), findsNothing);

    await rig.controller.slots.endSession(entry.id);
    await tester.pump();
    expect(find.text('插件音乐卡片'), findsNothing);
    expect(
      find.byKey(const Key('plugin-message-card-fallback-plugin-card')),
      findsOneWidget,
    );
    expect(find.text('[card]'), findsOneWidget);
  });
}
