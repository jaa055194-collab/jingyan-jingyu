// Agent/MCP 生产激活 Before 证据：在基线 main 树上渲染插件中心、详情页与旧版信任对话框。
//
// 本文件刻意只依赖基线已存在的 API（PluginTestRig / PluginCenterScreen /
// PluginDetailsScreen / PluginRemoteMarketPane / app_theme），因此它能原样在基线
// 工作树（`git worktree add PRIVATE_LOCAL_PATH_6 e29c746`）与本分支编译运行。
//
// 合成 fixture 与 After 完全一致（4 个已安装 bundle；基线只安装，不会激活 Agent/MCP）：
//   - jingyu.demo.notes   v1.2.0 已启用（webview）
//   - jingyu.demo.weather v0.9.0 已停用
//   - jingyu.demo.agent   v1.0.0 已启用（runtime: dart，entry main.dart，
//                          permissions ['agent.tool']）
//   - jingyu.demo.mcp     v1.0.0 已启用（runtime: declarative，entry mcp.json，
//                          permissions ['mcp']，network host-gateway，
//                          一个 streamable-http server "local"）
// 视口 412x915、浅色主题、DPR 1、textScale 1。
//
// 截图：
//   before-plugin-center-412x915-light.png        插件中心顶部
//   before-plugin-center-bottom-412x915-light.png 插件中心列表末尾（基线没有激活/信任区块）
//   before-plugin-details-412x915-light.png       详情页（插件行与入口区域）
//   before-plugin-trust-dialog-412x915-light.png  旧版“仅本次会话”信任对话框
//
// 用法：
//   flutter test --no-pub evidence/plugin_agent_mcp_before_capture_test.dart \
//     --dart-define=CAPTURE_OUT=<abs dir> \
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_details_screen.dart';
import 'package:client_flutter/features/plugins/plugin_remote_market_pane.dart';

import '../test/plugin_test_support.dart';

BuiltPluginPackage _dartAgentPackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': 'jingyu.demo.agent',
    'name': '示例智能体',
    'version': '1.0.0',
    'apiVersion': pluginApiVersion,
    'type': 'bundle',
    'platforms': const <String>['android', 'windows'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.agent.main',
        'runtime': 'dart',
        'entry': 'main.dart',
        'permissions': <String>['agent.tool'],
      },
    ],
  },
  files: <String, List<int>>{
    'main.dart': utf8.encode('// 只作为入口声明，不会被求值或加载\n'),
  },
);

BuiltPluginPackage _mcpPackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': 'jingyu.demo.mcp',
    'name': '本地 MCP 工具',
    'version': '1.0.0',
    'apiVersion': pluginApiVersion,
    'type': 'bundle',
    'platforms': const <String>['android', 'windows'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.mcp.server',
        'runtime': 'declarative',
        'entry': 'mcp.json',
        'permissions': <String>['mcp'],
        'network': 'host-gateway',
      },
    ],
  },
  files: <String, List<int>>{
    'mcp.json': utf8.encode(
      jsonEncode(<String, Object?>{
        'mcpServers': <String, Object?>{
          'local': <String, Object?>{
            'type': 'streamable-http',
            'url': 'https://mcp.example.test/mcp',
          },
        },
      }),
    ),
  },
);

