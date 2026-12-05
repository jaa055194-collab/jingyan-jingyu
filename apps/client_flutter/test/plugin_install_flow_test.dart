import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';

import 'plugin_test_support.dart';

Widget _app(Widget home) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(Brightness.light),
  home: home,
);

Future<void> _pumpCenter(WidgetTester tester, PluginTestRig rig) async {
  await tester.pumpWidget(_app(PluginCenterScreen(controller: rig.controller)));
  await tester.pumpAndSettle();
}

Future<void> _ackUnsignedPackage(WidgetTester tester) async {
  // W-7：本地未签名包必须先勾选「发布者未验证」，安装/更新按钮才可用。
  final ack = find.byKey(const Key('plugin-unsigned-ack'));
  await tester.ensureVisible(ack);
  await tester.tap(ack);
  await tester.pumpAndSettle();
}

Future<void> _tapAndSettle(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  final description = finder.toString();
  final sheet = find.byType(InspectedPluginInstallSheet);
  if (description.contains('plugin-import')) {
    await _waitFor(tester, () => sheet.evaluate().isNotEmpty);
  } else if (description.contains('plugin-confirm-') ||
      description.contains('plugin-cancel-install')) {
    // 以实际安装成功提示或弹窗关闭作为完成信号，避免 CI 上仅等待弹窗退出动画。
    await _waitFor(
      tester,
      () => sheet.evaluate().isEmpty ||
          find.textContaining('已保存插件').evaluate().isNotEmpty,
    );
  } else {
    await tester.pumpAndSettle();
  }
}

