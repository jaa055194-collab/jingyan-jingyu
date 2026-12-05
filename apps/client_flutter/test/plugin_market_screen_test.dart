import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';

import 'plugin_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(Brightness.light),
  home: home,
);

Future<void> _pumpMarket(WidgetTester tester, PluginTestRig rig) async {
  await tester.pumpWidget(
    _app(
      PluginCenterScreen(
        controller: rig.controller,
        initialTab: PluginCenterTab.market,
      ),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

Future<void> _tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  final description = finder.toString();
  final sheet = find.byType(InspectedPluginInstallSheet);
  if (description.contains('market-install-')) {
    await _waitFor(tester, () => sheet.evaluate().isNotEmpty);
  } else if (description.contains('plugin-confirm-') ||
      description.contains('plugin-cancel-install')) {
    await _waitFor(tester, () => sheet.evaluate().isEmpty);
  } else if (description.contains('plugin-market-add-confirm') ||
      description.contains('plugin-market-remove-confirm')) {
    await _waitFor(tester, () => finder.evaluate().isEmpty);
  } else if (description.contains('plugin-market-add')) {
    await _waitFor(
      tester,
      () => find
          .byKey(const Key('plugin-market-add-confirm'))
          .evaluate()
          .isNotEmpty,
    );
  } else if (description.contains('market-remove-')) {
    await _waitFor(
      tester,
      () => find
          .byKey(const Key('plugin-market-remove-confirm'))
          .evaluate()
          .isNotEmpty,
    );
  } else {
    await tester.pumpAndSettle();
  }
}

Future<void> _tapAndExpect(
  WidgetTester tester,
  Finder action,
  Finder result,
) async {
  await tester.ensureVisible(action);
  await tester.pumpAndSettle();
  await tester.tap(action);
  await _waitFor(tester, () => result.evaluate().isNotEmpty);
}

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  await tester.runAsync(() async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!condition() && DateTime.now().isBefore(deadline)) {
      await tester.pump(const Duration(milliseconds: 16));
      await Future<void>.delayed(const Duration(milliseconds: 12));
    }
    if (!condition()) throw StateError('UI operation did not complete in 15s');
  });
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('私有市场', () {
    late PluginTestRig rig;

    setUp(() async {
      rig = PluginTestRig(memory: true);
      await rig.initialize();
      // W-7: these UI-flow fixtures use unsigned packages; explicitly opt out
      // of remote signature enforcement for this test rig only.
      rig.controller.configureTrust(trustedKeys: [], requireSignatures: false);
    });

    tearDown(() => rig.dispose());

    testWidgets('空态说明设备本地目录且不联网', (tester) async {
      await _pumpMarket(tester, rig);
      expect(find.byKey(const Key('plugin-market-empty')), findsOneWidget);
      expect(find.textContaining('不会联网'), findsWidgets);
      expect(find.textContaining('不会上传'), findsWidgets);
    });

    testWidgets('把本地插件包加入市场并保存包文件', (tester) async {
      final built = buildTestPluginPackage();
      rig.nextPick = pickedPackage(built);
      await _pumpMarket(tester, rig);

      await _tapAndSettle(tester, find.byKey(const Key('plugin-market-add')));
      expect(find.text('把插件包加入私有市场'), findsOneWidget);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-market-add-confirm')),
      );

      expect(rig.controller.marketEntries, hasLength(1));
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsOneWidget,
      );
      // 插件中心在清单之后新增了激活与信任区块，页面变长；概览计数仍在
      // 列表顶部，先滚回顶部再断言，避免依赖当前滚动位置。
      await tester.fling(
        find.byType(ListView),
        const Offset(0, 2000),
        2000,
      );
      await tester.pumpAndSettle();
      expect(find.text('已安装 0'), findsOneWidget);
      expect(find.text('市场条目 1'), findsOneWidget);
      expect(
        await rig.marketRepository.readPackage(built.sha256Hex),
        built.bytes,
      );
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('从市场安装走同一预览/确认链路', (tester) async {
      final built = buildTestPluginPackage(permissions: const ['storage']);
      await tester.runAsync(() => rig.controller.addToMarket(built.bytes));
      await _pumpMarket(tester, rig);

      await _tapAndSettle(
        tester,
        find.byKey(const Key('market-install-jingyu.demo.plugin')),
      );
      expect(find.text('安装插件'), findsOneWidget);
      expect(find.byKey(const Key('plugin-confirm-install')), findsOneWidget);
      final unsignedAck = find.byKey(const Key('plugin-unsigned-ack'));
      if (unsignedAck.evaluate().isNotEmpty) {
        await _tapAndSettle(tester, unsignedAck);
      }
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-confirm-install')),
      );

      expect(rig.controller.installed, hasLength(1));
      expect(
        rig.controller.installed.single.source,
        PluginInstallSource.market,
      );
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isTrue);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('依赖未安装的插件包仍可加入市场', (tester) async {
      final built = buildTestPluginPackage(
        extraManifest: {
          'dependencies': [
            {'id': 'jingyu.missing.entry', 'version': '^1.0.0'},
          ],
        },
      );
      rig.nextPick = pickedPackage(built);
      await _pumpMarket(tester, rig);

      await _tapAndSettle(tester, find.byKey(const Key('plugin-market-add')));
      expect(
        find.byKey(const Key('plugin-market-add-dependency-note')),
        findsOneWidget,
      );
      expect(find.textContaining('依赖尚未满足'), findsOneWidget);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-market-add-confirm')),
      );

      expect(rig.controller.marketEntries, hasLength(1));
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('市场包 sha256 被篡改时拒绝安装', (tester) async {
      final built = buildTestPluginPackage();
      await tester.runAsync(() => rig.controller.addToMarket(built.bytes));
      final repo = rig.marketRepository as InMemoryMarketPackageRepository;
      final tampered = Uint8List.fromList(built.bytes);
      tampered[tampered.length - 1] ^= 0xff;
      repo.packages[built.sha256Hex] = tampered;
      await _pumpMarket(tester, rig);

      await _tapAndExpect(
        tester,
        find.byKey(const Key('market-install-jingyu.demo.plugin')),
        find.textContaining('sha256 与市场条目不一致'),
      );
      expect(find.textContaining('sha256 与市场条目不一致'), findsOneWidget);
      expect(rig.controller.installed, isEmpty);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('市场包文件缺失时报告错误且不安装', (tester) async {
      final built = buildTestPluginPackage();
      await tester.runAsync(() => rig.controller.addToMarket(built.bytes));
      await rig.marketRepository.deletePackage(built.sha256Hex);
      await _pumpMarket(tester, rig);

      await _tapAndExpect(
        tester,
        find.byKey(const Key('market-install-jingyu.demo.plugin')),
        find.textContaining('市场包文件缺失'),
      );
      expect(find.textContaining('市场包文件缺失'), findsOneWidget);
      expect(rig.controller.installed, isEmpty);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('市场行：预发布已安装、市场正式版本可更新', (tester) async {
      await tester.runAsync(
        () => rig.install(
          buildTestPluginPackage(name: '版本测试', version: '1.0.0-alpha'),
        ),
      );
      final stable = buildTestPluginPackage(name: '版本测试', version: '1.0.0');
      await tester.runAsync(() => rig.controller.addToMarket(stable.bytes));
      await _pumpMarket(tester, rig);

      // 1.0.0-alpha < 1.0.0：市场正式版可更新。
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('market-install-jingyu.demo.plugin')),
            )
            .onPressed,
        isNotNull,
      );
    });

    testWidgets('市场行：正式版不能降级为预发布，build 参与排序', (tester) async {
      await tester.runAsync(
        () => rig.install(buildTestPluginPackage(name: '版本测试')),
      );
      final alpha = buildTestPluginPackage(
        name: '版本测试',
        version: '1.0.0-alpha',
      );
      await tester.runAsync(() => rig.controller.addToMarket(alpha.bytes));
      await _pumpMarket(tester, rig);

      // 1.0.0 > 1.0.0-alpha：市场条目更旧，不能“更新”。
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('market-install-jingyu.demo.plugin')),
            )
            .onPressed,
        isNull,
      );

      // 1.0.0+build1 > 1.0.0（build 参与 pub_semver 排序）：可更新。
      final buildNewer = buildTestPluginPackage(
        name: '版本测试',
        version: '1.0.0+build1',
      );
      await tester.runAsync(() => rig.controller.addToMarket(buildNewer.bytes));
      await _pumpMarket(tester, rig);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('market-install-jingyu.demo.plugin')),
            )
            .onPressed,
        isNotNull,
      );
    });

    testWidgets('320px 窄屏市场行与安装预览不溢出', (tester) async {
      addTearDown(() => tester.view.resetPhysicalSize());
      addTearDown(() => tester.view.resetDevicePixelRatio());
      tester.view.physicalSize = const Size(320, 720);
      tester.view.devicePixelRatio = 1;
      final built = buildTestPluginPackage(
        name: '一个名字非常非常长的插件用于验证窄屏布局不会溢出',
        permissions: const ['storage', 'chat.send', 'message.read'],
      );
      await tester.runAsync(() => rig.controller.addToMarket(built.bytes));
      rig.nextPick = pickedPackage(built);
      await _pumpMarket(tester, rig);
      expect(tester.takeException(), isNull);
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsOneWidget,
      );

      await _tapAndSettle(
        tester,
        find.byKey(const Key('market-install-jingyu.demo.plugin')),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('安装插件'), findsOneWidget);
    });

    testWidgets('移出市场删除条目与包文件', (tester) async {
      final built = buildTestPluginPackage();
      await tester.runAsync(() => rig.controller.addToMarket(built.bytes));
      await _pumpMarket(tester, rig);
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsOneWidget,
      );

      await _tapAndSettle(
        tester,
        find.byKey(const Key('market-remove-jingyu.demo.plugin')),
      );
      expect(find.text('从市场移出'), findsOneWidget);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-market-remove-confirm')),
      );

      expect(rig.controller.marketEntries, isEmpty);
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsNothing,
      );
      expect(find.byKey(const Key('plugin-market-empty')), findsOneWidget);
      await expectLater(
        rig.marketRepository.readPackage(built.sha256Hex),
        throwsA(isA<Exception>()),
      );
      await tester.pump(const Duration(seconds: 5));
    });
  });
}
