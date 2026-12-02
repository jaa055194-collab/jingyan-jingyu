// Agent/MCP 生产激活 After 证据：真实 Flutter widget 渲染（非 mockup）。
//
// 合成 fixture（与 Before 完全一致，4 个已安装 bundle；After 额外真实激活）：
//   - jingyu.demo.notes   v1.2.0 已启用（webview）
//   - jingyu.demo.weather v0.9.0 已停用
//   - jingyu.demo.agent   v1.0.0 已启用（runtime: dart，宿主编译期预注册工厂，
//                          注册 agent.echo 工具）
//   - jingyu.demo.mcp     v1.0.0 已启用（runtime: declarative，mcp.json 声明一个
//                          streamable-http server "local"；传输为内存 fake）
// 另加一条设备本地信任配置（真实 Ed25519 公钥，来自 signTestPackage）。
//
// 诚实的边界：MCP 传输是内存 fake，信任存储是内存实现，截图是 widget 捕获，
// 不是真机、真实 MCP 服务器或真实发布者证明（见 docs/plugins/12-plugin-agent-mcp.md §5）。
//
// 截图：
//   after-plugin-center-412x915-light.png        插件中心顶部（与 Before 相同）
//   after-plugin-center-bottom-412x915-light.png 列表末尾：Agent/MCP 激活 + 发布者信任
//   after-plugin-details-412x915-light.png       详情页：每入口激活状态与工具数
//   after-plugin-trust-dialog-412x915-light.png  设备本地持久化信任对话框
//   after-plugin-center-1280x800-light.png       桌面宽度顶部
//
// 用法：
//   flutter test --no-pub evidence/plugin_agent_mcp_capture_test.dart \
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
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_plugin_runtime/plugin_b4.dart';
import 'package:jingyu_plugin_runtime/plugin_trust.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/plugins/plugin_details_screen.dart';

import '../test/plugin_production_test_support.dart';
import '../test/plugin_test_support.dart';

