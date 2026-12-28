import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/plugin_activation.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/plugins/plugin_activation_section.dart';

final String _sha256 = 'a' * 64;

Widget _app(Widget child) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: buildAppTheme(Brightness.light),
  home: Scaffold(body: SingleChildScrollView(child: child)),
);

final class _FakeActivationView implements PluginActivationView {
  _FakeActivationView({
    required this.activation,
    this.activationBusy = false,
    this.agentTools = const <PluginAgentTool>[],
  });

  @override
  final PluginActivationSnapshot activation;

  @override
  final bool activationBusy;

  @override
  final List<PluginAgentTool> agentTools;

  int activateCalls = 0;
  int deactivateCalls = 0;

  @override
  Future<void> activateAll() async {
    activateCalls++;
  }

  @override
  Future<void> deactivateAll() async {
    deactivateCalls++;
  }
}

PluginEntryActivationStatus _entry({
  required String pluginId,
  PluginEntryActivationKind kind = PluginEntryActivationKind.hostExtension,
  PluginActivationState state = PluginActivationState.active,
  PluginActivationIssue? issue,
  int toolCount = 0,
}) {
  return PluginEntryActivationStatus(
    pluginId: pluginId,
    runtime: PluginRuntime.dart,
    entry: 'main.dart',
    kind: kind,
    state: state,
    issue: issue,
    toolCount: toolCount,
  );
}

PluginBundleActivationStatus _bundle({
  required String bundleId,
  PluginActivationState state = PluginActivationState.active,
  PluginActivationIssue? issue,
  List<PluginEntryActivationStatus> entries =
      const <PluginEntryActivationStatus>[],
  bool enabled = true,
}) {
  return PluginBundleActivationStatus(
    bundleId: bundleId,
    sha256Hex: _sha256,
    enabled: enabled,
    state: state,
    issue: issue,
    entries: entries,
  );
}

PluginActivationSnapshot _snapshot(List<PluginBundleActivationStatus> bundles) {
  return PluginActivationSnapshot(
    bundles: bundles,
    hostDiagnostics: const <Never>[],
  );
}

PluginAgentTool _tool({
  required String name,
  required String bundleId,
  PluginAgentToolKind kind = PluginAgentToolKind.hostExtension,
}) {
  return PluginAgentTool(
    name: name,
    bundleId: bundleId,
    pluginId: '$bundleId.tool',
    kind: kind,
    description: null,
    inputSchema: const <String, Object?>{},
  );
}

