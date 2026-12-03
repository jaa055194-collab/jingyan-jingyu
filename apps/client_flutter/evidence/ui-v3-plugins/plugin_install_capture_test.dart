// v3 plugin install/config/slot screenshot harness (ticket
// ui-v3-visual-9380e4052f1b, batch 5: install, config generation and host
// slots).
//
// Renders the real shell and the real plugin install/config/slot pages from
// in-memory fakes into PNG files. These are harness renders, not native-window
// or live-host evidence. Nothing runs unless CAPTURE_OUT is set, so a plain
// `flutter test` of this file reports one skipped test. Environment variables:
//
// * CAPTURE_OUT: absolute output directory (required).
// * CAPTURE_SCENARIO: a scenario name, a comma-separated list, or `all`.
// * CAPTURE_THEME: `light`, `dark` or `both` (the default).
// * CAPTURE_SIZE: `390x844`, `1280x960` or `both` (the default).
//
// Each render is written as `<scenario>-<size>-<theme>.png` at device pixel
// ratio 1 and reported on a `CAPTURE_PNG` line. Framework errors do not fail
// a render; each is printed on a `CAPTURE_EXCEPTION` line.
//
// The same file compiles on the pre-change baseline (0505668, after batch 4)
// and on the batch-5 branch: it uses WhaleChatApp, ClientRuntime, the real
// PluginController/PluginRuntimeController types and the existing widget test
// fixtures (real in-memory manager/stores). No network, no real host, no real
// WebView: on Windows the plugin page renders its honest unsupported state.
//
// Fonts: the app's FontManifest.json supplies the icon fonts under their own
// family names. msyh.ttc from the Windows fonts folder stands in for Ahem,
// Roboto, FlutterTest and every other family the rendered text asks for (the
// page is rendered again after a new family is registered), so Chinese text
// renders as on Windows; emoji families get seguiemj.ttf.

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/plugins/plugin_config_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/plugins/plugin_inspected_install_sheet.dart';
import 'package:client_flutter/features/plugins/plugin_page_screen.dart';
import 'package:client_flutter/features/plugins/plugin_production_service.dart'
    show PluginPreparedInstallation;
import 'package:client_flutter/features/plugins/plugin_runtime_controller.dart';
import 'package:client_flutter/features/plugins/plugin_slot_view.dart';

import '../../test/plugin_test_support.dart';

const _imageKey = Key('ui-v3-plugin-capture');

/// Viewports by name; renders use device pixel ratio 1.
const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

/// One state of the app: [build] makes the model, the app is pumped with it
/// and settled, then [act] (if given) drives the app and it settles again.
class CaptureScenario {
  const CaptureScenario(
    this.name,
    this.build, [
    this.act,
    this.sizes = const ['390x844', '1280x960'],
    this.themes = const ['light', 'dark'],
  ]);

  final String name;
  final CaptureModel Function() build;
  final Future<void> Function(WidgetTester tester, CaptureModel model)? act;

  /// Viewports this scenario is rendered at; the default is all of them.
  final Iterable<String> sizes;

