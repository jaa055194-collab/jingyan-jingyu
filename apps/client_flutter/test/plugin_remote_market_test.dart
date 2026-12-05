import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_market_screen.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';
import 'package:client_flutter/features/plugins/plugin_remote_market_pane.dart';
import 'package:client_flutter/ui/jy_interaction.dart';
import 'package:jingyu_plugin_runtime/plugin_ecosystem.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_production_test_support.dart';
import 'plugin_test_support.dart';

void main() {
  testWidgets(
    'remote index is explicit, uses real package facts, and disables cleanly',
    (tester) async {
      final built = buildTestPluginPackage(
        bundleId: 'jingyu.demo.remote',
        name: '真实插件',
      );
      final indexUri = Uri.parse('https://market.example/index.json');
      final packageUri = Uri.parse(
        'https://market.example/remote.jingyu-plugin',
      );
      final transport = FakePluginTransport({
        packageUri.toString(): built.bytes,
      });
      transport.addJson(indexUri, <String, Object?>{
        'schemaVersion': 1,
        'entries': <Object?>[
          <String, Object?>{
            'bundleId': 'jingyu.demo.remote',
            'name': '索引假名称',
            'publisher': '索引自报发布者',
            'version': '1.0.0',
            'source': packageUri.toString(),
            'sha256': built.sha256Hex,
            'platforms': ['android'],
            'permissions': ['chat.send'],
          },
        ],
      });
      final rig = PluginTestRig(memory: true, httpTransport: transport);
      addTearDown(rig.dispose);
      await rig.initialize();
      // W-7: this fixture exercises the unsigned remote flow deliberately.
      rig.controller.configureTrust(trustedKeys: [], requireSignatures: false);
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: SingleChildScrollView(
              child: PluginMarketPane(controller: rig.controller),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('远程索引（已关闭）'), findsOneWidget);
      expect(transport.requests, isEmpty);

      await tester.tap(find.byTooltip('展开远程索引'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plugin-remote-configure')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('plugin-remote-uri')),
        indexUri.toString(),
      );
      await tester.tap(find.byKey(const Key('plugin-remote-enable')));
      await tester.pumpAndSettle();

      expect(find.text('索引假名称 · v1.0.0'), findsOneWidget);
      expect(find.textContaining('索引自报发布者'), findsOneWidget);
      await tester.tap(
        find.byKey(const Key('plugin-remote-install-jingyu.demo.remote')),
      );
      await tester.pumpAndSettle();
      expect(find.text('真实插件 · v1.0.0'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(InspectedPluginInstallSheet),
          matching: find.text('索引假名称 · v1.0.0'),
        ),
        findsNothing,
      );
      expect(find.textContaining('插件私有存储'), findsOneWidget);
      expect(rig.manager.installed, isEmpty);

      await tester.ensureVisible(find.byKey(const Key('plugin-unsigned-ack')));
      await tester.tap(find.byKey(const Key('plugin-unsigned-ack')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('plugin-confirm-install')),
      );
      await tester.tap(find.byKey(const Key('plugin-confirm-install')));
      await tester.pumpAndSettle();
      expect(rig.manager.installed.single.source, PluginInstallSource.market);
      expect(await rig.packageFiles.readPackage(built.sha256Hex), built.bytes);

      await tester.ensureVisible(
        find.byKey(const Key('plugin-remote-disable')),
      );
      await tester.tap(find.byKey(const Key('plugin-remote-disable')));
      await tester.pumpAndSettle();
      expect(find.text('远程索引（已关闭）'), findsOneWidget);
      expect(
        find.byKey(const Key('plugin-remote-row-jingyu.demo.remote')),
        findsNothing,
      );
    },
  );

  testWidgets('remote disclosure uses the shared expansion motion', (
    tester,
  ) async {
    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: PluginRemoteMarketPane(controller: rig.controller),
        ),
      ),
    );
    expect(find.byType(JyExpand), findsOneWidget);
    expect(tester.widget<JyExpand>(find.byType(JyExpand)).expanded, isFalse);

    await tester.tap(find.byTooltip('展开远程索引'));
    await tester.pump();
    expect(tester.widget<JyExpand>(find.byType(JyExpand)).expanded, isTrue);
    await tester.pump(const Duration(milliseconds: 40));
    final opacity = tester.widget<Opacity>(
      find.descendant(
        of: find.byType(JyExpand),
        matching: find.byType(Opacity),
      ),
    );
    expect(opacity.opacity, inExclusiveRange(0, 1));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('plugin-remote-configure')), findsOneWidget);
  });

  testWidgets('disabling during an in-flight search drops the late result', (
    tester,
  ) async {
    final transport = FakePluginTransport();
    final rig = PluginTestRig(memory: true, httpTransport: transport);
    addTearDown(rig.dispose);
    await rig.initialize();
    final indexUri = Uri.parse('https://market.example/index.json');
    rig.controller.configureRemoteIndex(indexUri, true);
    final gate = Completer<void>();
    transport.onGet = (uri) async {
      await gate.future;
      return PluginHttpResponse(
        statusCode: 200,
        bytes: utf8.encode(
          jsonEncode(const {'schemaVersion': 1, 'entries': <Object?>[]}),
        ),
      );
    };
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: Scaffold(
          body: PluginRemoteMarketPane(controller: rig.controller),
        ),
      ),
    );
    await tester.tap(find.byTooltip('展开远程索引'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('plugin-remote-search')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('plugin-remote-disable')));
    gate.complete();
    await tester.pumpAndSettle();

    expect(find.text('远程索引（已关闭）'), findsOneWidget);
    expect(find.byKey(const Key('plugin-remote-error')), findsNothing);
    expect(find.byType(InspectedPluginInstallSheet), findsNothing);
    expect(rig.manager.installed, isEmpty);
  });
}