/// 截图用主题：与 `buildAppTheme` 相同，只把对话框标题/正文的字族钉到已加载的
/// CJK 字体。
///
/// `flutter_tester` 的默认测试字体没有中文字形，而生产里由系统默认字体渲染中文；
/// 不钉住时对话框的标题与无样式正文会出现缺字方块（仅影响截图，不改变应用主题）。
ThemeData _captureTheme() {
  final ThemeData base = buildAppTheme(Brightness.light);
  final DialogThemeData dialog = base.dialogTheme;
  return base.copyWith(
    dialogTheme: dialog.copyWith(
      titleTextStyle: dialog.titleTextStyle?.copyWith(fontFamily: 'Roboto'),
      contentTextStyle: dialog.contentTextStyle?.copyWith(fontFamily: 'Roboto'),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture baseline plugin center, details and trust dialog', (
    tester,
  ) async {
    const output = String.fromEnvironment('CAPTURE_OUT');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (output.isEmpty) {
      // Plain `flutter test` runs report a skip rather than failing.
      return;
    }
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');
    for (final (family, font) in [
      ('Ahem', cjk),
      ('Roboto', cjk),
      ('FlutterTest', cjk),
      ('MaterialIcons', icons),
    ]) {
      final data = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(data)))).load();
    }
    addTearDown(() => tester.view.resetPhysicalSize());
    addTearDown(() => tester.view.resetDevicePixelRatio());
    addTearDown(
      () => tester.platformDispatcher.clearTextScaleFactorTestValue(),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    tester.view.devicePixelRatio = 1;

    final rig = PluginTestRig(memory: true);
    addTearDown(rig.dispose);
    await rig.initialize();
    await rig.install(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.notes',
        name: '便签面板',
        version: '1.2.0',
        permissions: const ['storage', 'ui.slot'],
        slots: const ['settings.section', 'chat.sidebar'],
      ),
    );
    await rig.install(
      buildTestPluginPackage(
        bundleId: 'jingyu.demo.weather',
        name: '天气贴纸',
        version: '0.9.0',
        permissions: const ['chat.read'],
      ),
    );
    await rig.install(_dartAgentPackage());
    await rig.install(_mcpPackage());
    await rig.controller.setEnabled('jingyu.demo.weather', false);
    expect(rig.controller.installed, hasLength(4));
    expect(
      rig.controller.installedBundle('jingyu.demo.notes')?.enabled,
      isTrue,
    );
    expect(
      rig.controller.installedBundle('jingyu.demo.weather')?.enabled,
      isFalse,
    );
    expect(
      rig.controller.installedBundle('jingyu.demo.agent')?.enabled,
      isTrue,
    );
    expect(rig.controller.installedBundle('jingyu.demo.mcp')?.enabled, isTrue);

    final boundary = GlobalKey();

    Future<void> pumpScene(Widget child) async {
      // 先清空旧树：MaterialApp 复用 Navigator 时，上一场景的对话框路由会留在
      // Overlay 里，导致下一张截图被对话框盖住。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      tester.view.physicalSize = const Size(412, 915);
      await tester.pumpWidget(
        RepaintBoundary(
          key: boundary,
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: _captureTheme(),
            home: Scaffold(body: SafeArea(child: child)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    Future<void> scrollListToEnd() async {
      await tester.drag(
        find.byType(ListView).first,
        const Offset(0, -3000),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
    }

    Future<void> savePng(String name) async {
      final paint =
          boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final bytes = (await tester.runAsync(() async {
        final image = await paint.toImage();
        try {
          return await image.toByteData(format: ui.ImageByteFormat.png);
        } finally {
          image.dispose();
        }
      }))!;
      final file = File('$output/$name');
      file.writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
      // ignore: avoid_print
      print('CAPTURE_PNG ${file.uri.pathSegments.last}');
    }

    Widget center() => PluginCenterScreen(
      key: const ValueKey('before-center'),
      controller: rig.controller,
    );

    // 1) 插件中心顶部。
    await pumpScene(center());
    await savePng('before-plugin-center-412x915-light.png');

    // 2) 插件中心列表末尾：基线没有 Agent/MCP 激活与发布者信任区块。
    await pumpScene(center());
    await scrollListToEnd();
    await savePng('before-plugin-center-bottom-412x915-light.png');

    // 3) 详情页：滚动到“插件行与入口”区域。
    await pumpScene(
      PluginDetailsScreen(
        key: const ValueKey('before-details'),
        controller: rig.controller,
        bundleId: 'jingyu.demo.agent',
      ),
    );
    // 详情页里有多个 Scrollable，直接按标题 ensureVisible，避免 scrollUntilVisible
    // 默认 find.byType(Scrollable) 匹配到多个元素。
    expect(find.text('插件行与入口'), findsOneWidget);
    await tester.ensureVisible(find.text('插件行与入口'));
    await tester.pumpAndSettle();
    await savePng('before-plugin-details-412x915-light.png');

    // 4) 旧版信任对话框：入口在远程索引面板里，标题与按钮都写着“仅本次会话”。
    await pumpScene(
      SingleChildScrollView(
        child: PluginRemoteMarketPane(controller: rig.controller),
      ),
    );
    await tester.tap(find.byTooltip('展开远程索引'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('plugin-trust-configure')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('plugin-trust-configure')));
    await tester.pumpAndSettle();
    expect(find.text('发布者信任设置（仅本次会话）'), findsOneWidget);
    expect(find.text('保存本次信任配置'), findsOneWidget);
    await savePng('before-plugin-trust-dialog-412x915-light.png');
  });
}