  /// Themes this scenario is rendered in; the default is both.
  final Iterable<String> themes;
}

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<CaptureScenario> captureScenarios = [
  // 安装/更新第 2 步：看懂影响（权限短句、风险、新增权限）。
  CaptureScenario('install-review', _model, _openInstallReview),
  // 技术详情展开：id/sha256/来源/入口折叠区。
  CaptureScenario('install-technical', _model, _openInstallTechnical, const [
    '390x844',
  ]),
  // 非法包：校验未通过，确认按钮禁用。
  CaptureScenario('install-invalid', _model, _openInstallInvalid, const [
    '390x844',
  ]),
  // 更新：当前版本 → 新版本与新增权限。
  CaptureScenario('install-update', _model, _openInstallUpdate, const [
    '390x844',
  ]),
  // 第 3 步：真实安装进行中。
  CaptureScenario('install-saving', _model, _openInstallSaving, const [
    '390x844',
  ]),
  // 第 3 步：安装失败的原因与重试。
  CaptureScenario('install-error', _model, _openInstallError, const [
    '390x844',
  ]),
  // 配置生成：步进器/滑块/分段/下拉/开关/文本。
  CaptureScenario('config-controls', _model, _openConfig),
  // 配置生成：chip 输入与 JSON 对象区。
  CaptureScenario('config-chips', _model, _openConfigChips, const ['390x844']),
  // 配置校验失败：字段错误 + 当前页反馈。
  CaptureScenario('config-error', _model, _openConfigError, const ['390x844']),
  // 未保存离开保护由 widget 测试覆盖（harness 的字体替换对 AlertDialog
  // 标题/正文不可靠，不据此做对话框截图）。
  // 槽位：真实启动进行中。
  CaptureScenario('slot-loading', _model, _openSlotLoading, const ['390x844']),
  // 槽位：启动失败的原因与重试。
  CaptureScenario('slot-error', _model, _openSlotError, const ['390x844']),
  // 槽位：未接入运行适配器的静态状态。
  CaptureScenario('slot-unavailable', _model, _openSlotUnavailable, const [
    '390x844',
  ]),
  // 槽位为空：不占位、不顶跳。
  CaptureScenario('slot-empty', _model, _openSlotEmpty, const ['390x844']),
  // 插件页面：非 Android 平台的诚实静态状态 + 宿主来源标识。
  CaptureScenario('page-unsupported', _model, _openPageUnsupported),
  // 200% 字号。
  CaptureScenario(
    'config-large',
    () => _model(fontScale: 2),
    _openConfig,
    const ['390x844'],
  ),
  // 减少动效。
  CaptureScenario(
    'config-reduced',
    () => _model(reduceMotion: true),
    _openConfig,
    const ['390x844'],
  ),
  CaptureScenario(
    'install-large',
    () => _model(fontScale: 2),
    _openInstallReview,
    const ['390x844'],
  ),
  CaptureScenario(
    'install-reduced',
    () => _model(reduceMotion: true),
    _openInstallReview,
    const ['390x844'],
  ),
];

CaptureModel _model({double fontScale = 1, bool reduceMotion = false}) =>
    CaptureModel(fontScale: fontScale, reduceMotion: reduceMotion);

/// A signed-in runtime with fixed preferences. Nothing touches real storage or
/// the network; the plugin fakes below are all in-memory.
class CaptureModel extends ClientRuntime {
  CaptureModel({
    this.fontScale = 1,
    this.reduceMotion = false,
    this.themeMode = ThemeMode.light,
  });

  @override
  double fontScale;

  @override
  bool reduceMotion;

  @override
  ThemeMode themeMode;

  final Object _session = Object();
  final Object _unlocked = Object();

  @override
  bool get ready => true;

  @override
  bool get onboarded => true;

  @override
  bool get chatEntered => true;

  @override
  bool get online => true;

  @override
  String? get connectedAccountId => 'capture-owner';

  @override
  Object? get ownAiSessionContext => _session;

  @override
  Object? get ownAiDirectContext => _unlocked;
}

// ---- 插件 fake 装配 ---------------------------------------------------------

final List<PluginTestRig> _rigs = <PluginTestRig>[];
final List<PluginController> _extraControllers = <PluginController>[];

Future<PluginTestRig> _rig({bool runtimeSupported = false}) async {
  final rig = PluginTestRig(memory: true, runtimeSupported: runtimeSupported);
  _rigs.add(rig);
  await rig.initialize();
  return rig;
}

/// 写入永远挂起：用于“安装进行中”截图；不创建计时器。
class _HangingPackageStore extends InMemoryPluginPackageStore {
  final Completer<void> gate = Completer<void>();