Future<void> _waitFor(WidgetTester tester, bool Function() condition) async {
  // 安装/更新/取消走真实异步与路由动画：交替 fake 帧推进与真实短延时，
  // 避免 runAsync 内只 pump 时路由退出动画不推进造成的假超时。
  final deadline = DateTime.now().add(const Duration(seconds: 30));
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
  }
  if (!condition()) throw StateError('UI operation did not complete in 30s');
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  group('插件安装流程', () {
    late PluginTestRig rig;

    setUp(() async {
      rig = PluginTestRig(memory: true);
      await rig.initialize();
    });

    tearDown(() => rig.dispose());

    testWidgets('选择包 → 预览权限 → 确认安装成功并落盘', (tester) async {
      final built = buildTestPluginPackage(permissions: const ['storage']);
      rig.nextPick = pickedPackage(built);
      await _pumpCenter(tester, rig);

      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      expect(find.text('安装插件'), findsOneWidget);
      expect(find.text('示例插件 · v1.0.0'), findsOneWidget);
      await tester.ensureVisible(find.text('插件私有存储'));
      expect(find.text('插件私有存储'), findsOneWidget);
      expect(find.text('低风险 · storage'), findsOneWidget);
      expect(find.byKey(const Key('plugin-confirm-install')), findsOneWidget);

      await _ackUnsignedPackage(tester);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-confirm-install')),
      );
      expect(rig.controller.installed, hasLength(1));
      expect(rig.controller.installed.single.bundleId, 'jingyu.demo.plugin');
      expect(await rig.packageFiles.hasPackage(built.sha256Hex), isTrue);
      expect(
        find.byKey(const Key('plugin-row-jingyu.demo.plugin')),
        findsOneWidget,
      );
      // M3：成功提示使用 bundle 名而非文件名，且不暗示插件已在运行。
      expect(find.textContaining('已保存插件：示例插件'), findsOneWidget);
      expect(find.text('已保存插件：示例插件（本地安装完成，当前平台尚未接入运行适配器）'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('非法包显示问题且确认按钮不可用', (tester) async {
      rig.nextPick = PickedPluginPackage(
        name: 'broken.jingyu-plugin',
        bytes: Uint8List.fromList([1, 2, 3, 4]),
      );
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));

      await tester.ensureVisible(find.byKey(const Key('plugin-install-error')));
      expect(find.byKey(const Key('plugin-install-error')), findsOneWidget);
      expect(find.text('插件包校验未通过'), findsOneWidget);
      final confirm = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-confirm-install')),
      );
      expect(confirm.onPressed, isNull);
      expect(rig.controller.installed, isEmpty);
    });

    testWidgets('已安装同 id 时显示更新语义、当前版本 → 新版本与新增权限', (tester) async {
      await tester.runAsync(() => rig.install(buildTestPluginPackage()));
      final v11 = buildTestPluginPackage(
        version: '1.1.0',
        permissions: const ['storage', 'chat.send'],
      );
      rig.nextPick = pickedPackage(v11);
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));

      expect(find.text('更新插件'), findsOneWidget);
      expect(find.text('当前已安装 v1.0.0 → 新版本 v1.1.0'), findsOneWidget);
      await tester.ensureVisible(
        find.byKey(const Key('plugin-new-permissions')),
      );
      expect(find.byKey(const Key('plugin-new-permissions')), findsOneWidget);
      expect(find.text('发送消息'), findsOneWidget);
      expect(find.byKey(const Key('plugin-confirm-update')), findsOneWidget);

      await _ackUnsignedPackage(tester);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-confirm-update')),
      );
      expect(rig.controller.installed.single.version, '1.1.0');
      expect(rig.controller.installed.single.grantedPermissions, {
        'storage',
        'chat.send',
      });
      expect(await rig.packageFiles.hasPackage(v11.sha256Hex), isTrue);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('更新判定：预发布低于正式版本', (tester) async {
      await tester.runAsync(
        () => rig.install(buildTestPluginPackage(version: '1.0.0-alpha')),
      );
      rig.nextPick = pickedPackage(buildTestPluginPackage(version: '1.0.0'));
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      await _ackUnsignedPackage(tester);
      expect(find.byKey(const Key('plugin-confirm-update')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('plugin-confirm-update')),
            )
            .onPressed,
        isNotNull,
      );
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-cancel-install')),
      );
    });

    testWidgets('更新判定：正式版本不能“更新”为预发布版本', (tester) async {
      await tester.runAsync(
        () => rig.install(buildTestPluginPackage(version: '1.0.0')),
      );
      rig.nextPick = pickedPackage(
        buildTestPluginPackage(version: '1.0.0-alpha'),
      );
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      expect(find.byKey(const Key('plugin-install-error')), findsOneWidget);
      expect(find.textContaining('无法更新'), findsOneWidget);
      final confirm = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-confirm-update')),
      );
      expect(confirm.onPressed, isNull);
    });

    testWidgets('更新判定：build 元数据参与 pub_semver 排序', (tester) async {
      await tester.runAsync(
        () => rig.install(buildTestPluginPackage(version: '1.0.0')),
      );

      // 1.0.0 → 1.0.0+build1 视为更新。
      rig.nextPick = pickedPackage(
        buildTestPluginPackage(version: '1.0.0+build1'),
      );
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      expect(find.byKey(const Key('plugin-confirm-update')), findsOneWidget);
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-cancel-install')),
      );

      // 1.0.0+build1 → 1.0.0+build2 视为更新。
      await tester.runAsync(
        () => rig.controller.installPackage(
          buildTestPluginPackage(version: '1.0.0+build1').bytes,
          source: PluginInstallSource.imported,
          grantedPermissions: const {'storage'},
          update: true,
        ),
      );
      rig.nextPick = pickedPackage(
        buildTestPluginPackage(version: '1.0.0+build2'),
      );
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      await _ackUnsignedPackage(tester);
      expect(find.byKey(const Key('plugin-confirm-update')), findsOneWidget);
      final confirm = tester.widget<FilledButton>(
        find.byKey(const Key('plugin-confirm-update')),
      );
      expect(confirm.onPressed, isNotNull);
    });

    testWidgets('取消预览不会安装', (tester) async {
      final built = buildTestPluginPackage();
      rig.nextPick = pickedPackage(built);
      await _pumpCenter(tester, rig);
      await _tapAndSettle(tester, find.byKey(const Key('plugin-import')));
      await _tapAndSettle(
        tester,
        find.byKey(const Key('plugin-cancel-install')),
      );
      expect(find.text('安装插件'), findsNothing);
      expect(rig.controller.installed, isEmpty);
    });
  });
}
