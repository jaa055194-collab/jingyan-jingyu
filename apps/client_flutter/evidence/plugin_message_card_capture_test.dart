import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';

import '../test/plugin_test_support.dart';
import '../test/support/message_actions_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late MessageActionsFixture fixture;
  late ClientRuntime runtime;

  setUp(() async {
    fixture = await MessageActionsFixture.create();
    fixture.rows.add(<String, Object?>{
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
      'sentAt': DateTime.now().toUtc().toIso8601String(),
    });
    runtime = await fixture.open();
  });
  tearDown(() async {
    runtime.dispose();
    await fixture.host.cleanup();
  });

  testWidgets('capture dynamic message card before and after', (tester) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (output.isEmpty) return;
    for (final (family, path) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(path).readAsBytesSync();
      await (FontLoader(family)..addFont(Future.value(ByteData.sublistView(data)))).load();
    }
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await tester.runAsync(() => rig.install(buildTestPluginPackage(
      permissions: const ['ui.slot'],
      slots: const ['conversation.message.card.demo.music'],
    )));
    final installed = rig.controller.installed.single;
    final entry = installed.entries.single;
    try {
      rig.controller.slots.register(
        pluginId: entry.id,
        bundleId: installed.bundleId,
        params: const <String, Object?>{
          'slot': 'conversation.message.card.demo.music',
          'handle': 'music-card',
          'kind': 'host',
          'props': <String, Object?>{'label': '插件音乐卡片'},
        },
        policy: PluginSandboxPolicy.forEntry(bundleId: installed.bundleId, entry: entry),
        entry: entry,
      );
    } on ArgumentError {
      // The real baseline rejects the dynamic slot and keeps its [card] fallback.
    }
    final boundary = GlobalKey();
    for (final size in const [Size(412, 915), Size(1280, 800)]) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: RepaintBoundary(
          key: boundary,
          child: Scaffold(body: ChatPane(model: runtime, plugins: rig.controller)),
        ),
      ));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.takeException(), isNull);
      final paint = boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = (await tester.runAsync(() async {
        final image = await paint.toImage();
        try {
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      }))!;
      final name = '${size.width.toInt()}x${size.height.toInt()}-light.png';
      File('$output/message-card-$name')
        ..createSync(recursive: true)
        ..writeAsBytesSync(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
      // ignore: avoid_print
      print('CAPTURE_PNG message-card-$name');
    }
    tester.view.resetPhysicalSize();
    tester.view.resetDevicePixelRatio();
  });
}