  @override
  Future<void> writePackage(String sha256Hex, Uint8List bytes) => gate.future;
}

/// 状态保存失败：用于安装失败截图（包字节存储保持正常，使失败可复现）。
class _FailingManagerStore extends InMemoryPluginManagerStore {
  @override
  Future<void> save(PluginManagerState state) async {
    throw const FileSystemException('模拟插件状态保存失败（证据 fixture）');
  }
}

/// 启动永远挂起的页面运行时：用于槽位“加载中”截图。
class _HangingRuntime extends PluginRuntimeController {
  _HangingRuntime({
    required super.manager,
    required super.packages,
    required super.stagingRoot,
    required super.platform,
  }) : super(supportedOverride: true);

  @override
  Future<PluginLaunchResult> prepareSlot(PluginSlotRegistration registration) =>
      Completer<PluginLaunchResult>().future;
}

BuiltPluginPackage _configurablePackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': 'jingyu.demo.config',
    'name': '配置示例',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const ['android', 'windows'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.config.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['config'],
        'configSchema': 'config.schema.json',
      },
    ],
  },
  files: <String, List<int>>{
    'index.html': utf8.encode('<html></html>'),
    'config.schema.json': utf8.encode(
      jsonEncode(<String, Object?>{
        'type': 'object',
        'required': const <String>['greeting'],
        'properties': <String, Object?>{
          'greeting': <String, Object?>{
            'type': 'string',
            'title': '问候语',
            'default': '你好',
            'minLength': 1,
          },
          'limit': <String, Object?>{
            'type': 'integer',
            'title': '次数',
            'default': 1,
            'minimum': 0,
            'maximum': 3,
          },
          'volume': <String, Object?>{
            'type': 'number',
            'title': '音量',
            'default': 1,
            'minimum': 0,
            'maximum': 2,
          },
          'mode': <String, Object?>{
            'type': 'string',
            'title': '模式',
            'default': 'quiet',
            'enum': const <String>['quiet', 'loud'],
          },
          'region': <String, Object?>{
            'type': 'string',
            'title': '地区',
            'default': 'local',
            'enum': const <String>['local', 'east', 'west', 'north', 'south'],
          },
          'enabled': <String, Object?>{
            'type': 'boolean',
            'title': '启用问候',
            'default': true,
          },
          'tags': <String, Object?>{
            'type': 'array',
            'title': '标签集合',
            'default': const <String>['笔记', '提醒'],
            'items': const <String, Object?>{'type': 'string'},
          },
          'channels': <String, Object?>{
            'type': 'array',
            'title': '订阅频道',
            'default': const <String>['chat'],
            'items': <String, Object?>{
              'type': 'string',
              'enum': const <String>['chat', 'world'],
            },
          },
          'advanced': <String, Object?>{
            'type': 'object',
            'title': '高级 JSON',
            'default': const <String, Object?>{'theme': 'light'},
          },
        },
      }),
    ),
  },
);

// ---- 安装面板 ---------------------------------------------------------------

Future<void> _openSheet(
  WidgetTester tester,
  PluginTestRig rig,
  PluginPreparedInstallation prepared,
) async {
  final scaffold = find.byType(Scaffold);
  unawaited(
    showInspectedPluginInstallSheet(
      context: tester.element(scaffold.first),
      controller: rig.controller,
      prepared: prepared,
    ),
  );
  await _settle(tester);
}

Future<void> _openInstallReview(WidgetTester tester, CaptureModel model) async {
  final rig = await _rig();
  final built = buildTestPluginPackage(
    permissions: const ['storage', 'chat.send', 'ui.slot'],
    slots: const ['settings.section', 'conversation.composer.dock'],
  );
  final prepared = await rig.controller.production.inspectLocal(built.bytes);
  await _openSheet(tester, rig, prepared);
}

Future<void> _openInstallTechnical(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _openInstallReview(tester, model);
  await _tapKey(tester, 'plugin-technical-toggle');
  await _ensureKey(tester, 'plugin-technical-toggle');
}

