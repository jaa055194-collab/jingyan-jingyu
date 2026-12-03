import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';

import 'plugin_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(Brightness.light),
  home: home,
);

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

/// 详情页是最后压入的路由；用它的 ListView 滚动，避免命中路由后面的列表。
const _detailsListKey = Key('plugin-details-list');

Future<void> _scrollDetails(
  WidgetTester tester,
  Finder target, {
  double delta = -320,
}) async {
  for (var attempt = 0; attempt < 12; attempt++) {
    if (target.evaluate().isNotEmpty) {
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      return;
    }
    await tester.drag(find.byKey(_detailsListKey), Offset(0, delta));
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

void main() {
  group('PluginCenterScreen（已安装）', () {
    late PluginTestRig rig;

    setUp(() async {
      rig = PluginTestRig(memory: true);
      await rig.initialize();
    });

    tearDown(() => rig.dispose());

    testWidgets('空态显示安装入口与诚实说明', (tester) async {
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('plugin-overview')), findsOneWidget);
      expect(find.text('已安装 0'), findsOneWidget);
      expect(find.text('已启用 0'), findsOneWidget);
      expect(find.text('市场条目 0'), findsOneWidget);
      expect(find.byKey(const Key('plugin-honest-note')), findsOneWidget);
      expect(
        find.text('插件在设备本地管理；当前平台尚未接入运行适配器，启用状态不代表插件已在运行。'),
        findsOneWidget,
      );
      expect(find.byKey(const Key('plugin-installed-empty')), findsOneWidget);
      expect(
        find.byKey(const Key('plugin-installed-empty-import')),
        findsOneWidget,
      );
    });

    testWidgets('渲染真实 InstalledPluginBundle 并支持启停', (tester) async {
      await tester.runAsync(
        () => rig.install(
          buildTestPluginPackage(permissions: const ['storage', 'chat.send']),
        ),
      );
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('plugin-row-jingyu.demo.plugin')),
        findsOneWidget,
      );
      expect(find.text('示例插件'), findsOneWidget);
      expect(find.textContaining('v1.0.0'), findsWidgets);
      expect(find.text('已安装 1'), findsOneWidget);
      expect(find.text('已启用 1'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('plugin-toggle-jingyu.demo.plugin')),
      );
      await _waitFor(tester, () => !rig.manager.installed.single.enabled);
      expect(rig.manager.installed.single.enabled, isFalse);
      expect(find.text('已启用 0'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('plugin-toggle-jingyu.demo.plugin')),
      );
      await _waitFor(tester, () => rig.manager.installed.single.enabled);
      expect(rig.manager.installed.single.enabled, isTrue);
    });

    testWidgets('详情页展示权限、入口、sha256 与包文件已保存', (tester) async {
      await tester.runAsync(() => rig.install(buildTestPluginPackage()));
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('plugin-details-jingyu.demo.plugin')),
      );
      await tester.pumpAndSettle();
      expect(find.text('插件详情'), findsOneWidget);
      expect(find.text('插件私有存储'), findsOneWidget);
      expect(find.text('低风险权限'), findsOneWidget);
      await _scrollDetails(tester, find.textContaining('入口：index.html'));
      expect(find.textContaining('入口：index.html'), findsWidgets);
      await _scrollDetails(
        tester,
        find.textContaining('整包 sha256'),
        delta: 320,
      );
      expect(find.textContaining('整包 sha256'), findsOneWidget);
      expect(
        find.byKey(const Key('plugin-package-file-status')),
        findsOneWidget,
      );
      expect(find.textContaining('插件包文件已保存'), findsOneWidget);
    });

    testWidgets('卸载需确认并刷新列表', (tester) async {
      final built = buildTestPluginPackage();
      await tester.runAsync(() => rig.install(built));
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('plugin-uninstall-jingyu.demo.plugin')),
      );
      await tester.pumpAndSettle();
      expect(find.text('卸载插件'), findsOneWidget);
      await tester.tap(find.byKey(const Key('plugin-uninstall-confirm')));
      await _waitFor(tester, () => rig.controller.installed.isEmpty);
      expect(rig.controller.installed, isEmpty);
      expect(
        find.byKey(const Key('plugin-row-jingyu.demo.plugin')),
        findsNothing,
      );
      expect(find.byKey(const Key('plugin-installed-empty')), findsOneWidget);
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isFalse);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('停用被其它插件依赖的 bundle 时显示管理器拒绝原因', (tester) async {
      await tester.runAsync(
        () => rig.install(
          buildTestPluginPackage(bundleId: 'jingyu.demo.base', name: '基础插件'),
        ),
      );
      await tester.runAsync(
        () => rig.install(
          buildTestPluginPackage(
            bundleId: 'jingyu.demo.dependent',
            name: '依赖插件',
            extraManifest: {
              'dependencies': [
                {'id': 'jingyu.demo.base.main', 'version': '^1.0.0'},
              ],
            },
          ),
        ),
      );
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('plugin-toggle-jingyu.demo.base')));
      await _waitFor(
        tester,
        () => find.textContaining('无法停用').evaluate().isNotEmpty,
      );
      expect(find.textContaining('无法停用'), findsOneWidget);
      expect(
        rig.manager.installed
            .firstWhere((bundle) => bundle.bundleId == 'jingyu.demo.base')
            .enabled,
        isTrue,
      );
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('详情页启停不闪包文件缺失（缓存 hasPackageFile future）', (tester) async {
      await tester.runAsync(() => rig.install(buildTestPluginPackage()));
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('plugin-details-jingyu.demo.plugin')),
      );
      await tester.pumpAndSettle();
      final packageStatus = find.byKey(const Key('plugin-package-file-status'));
      await _scrollDetails(tester, packageStatus);
      expect(find.textContaining('插件包文件已保存'), findsOneWidget);
      final futureBefore = tester
          .widget<FutureBuilder<bool>>(
            find.byWidgetPredicate((widget) => widget is FutureBuilder<bool>),
          )
          .future;

      final toggle = find.byKey(
        const Key('plugin-details-toggle-jingyu.demo.plugin'),
      );
      await _scrollDetails(tester, toggle);
      await tester.tap(toggle);
      await _waitFor(
        tester,
        () => !rig.controller.installedBundle('jingyu.demo.plugin')!.enabled,
      );
      // 回到包文件状态：应仍是同一个 future（无 pending 帧 → 不闪“缺失”）。
      await _scrollDetails(tester, packageStatus, delta: 320);
      final futureAfter = tester
          .widget<FutureBuilder<bool>>(
            find.byWidgetPredicate((widget) => widget is FutureBuilder<bool>),
          )
          .future;
      expect(identical(futureBefore, futureAfter), isTrue);
      expect(find.textContaining('插件包文件缺失'), findsNothing);
      expect(find.textContaining('插件包文件已保存'), findsOneWidget);
      await tester.pumpAndSettle();
      expect(
        rig.controller.installedBundle('jingyu.demo.plugin')!.enabled,
        isFalse,
      );
    });

    testWidgets('loadError 时禁用导入与加入市场并保留状态不可读提示', (tester) async {
      final corrupt = PluginTestRig(
        memory: true,
        managerStore: CorruptManagerStore(),
      );
      addTearDown(corrupt.dispose);
      await corrupt.initialize();
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: corrupt.controller)),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('plugin-load-error')), findsOneWidget);
      final importButton = tester.widget<IconButton>(
        find.byKey(const Key('plugin-import')),
      );
      expect(importButton.onPressed, isNull);
      expect(find.byTooltip('状态不可读：请先修复插件状态文件，当前不会写入或覆盖'), findsWidgets);
      final emptyImport = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-installed-empty-import')),
      );
      expect(emptyImport.onPressed, isNull);

      await tester.tap(find.byKey(const Key('plugin-tab-market')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('plugin-market-load-error')), findsOneWidget);
      final addButton = tester.widget<OutlinedButton>(
        find.byKey(const Key('plugin-market-add')),
      );
      expect(addButton.onPressed, isNull);
    });

    testWidgets('未注入 picker 时导入按钮禁用并显示不可用提示', (tester) async {
      final noPicker = PluginTestRig(memory: true, allowPicker: false);
      addTearDown(noPicker.dispose);
      await noPicker.initialize();
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: noPicker.controller)),
      );
      await tester.pumpAndSettle();
      final importButton = tester.widget<IconButton>(
        find.byKey(const Key('plugin-import')),
      );
      expect(importButton.onPressed, isNull);
      expect(find.byTooltip('此设备未提供文件选择器，无法从文件安装'), findsWidgets);
      final emptyImport = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-installed-empty-import')),
      );
      expect(emptyImport.onPressed, isNull);

      await tester.tap(find.byKey(const Key('plugin-tab-market')));
      await tester.pumpAndSettle();
      final marketAdd = tester.widget<OutlinedButton>(
        find.byKey(const Key('plugin-market-add')),
      );
      expect(marketAdd.onPressed, isNull);
      expect(find.byTooltip('此设备未提供文件选择器，无法加入本机插件包'), findsOneWidget);
    });

    testWidgets('市场初始化中显示加载态而非空态', (tester) async {
      final store = BlockingMarketStore();
      final blocking = PluginTestRig(memory: true, marketStore: store);
      addTearDown(blocking.dispose);
      final initializing = blocking.controller.initialize();
      await tester.pumpWidget(
        _app(
          PluginCenterScreen(
            controller: blocking.controller,
            initialTab: PluginCenterTab.market,
          ),
        ),
      );
      await tester.pump();
      expect(find.byKey(const Key('plugin-market-loading')), findsOneWidget);
      expect(find.byKey(const Key('plugin-market-empty')), findsNothing);
      store.gate.complete(null);
      await initializing;
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('plugin-market-empty')), findsOneWidget);
    });

    testWidgets('无 controller 时显示诚实不可用状态', (tester) async {
      await tester.pumpWidget(_app(const PluginCenterScreen()));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('plugin-center-unavailable')),
        findsOneWidget,
      );
      expect(find.textContaining('本地插件目录尚未初始化'), findsOneWidget);
    });

    testWidgets('焦点区：未启用插件的主行动是启用（真实调用）', (tester) async {
      await tester.runAsync(() => rig.install(buildTestPluginPackage()));
      await tester.runAsync(
        () => rig.controller.setEnabled('jingyu.demo.plugin', false),
      );
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();

      // 焦点区是真实插件包：名字+版本、已停用状态、主行动「启用插件」。
      expect(find.byKey(const Key('plugin-overview')), findsOneWidget);
      expect(find.text('示例插件 · v1.0.0'), findsOneWidget);
      expect(find.text('已停用'), findsOneWidget);
      final action = find.byKey(const Key('plugin-focus-action'));
      expect(action, findsOneWidget);
      expect(find.text('启用插件'), findsOneWidget);
      await tester.tap(action);
      await _waitFor(tester, () => rig.manager.installed.single.enabled);
      expect(rig.manager.installed.single.enabled, isTrue);
      expect(find.text('已启用 1'), findsOneWidget);
    });

    testWidgets('焦点区：可运行时主行动是运行页面插件，启停与运行分开', (
      tester,
    ) async {
      final runtimeRig = PluginTestRig(memory: true, runtimeSupported: true);
      addTearDown(runtimeRig.dispose);
      await runtimeRig.initialize();
      await tester.runAsync(
        () => runtimeRig.install(
          buildTestPluginPackage(
            bundleId: 'jingyu.demo.notes',
            name: '便签面板',
            permissions: const ['storage', 'ui.chrome'],
            slots: const ['page.plugin'],
          ),
        ),
      );
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: runtimeRig.controller)),
      );
      await tester.pumpAndSettle();

      expect(find.text('便签面板 · v1.0.0'), findsOneWidget);
      expect(find.text('已启用'), findsOneWidget);
      expect(find.text('运行页面插件'), findsOneWidget);
      expect(find.text('运行会打开插件自己的页面。'), findsOneWidget);
    });

    testWidgets('焦点区：市场有更高版本时主行动进入市场更新', (tester) async {
      await tester.runAsync(() => rig.install(buildTestPluginPackage()));
      final newer = buildTestPluginPackage(version: '1.1.0');
      await tester.runAsync(() => rig.controller.addToMarket(newer.bytes));
      await tester.pumpWidget(
        _app(PluginCenterScreen(controller: rig.controller)),
      );
      await tester.pumpAndSettle();

      expect(find.text('查看市场更新'), findsOneWidget);
      expect(
        find.text('私有市场可更新到 v1.1.0；当前 v1.0.0。'),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const Key('plugin-focus-action')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('market-row-jingyu.demo.plugin')),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 5));
    });
  });
}