/// 内存 JSON-RPC 传输：实现 initialize / tools/list / tools/call。
final class _FakeMcpTransport implements McpTransport {
  final List<String> requests = <String>[];
  final List<Map<String, Object?>> calls = <Map<String, Object?>>[];
  bool closed = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    requests.add(method);
    switch (method) {
      case 'initialize':
        return <String, Object?>{
          'protocolVersion': mcpProtocolVersion,
          'capabilities': <String, Object?>{
            'tools': <String, Object?>{},
          },
          'serverInfo': <String, Object?>{'name': 'local', 'version': '1.0.0'},
        };
      case 'tools/list':
        return <String, Object?>{
          'tools': <Object?>[
            <String, Object?>{
              'name': 'echo',
              'description': '测试回显工具',
              'inputSchema': <String, Object?>{'type': 'object'},
            },
          ],
        };
      case 'tools/call':
        calls.add(Map<String, Object?>.unmodifiable(params));
        return <String, Object?>{
          'content': <Object?>[
            <String, Object?>{'type': 'text', 'text': 'ok'},
          ],
        };
    }
    throw const McpException(McpIssueCode.malformedResponse, '未预期的测试方法');
  }

  @override
  Future<void> notify(
    String method,
    Map<String, Object?> params, {
    required Duration timeout,
  }) async {
    requests.add(method);
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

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

/// 预注册的受信任 Host 扩展：只注册一个回显工具，包内代码不会被求值。
PluginHostExtension _agentExtension() => PluginHostExtension(
  apply: (context, config) {
    context.registerTool(
      'agent.echo',
      (input) => <String, Object?>{'echo': input['text'] ?? ''},
    );
  },
);

Set<String> _declaredPermissions(BuiltPluginPackage built) {
  final loaded = loadPluginBundle(built.bytes, platform: 'windows');
  return <String>{
    for (final entry in loaded.bundle!.entries) ...entry.permissions,
  };
}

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

  testWidgets(
    'capture plugin center, details and trust dialog after activation',
    (tester) async {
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

      // 真实 PluginManager / PrivatePluginMarket / PluginController；只把不稳定
      // 的边界（MCP 传输、信任存储、包字节与市场包仓储）换成内存实现。
      final manager = PluginManager(
        store: InMemoryPluginManagerStore(),
        platform: 'windows',
      );
      final market = PrivatePluginMarket(
        store: InMemoryPrivatePluginMarketStore(),
        platform: 'windows',
      );
      final marketRepository = InMemoryMarketPackageRepository();
      final packageFiles = InMemoryPluginPackageStore();
      final trustStore = InMemoryPluginTrustStore();
      final transport = _FakeMcpTransport();

      final controller = PluginController(
        manager: manager,
        market: market,
        packages: marketRepository,
        packageFiles: packageFiles,
        platform: 'windows',
        trustStore: trustStore,
        activationFactory: (onChanged) => PluginActivationService(
          manager: manager,
          platform: 'windows',
          readPackage: packageFiles.readPackage,
          hostExtensionResolver: PluginHostExtensionCatalog(
            <String, PluginHostExtension>{
              'jingyu.demo.agent/jingyu.demo.agent.main/main.dart':
                  _agentExtension(),
            },
          ).resolve,
          mcpTransportFactory: (_) async => transport,
          policy: const PluginActivationPolicy(
            grantedScopes: <String>{
              'host.service',
              'agent.tool',
              'agent.systemPrompt',
              'agent.sessionProjection',
              'agent.event',
              'agent.command',
              'mcp',
            },
          ),
          onChanged: (_) => onChanged(),
        ),
      );
      addTearDown(controller.dispose);

      Future<void> installOrFail(BuiltPluginPackage built) async {
        final outcome = await controller.installPackage(
          built.bytes,
          source: PluginInstallSource.imported,
          grantedPermissions: _declaredPermissions(built),
          expectedSha256Hex: built.sha256Hex,
        );
        if (!outcome.ok) {
          throw StateError('测试安装失败：${outcome.issue?.message}');
        }
      }

      final notesPackage = buildTestPluginPackage(
        bundleId: 'jingyu.demo.notes',
        name: '便签面板',
        version: '1.2.0',
        permissions: const ['storage', 'ui.slot'],
        slots: const ['settings.section', 'chat.sidebar'],
      );
      final weatherPackage = buildTestPluginPackage(
        bundleId: 'jingyu.demo.weather',
        name: '天气贴纸',
        version: '0.9.0',
        permissions: const ['chat.read'],
      );
      final agentPackage = _dartAgentPackage();
      final mcpPackage = _mcpPackage();

      await installOrFail(notesPackage);
      await installOrFail(weatherPackage);
      await installOrFail(agentPackage);
      await installOrFail(mcpPackage);
      await controller.setEnabled('jingyu.demo.weather', false);
      await controller.initialize();
      // 设备本地信任配置：真实 Ed25519 公钥（32 字节），持久化到内存 trust store。
      final signature = await signTestPackage(
        notesPackage.bytes,
        'jingyu.demo.notes',
        '1.2.0',
      );
      final saved = await controller.saveTrust(
        trustedPublicKeys: <List<int>>[signature.key.publicKeyBytes],
        requireSignatures: false,
      );
      if (!saved.ok) {
        throw StateError('测试信任配置保存失败：${saved.message}');
      }

      // 激活状态必须先真实成立，截图才有意义。
      final agentStatus = controller.activation.forBundle('jingyu.demo.agent');
      expect(agentStatus, isNotNull);
      expect(agentStatus!.state, PluginActivationState.active);
      expect(agentStatus.toolCount, 1);
      final mcpStatus = controller.activation.forBundle('jingyu.demo.mcp');
      expect(mcpStatus, isNotNull);
      expect(mcpStatus!.state, PluginActivationState.active);
      expect(mcpStatus.toolCount, 1);
      expect(
        controller.agentTools.map((tool) => tool.name).toSet(),
        <String>{'agent.echo', 'mcp__local__echo'},
      );
      expect(
        controller.installedBundle('jingyu.demo.weather')?.enabled,
        isFalse,
      );
      expect(controller.trust.trustedPublicKeys, hasLength(1));
      expect(
        transport.requests,
        containsAll(<String>['initialize', 'tools/list']),
      );

      final boundary = GlobalKey();

      Future<void> pumpScene(Widget child, Size size) async {
        // 先清空旧树：MaterialApp 复用 Navigator 时，上一场景的对话框路由会留在
        // Overlay 里，导致下一张截图被对话框盖住。
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        tester.view.physicalSize = size;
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
            boundary.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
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
        key: const ValueKey('after-center'),
        controller: controller,
      );

      // 1) 插件中心顶部：与 Before 相同的列表，不显示激活/信任区块。
      await pumpScene(center(), const Size(412, 915));
      await savePng('after-plugin-center-412x915-light.png');

      // 2) 列表末尾：Agent/MCP 激活区块与发布者信任区块都在这里。
      await pumpScene(center(), const Size(412, 915));
      await scrollListToEnd();
      expect(
        find.byKey(const Key('plugin-activation-section')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('plugin-trust-section')), findsOneWidget);
      await savePng('after-plugin-center-bottom-412x915-light.png');

      // 3) 信任对话框：从发布者信任区块打开；对话框在 MaterialApp 的 Overlay
      //    里，因此捕获边界必须包住整个 MaterialApp（上面的 pumpScene 已如此）。
      await tester.ensureVisible(
        find.byKey(const Key('plugin-trust-configure')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('plugin-trust-configure')));
      await tester.pumpAndSettle();
      expect(find.text('发布者信任设置'), findsOneWidget);
      expect(find.textContaining('配置保存在本设备'), findsWidgets);
      await savePng('after-plugin-trust-dialog-412x915-light.png');

      // 4) 详情页：与 Before 锚定同一个“插件行与入口”标题，After 在其下方新增
      //    “Agent 与 MCP 激活”，显示每个入口的状态与工具数。
      await pumpScene(
        PluginDetailsScreen(
          key: const ValueKey('after-details'),
          controller: controller,
          bundleId: 'jingyu.demo.agent',
        ),
        const Size(412, 915),
      );
      // 详情页里有多个 Scrollable，直接按标题 ensureVisible，避免 scrollUntilVisible
      // 默认 find.byType(Scrollable) 匹配到多个元素。
      expect(find.text('插件行与入口'), findsOneWidget);
      await tester.ensureVisible(find.text('插件行与入口'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('plugin-activation-section')),
        findsOneWidget,
      );
      expect(find.text('Agent 扩展'), findsWidgets);
      await savePng('after-plugin-details-412x915-light.png');

      // 5) 桌面宽度顶部。
      await pumpScene(center(), const Size(1280, 800));
      await savePng('after-plugin-center-1280x800-light.png');
    },
  );
}