Future<void> _openInstallInvalid(
  WidgetTester tester,
  CaptureModel model,
) async {
  final rig = await _rig();
  final prepared = await rig.controller.production.inspectLocal(
    Uint8List.fromList(const [1, 2, 3, 4]),
  );
  await _openSheet(tester, rig, prepared);
  await _ensureKey(tester, 'plugin-install-error');
}

Future<void> _openInstallUpdate(WidgetTester tester, CaptureModel model) async {
  final rig = await _rig();
  await rig.install(buildTestPluginPackage());
  final next = buildTestPluginPackage(
    version: '1.1.0',
    permissions: const ['storage', 'chat.send'],
  );
  final prepared = await rig.controller.production.inspectLocal(
    next.bytes,
    update: true,
  );
  await _openSheet(tester, rig, prepared);
  await _ensureKey(tester, 'plugin-new-permissions');
}

Future<void> _openInstallSaving(WidgetTester tester, CaptureModel model) async {
  final store = _HangingPackageStore();
  final rig = PluginTestRig(memory: true, packageFiles: store);
  _rigs.add(rig);
  await rig.initialize();
  final built = buildTestPluginPackage();
  final prepared = await rig.controller.production.inspectLocal(built.bytes);
  await _openSheet(tester, rig, prepared);
  await _tapKey(tester, 'plugin-confirm-install');
  await _settle(tester);
}

Future<void> _openInstallError(WidgetTester tester, CaptureModel model) async {
  final rig = PluginTestRig(memory: true, managerStore: _FailingManagerStore());
  _rigs.add(rig);
  await rig.initialize();
  final built = buildTestPluginPackage();
  final prepared = await rig.controller.production.inspectLocal(built.bytes);
  await _openSheet(tester, rig, prepared);
  await _tapKey(tester, 'plugin-confirm-install');
  await _settle(tester);
  await _ensureKey(tester, 'plugin-retry-install');
}

// ---- 配置 -------------------------------------------------------------------

Future<PluginTestRig> _configRig() async {
  final rig = await _rig();
  await rig.install(_configurablePackage());
  return rig;
}

Future<void> _openConfig(WidgetTester tester, CaptureModel model) async {
  final rig = await _configRig();
  await _pushPage(
    tester,
    PluginConfigScreen(
      controller: rig.controller,
      bundleId: 'jingyu.demo.config',
    ),
  );
}

Future<void> _openConfigChips(WidgetTester tester, CaptureModel model) async {
  await _openConfig(tester, model);
  await _ensureKey(tester, 'plugin-config-tags-chip-0');
}

Future<void> _openConfigError(WidgetTester tester, CaptureModel model) async {
  await _openConfig(tester, model);
  await _enterKey(tester, 'plugin-config-limit', '4');
  await _tapKey(tester, 'plugin-config-save');
  await _settle(tester);
  await _ensureKey(tester, 'plugin-config-error');
}

// ---- 槽位与插件页面 -----------------------------------------------------------

PluginSlotRegistration _register(
  PluginTestRig rig,
  PluginController controller,
  String slot, {
  bool host = false,
  String? entry,
  String label = '快捷便签',
}) {
  final installed = controller.installed.single;
  final pluginEntry = installed.entries.single;
  return controller.slots.register(
    pluginId: pluginEntry.id,
    bundleId: installed.bundleId,
    params: <String, Object?>{
      'slot': slot,
      'handle': 'demo-${slot.replaceAll('.', '-')}',
      'kind': host ? 'host' : 'webview',
      if (!host) 'entry': entry ?? 'index.html',
      'title': label,
      'props': <String, Object?>{'label': label},
    },
    policy: PluginSandboxPolicy.forEntry(
      bundleId: installed.bundleId,
      entry: pluginEntry,
    ),
    entry: pluginEntry,
  );
}