void main() {
  group('PluginActivationSection 概览', () {
    testWidgets('显示激活计数、诚实说明与工具箱', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(<PluginBundleActivationStatus>[
          _bundle(
            bundleId: 'jingyu.demo.agent',
            entries: <PluginEntryActivationStatus>[
              _entry(
                pluginId: 'jingyu.demo.agent.one',
                toolCount: 2,
              ),
            ],
          ),
          _bundle(
            bundleId: 'jingyu.demo.broken',
            state: PluginActivationState.failed,
            issue: const PluginActivationIssue(
              PluginActivationIssueCode.packageMissing,
              '插件包文件缺失',
            ),
          ),
          _bundle(
            bundleId: 'jingyu.demo.page',
            state: PluginActivationState.inactive,
            entries: <PluginEntryActivationStatus>[
              _entry(
                pluginId: 'jingyu.demo.page.screen',
                kind: PluginEntryActivationKind.page,
                state: PluginActivationState.inactive,
              ),
            ],
          ),
        ]),
        agentTools: <PluginAgentTool>[
          _tool(name: 'demo_tool', bundleId: 'jingyu.demo.agent'),
          _tool(
            name: 'mcp__demo__echo',
            bundleId: 'jingyu.demo.mcp',
            kind: PluginAgentToolKind.mcp,
          ),
        ],
      );

      await tester.pumpWidget(_app(PluginActivationSection(view: view)));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('plugin-activation-section')),
        findsOneWidget,
      );
      expect(find.text('已激活 bundle 1'), findsOneWidget);
      expect(find.text('失败 1'), findsOneWidget);
      expect(find.text('page runtime 1'), findsOneWidget);
      expect(find.text('工具 2'), findsOneWidget);
      expect(
        find.byKey(const Key('plugin-activation-honest-note')),
        findsOneWidget,
      );
      final honestNote = tester
          .widget<Text>(find.byKey(const Key('plugin-activation-honest-note')))
          .data!;
      expect(honestNote, contains('当前客户端不提供模型工具调用开关'));
      expect(honestNote, contains('不代表模型已获得工具调用权限'));
      expect(honestNote, contains('page runtime'));
      expect(honestNote, isNot(contains('Agent 能力')));
      expect(honestNote, isNot(contains('设置')));
      expect(find.byKey(const Key('plugin-tool-list')), findsOneWidget);
      expect(find.text('demo_tool'), findsOneWidget);
      expect(find.text('mcp__demo__echo'), findsOneWidget);
      expect(find.text('MCP 工具'), findsOneWidget);
      expect(find.textContaining('仅在 Agent 能力开启时'), findsNothing);
      expect(find.textContaining('工具调用权限设置'), findsNothing);
      expect(find.textContaining('当前客户端不提供模型工具调用开关'), findsWidgets);
      expect(
        find.byKey(const Key('plugin-activation-error')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('plugin-activation-activate-all')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('plugin-activation-deactivate-all')),
        findsOneWidget,
      );
    });

    testWidgets('激活 / 停用回调被触发', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(const <PluginBundleActivationStatus>[]),
      );
      await tester.pumpWidget(_app(PluginActivationSection(view: view)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('plugin-activation-activate-all')));
      await tester.pump();
      expect(view.activateCalls, 1);

      await tester.tap(
        find.byKey(const Key('plugin-activation-deactivate-all')),
      );
      await tester.pump();
      expect(view.deactivateCalls, 1);
    });

    testWidgets('忙碌时显示进度并禁用批量操作', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(const <PluginBundleActivationStatus>[]),
        activationBusy: true,
      );
      await tester.pumpWidget(_app(PluginActivationSection(view: view)));
      // 忙碌指示器是循环动画，不能 pumpAndSettle。
      await tester.pump();

      expect(
        find.byKey(const Key('plugin-activation-busy')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('plugin-activation-activate-all')),
        warnIfMissed: false,
      );
      await tester.tap(
        find.byKey(const Key('plugin-activation-deactivate-all')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(view.activateCalls, 0);
      expect(view.deactivateCalls, 0);
    });

    testWidgets('没有工具时显示空的工具箱说明', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(const <PluginBundleActivationStatus>[]),
      );
      await tester.pumpWidget(_app(PluginActivationSection(view: view)));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('plugin-activation-tools-empty')),
        findsOneWidget,
      );
      expect(find.byKey(const Key('plugin-tool-list')), findsNothing);
      expect(find.text('已激活 bundle 0'), findsOneWidget);
    });
  });

  group('PluginActivationSection 单包详情', () {
    testWidgets('显示入口类型、状态与工具数量', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(<PluginBundleActivationStatus>[
          _bundle(
            bundleId: 'jingyu.demo.agent',
            entries: <PluginEntryActivationStatus>[
              _entry(pluginId: 'jingyu.demo.agent.tools', toolCount: 3),
              _entry(
                pluginId: 'jingyu.demo.agent.mcp',
                kind: PluginEntryActivationKind.mcp,
                toolCount: 1,
              ),
            ],
          ),
        ]),
      );
      await tester.pumpWidget(
        _app(
          PluginActivationSection(
            view: view,
            bundleId: 'jingyu.demo.agent',
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('plugin-activation-entry-jingyu.demo.agent.tools')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('plugin-activation-entry-jingyu.demo.agent.mcp')),
        findsOneWidget,
      );
      expect(find.text('工具 3 个'), findsOneWidget);
      expect(find.text('工具 1 个'), findsOneWidget);
      expect(find.text('Agent 扩展'), findsOneWidget);
      expect(find.text('MCP'), findsOneWidget);
      expect(find.text('已激活'), findsNWidgets(2));
      expect(find.textContaining('Agent 能力'), findsNothing);
      expect(find.textContaining('不代表模型已获得工具调用权限'), findsOneWidget);
      expect(find.textContaining('工具调用仍须经过宿主权限检查'), findsOneWidget);
      expect(
        find.byKey(const Key('plugin-activation-empty')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('plugin-activation-activate-all')),
        findsOneWidget,
      );
    });

    testWidgets('页面插件只显示 page runtime 与诚实空态', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(<PluginBundleActivationStatus>[
          _bundle(
            bundleId: 'jingyu.demo.page',
            state: PluginActivationState.inactive,
            entries: <PluginEntryActivationStatus>[
              _entry(
                pluginId: 'jingyu.demo.page.screen',
                kind: PluginEntryActivationKind.page,
                state: PluginActivationState.inactive,
              ),
            ],
          ),
        ]),
      );
      await tester.pumpWidget(
        _app(
          PluginActivationSection(view: view, bundleId: 'jingyu.demo.page'),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('页面'), findsOneWidget);
      expect(
        find.textContaining('只表示可打开的页面'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('plugin-activation-empty')),
        findsOneWidget,
      );
      expect(
        find.text('没有可激活的 Agent/MCP 入口；页面插件不等于已运行'),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('plugin-activation-activate-all')),
        findsNothing,
      );
    });

    testWidgets('失败入口显示无正文问题码与错误横幅', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(<PluginBundleActivationStatus>[
          _bundle(
            bundleId: 'jingyu.demo.broken',
            state: PluginActivationState.failed,
            issue: const PluginActivationIssue(
              PluginActivationIssueCode.factoryNotFound,
              '缺少宿主编译期可信工厂',
            ),
            entries: <PluginEntryActivationStatus>[
              _entry(
                pluginId: 'jingyu.demo.broken.agent',
                state: PluginActivationState.failed,
                issue: const PluginActivationIssue(
                  PluginActivationIssueCode.factoryNotFound,
                  '缺少宿主编译期可信工厂',
                ),
              ),
            ],
          ),
        ]),
      );
      await tester.pumpWidget(
        _app(
          PluginActivationSection(view: view, bundleId: 'jingyu.demo.broken'),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('plugin-activation-error')),
        findsOneWidget,
      );
      expect(find.text('失败'), findsOneWidget);
      expect(
        find.textContaining('缺少宿主编译期可信工厂（factoryNotFound）'),
        findsWidgets,
      );
    });

    testWidgets('未找到插件包时显示诚实空态', (tester) async {
      final _FakeActivationView view = _FakeActivationView(
        activation: _snapshot(const <PluginBundleActivationStatus>[]),
      );
      await tester.pumpWidget(
        _app(
          PluginActivationSection(view: view, bundleId: 'jingyu.demo.missing'),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('plugin-activation-empty')),
        findsOneWidget,
      );
      expect(
        find.text('没有可激活的 Agent/MCP 入口；页面插件不等于已运行'),
        findsOneWidget,
      );
      expect(find.textContaining('可能未安装'), findsOneWidget);
    });
  });
}