/// 槽位启动涉及真实文件暂存（真实 IO）：额外给真实时间，避免把“加载中”
/// 误截成失败态。slot-loading 场景自身就是挂起，不受影响。
Future<void> _settleReal(WidgetTester tester) async {
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
}

Future<void> _openSlotLoading(WidgetTester tester, CaptureModel model) async {
  final rig = await _rig();
  await rig.install(
    buildTestPluginPackage(
      permissions: const ['storage', 'ui.slot'],
      slots: const ['shell.overlay'],
    ),
  );
  final runtime = _HangingRuntime(
    manager: rig.manager,
    packages: rig.packageFiles,
    stagingRoot: Directory('${rig.temp.path}/runtime-hanging'),
    platform: 'android',
  );
  final controller = PluginController(
    manager: rig.manager,
    market: rig.market,
    packages: rig.packages,
    platform: 'windows',
    packageFiles: rig.packageFiles,
    runtime: runtime,
  );
  _extraControllers.add(controller);
  // manager 已由 rig.initialize() 恢复；重复 initialize 会触发 restore 二次调用。
  _register(rig, controller, 'shell.overlay');
  await _pushPage(
    tester,
    Scaffold(
      body: Center(
        child: SizedBox(
          width: 360,
          child: PluginSlotView(controller: controller, slot: 'shell.overlay'),
        ),
      ),
    ),
  );
  await _settleReal(tester);
}

/// 等待槽位真实状态键出现（真实启动涉及 IO），而不是固定时长假等。
Future<void> _waitForKey(WidgetTester tester, String key) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (find.byKey(Key(key)).evaluate().isEmpty &&
      DateTime.now().isBefore(deadline)) {
    await tester.pump(const Duration(milliseconds: 50));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
  }
  if (find.byKey(Key(key)).evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key after wait');
  }
}

Future<void> _openSlotError(WidgetTester tester, CaptureModel model) async {
  final rig = await _rig(runtimeSupported: true);
  await rig.install(
    buildTestPluginPackage(
      permissions: const ['storage', 'ui.slot'],
      slots: const ['shell.overlay'],
    ),
  );
  _register(rig, rig.controller, 'shell.overlay', entry: 'missing.html');
  await _pushPage(
    tester,
    Scaffold(
      body: Center(
        child: SizedBox(
          width: 360,
          child: PluginSlotView(
            controller: rig.controller,
            slot: 'shell.overlay',
          ),
        ),
      ),
    ),
  );
  await _waitForKey(tester, 'plugin-slot-error');
}

Future<void> _openSlotUnavailable(
  WidgetTester tester,
  CaptureModel model,
) async {
  final rig = await _rig();
  await rig.install(
    buildTestPluginPackage(
      permissions: const ['storage', 'ui.slot'],
      slots: const ['shell.overlay'],
    ),
  );
  _register(rig, rig.controller, 'shell.overlay');
  await _pushPage(
    tester,
    Scaffold(
      body: Center(
        child: SizedBox(
          width: 360,
          child: PluginSlotView(
            controller: rig.controller,
            slot: 'shell.overlay',
          ),
        ),
      ),
    ),
  );
  await _waitForKey(tester, 'plugin-slot-unavailable');
}

Future<void> _openSlotEmpty(WidgetTester tester, CaptureModel model) async {
  final rig = await _rig();
  await _pushPage(
    tester,
    Scaffold(
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text('宿主页面内容：当前没有插件注册此槽位，页面不顶跳、不占位。'),
            PluginSlotView(controller: rig.controller, slot: 'shell.overlay'),
          ],
        ),
      ),
    ),
  );
}

PluginPageTarget _pageTarget() {
  final bundle = PluginBundle.fromJson(<String, Object?>{
    'id': 'jingyu.demo.plugin',
    'name': '演示插件',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'platforms': const <String>['android'],
    'plugins': <Object?>[
      <String, Object?>{
        'id': 'jingyu.demo.plugin.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'permissions': const <String>['host', 'ui.chrome'],
      },
    ],
  });
  final entry = LoadedPluginEntry(
    id: 'jingyu.demo.plugin.main',
    runtime: PluginRuntime.webview,
    entry: 'index.html',
    permissions: const <String>{'host', 'ui.chrome'},
  );
  final loaded = LoadedPluginBundle(
    bundle: bundle,
    files: <String, Uint8List>{
      'index.html': Uint8List.fromList('<html></html>'.codeUnits),
    },
    sha256Hex: 'a' * 64,
    entries: <LoadedPluginEntry>[entry],
  );
  final installed = InstalledPluginBundle(
    bundleId: bundle.id,
    name: bundle.name,
    version: bundle.version.toString(),
    entries: <LoadedPluginEntry>[entry],
    sha256Hex: 'a' * 64,
    source: PluginInstallSource.imported,
    installedAt: DateTime.utc(2026, 12, 1),
    enabled: true,
    grantedPermissions: const <String>{'host', 'ui.chrome'},
  );
  return PluginPageTarget(
    bundle: installed,
    loaded: loaded,
    entry: entry,
    launch: PluginWebLaunch.forEntry(bundle: loaded, entry: entry),
    stagedRoot: Directory.systemTemp,
  );
}

Future<void> _openPageUnsupported(
  WidgetTester tester,
  CaptureModel model,
) async {
  await _pushPage(tester, PluginPageScreen(target: _pageTarget()));
}

// ---- 通用驱动 ---------------------------------------------------------------

/// Pushes the real page as a route inside the real shell's Navigator.
Future<void> _pushPage(WidgetTester tester, Widget page) async {
  final scaffold = find.byType(Scaffold);
  if (scaffold.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no shell Scaffold to push from');
    return;
  }
  unawaited(
    Navigator.of(tester.element(scaffold.first))
        .push(MaterialPageRoute<void>(builder: (_) => page)),
  );
  await _settle(tester);
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first, warnIfMissed: false);
  await tester.pump();
}

Future<void> _ensureKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
}

Future<void> _enterKey(WidgetTester tester, String key, String text) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.enterText(finder.first, text);
  await tester.pump();
}

void main() {
  final env = Platform.environment;
  final out = (env['CAPTURE_OUT'] ?? '').trim();
  if (out.isEmpty) {
    test('capture is off (set CAPTURE_OUT)', () {}, skip: true);
    return;
  }
  final unknown = <String>[];
  final names = _pick(env['CAPTURE_SCENARIO'], [
    for (final scenario in captureScenarios) scenario.name,
  ], unknown);
  final sizes = _pick(env['CAPTURE_SIZE'], captureSizes.keys.toList(), unknown);
  final themes = _pick(env['CAPTURE_THEME'], captureThemes, unknown);
  debugPrint(
    'CAPTURE_PLAN scenarios=${names.join(',')} sizes=${sizes.join(',')} '
    'themes=${themes.join(',')} out=$out',
  );
  if (unknown.isNotEmpty || names.isEmpty || sizes.isEmpty || themes.isEmpty) {
    test('capture arguments', () {
      fail(
        'unknown value(s): ${unknown.join(', ')}; scenarios: '
        '${captureScenarios.map((scenario) => scenario.name).join(', ')}',
      );
    });
    return;
  }
  for (final scenario in captureScenarios) {
    if (!names.contains(scenario.name)) continue;
    for (final size in sizes) {
      if (!scenario.sizes.contains(size)) continue;
      for (final theme in themes) {
        if (!scenario.themes.contains(theme)) continue;
        testWidgets(
          'capture ${scenario.name} $size $theme',
          (tester) => _capture(tester, scenario, size, theme, out),
        );
      }
    }
  }
}

/// [raw] is empty, `all`, `both` or a comma-separated subset of [known].
List<String> _pick(String? raw, List<String> known, List<String> unknown) {
  final value = (raw ?? '').trim();
  if (value.isEmpty || value == 'all' || value == 'both') return known;
  final picked = <String>[];
  for (final part in value.split(',')) {
    final name = part.trim();
    if (name.isEmpty || picked.contains(name)) continue;
    if (known.contains(name)) {
      picked.add(name);
    } else {
      unknown.add(name);
    }
  }
  return picked;
}

String _firstLine(Object error) {
  final text = error.toString();
  final end = text.indexOf('\n');
  return (end < 0 ? text : text.substring(0, end)).trim();
}

Future<void> _capture(
  WidgetTester tester,
  CaptureScenario scenario,
  String size,
  String theme,
  String out,
) async {
  final file = '${scenario.name}-$size-$theme.png';
  final mode = theme == 'dark' ? ThemeMode.dark : ThemeMode.light;
  final errors = <String>[];
  final onError = FlutterError.onError;
  final shadows = debugDisableShadows;
  final banner = WidgetsApp.debugAllowBannerOverride;
  FlutterError.onError = (details) =>
      errors.add(_firstLine(details.exceptionAsString()));
  debugDisableShadows = false;
  WidgetsApp.debugAllowBannerOverride = false;
  try {
    tester.view.physicalSize = captureSizes[size]!;
    tester.view.devicePixelRatio = 1;
    await _loadBaseFonts();
    await _render(tester, scenario, mode);
    final added = await _alias(_usedFamilies(tester));
    if (added.isNotEmpty) {
      debugPrint('CAPTURE_FONTS +${added.join(', ')} (rendering $file again)');
      errors.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await _render(tester, scenario, mode);
    }
    await _writePng(tester, '$out${Platform.pathSeparator}$file', file);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    FlutterError.onError = onError;
    debugDisableShadows = shadows;
    WidgetsApp.debugAllowBannerOverride = banner;
    tester.view.reset();
    for (final controller in _extraControllers) {
      controller.dispose();
    }
    _extraControllers.clear();
    for (final rig in _rigs) {
      try {
        rig.dispose();
      } on Object catch (error) {
        debugPrint('CAPTURE_WARN dispose failed: ${_firstLine(error)}');
      }
    }
    _rigs.clear();
  }
  for (final error in errors) {
    debugPrint('CAPTURE_EXCEPTION $file: $error');
  }
}

Future<void> _render(
  WidgetTester tester,
  CaptureScenario scenario,
  ThemeMode mode,
) async {
  final model = scenario.build()..themeMode = mode;
  await tester.pumpWidget(
    RepaintBoundary(
      key: _imageKey,
      child: WhaleChatApp(model: model),
    ),
  );
  await _settle(tester);
  final act = scenario.act;
  if (act != null) {
    await act(tester, model);
    await _settle(tester);
  }
}

/// Fixed-length pumps: busy states and page transitions must finish without
/// waiting on a never-ending animation.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 20; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _writePng(WidgetTester tester, String path, String name) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_imageKey),
  );
  final line = await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      final raw = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      final file = File(path)..parent.createSync(recursive: true);
      file.writeAsBytesSync(
        png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
      );
      return 'CAPTURE_PNG $name ${image.width}x${image.height} '
          '${png.lengthInBytes}B ${_stats(raw!)}';
    } finally {
      image.dispose();
    }
  });
  debugPrint(line ?? 'CAPTURE_PNG $name failed');
}

/// Number of distinct colors, the most common one and its share of pixels.
String _stats(ByteData raw) {
  final pixels = raw.lengthInBytes ~/ 4;
  final counts = <int, int>{};
  for (var i = 0; i < pixels; i++) {
    final rgba = raw.getUint32(i * 4);
    counts[rgba] = (counts[rgba] ?? 0) + 1;
  }
  var top = 0;
  var topCount = 0;
  for (final entry in counts.entries) {
    if (entry.value > topCount) {
      top = entry.key;
      topCount = entry.value;
    }
  }
  final rgb = (top >> 8).toRadixString(16).padLeft(6, '0').toUpperCase();
  final share = pixels == 0 ? 0.0 : 100 * topCount / pixels;
  return 'colors=${counts.length} top=#$rgb ${share.toStringAsFixed(1)}%';
}

final Set<String> _families = {};
ByteData? _cjk;
ByteData? _emoji;
var _baseLoaded = false;

Future<void> _loadBaseFonts() async {
  if (_baseLoaded) return;
  _baseLoaded = true;
  final notes = <String>[];
  try {
    final manifest = json.decode(
      await rootBundle.loadString('FontManifest.json'),
    ) as List<dynamic>;
    for (final entry in manifest.cast<Map<String, dynamic>>()) {
      final family = entry['family'] as String;
      // Roboto is Latin-only in the bundled assets; leave it to the CJK alias
      // below so Material roles that name Roboto still render Chinese.
      if (family == 'Roboto') {
        notes.add('Roboto->msyh (bundled Latin font skipped)');
        continue;
      }
      final fonts = (entry['fonts'] as List<dynamic>)
          .cast<Map<String, dynamic>>();
      final loader = FontLoader(family);
      for (final font in fonts) {
        loader.addFont(rootBundle.load(font['asset'] as String));
      }
      await loader.load();
      _families.add(family);
      notes.add('$family(${fonts.length})');
    }
  } on Object catch (error) {
    notes.add('FontManifest.json failed: ${_firstLine(error)}');
  }
  final dir = '${Platform.environment['WINDIR'] ?? 'C:/Windows'}/Fonts';
  _cjk = _readFont('$dir/msyh.ttc', notes);
  _emoji = _readFont('$dir/seguiemj.ttf', notes);
  notes.addAll(await _alias(const ['Ahem', 'Roboto', 'FlutterTest']));
  debugPrint('CAPTURE_FONTS ${notes.join(', ')}');
}

ByteData? _readFont(String path, List<String> notes) {
  final file = File(path);
  if (file.existsSync()) return ByteData.sublistView(file.readAsBytesSync());
  notes.add('missing $path');
  return null;
}

/// Registers a system font under every family in [families] that is not
/// loaded yet and returns what it registered. Package fonts missing from the
/// manifest are only reported: a text font cannot stand in for icons.
Future<List<String>> _alias(Iterable<String> families) async {
  final added = <String>[];
  for (final family in families) {
    if (!_families.add(family)) continue;
    if (family.startsWith('packages/')) {
      debugPrint('CAPTURE_FONTS missing package font $family');
      continue;
    }
    final emoji = family.toLowerCase().contains('emoji') && _emoji != null;
    final bytes = emoji ? _emoji : _cjk;
    if (bytes == null) continue;
    await (FontLoader(family)..addFont(Future.value(bytes))).load();
    added.add('$family=${emoji ? 'seguiemj' : 'msyh'}');
  }
  return added;
}

/// Font families (and fallbacks) of all laid-out text. Every span is walked,
/// including root spans without text of their own, whose style the children
/// inherit.
Set<String> _usedFamilies(WidgetTester tester) {
  final families = <String>{};
  void walk(InlineSpan? span) {
    if (span == null) return;
    final style = span.style;
    if (style != null) {
      final family = style.fontFamily;
      if (family != null) families.add(family);
      families.addAll(style.fontFamilyFallback ?? const <String>[]);
    }
    if (span is TextSpan) {
      for (final child in span.children ?? const <InlineSpan>[]) {
        walk(child);
      }
    }
  }

  for (final object in tester.allRenderObjects) {
    if (object is RenderParagraph) {
      walk(object.text);
    } else if (object is RenderEditable) {
      walk(object.text);
    }
  }
  return families;
}
