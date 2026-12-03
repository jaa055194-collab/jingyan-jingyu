// v3 plugin-center screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 5: plugin center / details / activation / trust / private market).
//
// Renders the real shell and the real plugin pages into PNG files, reached the
// way a user reaches them (shell -> 设置 -> 插件管理/私有市场 -> 详情/Tab).
// These are harness renders, not native-window or live-host evidence. Nothing
// runs unless CAPTURE_OUT is set, so a plain `flutter test` of this file
// reports one skipped test. Environment variables:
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
// The same file compiles and runs on the pre-change baseline (main 0505668)
// and on the batch-5 branch: it only uses WhaleChatApp, ClientRuntime,
// HostConnection and the existing test support (PluginTestRig /
// buildTestPluginPackage), and every key it taps exists on the baseline. All
// plugin state is real: the rig uses the real PluginManager / PrivatePluginMarket
// with in-memory stores, so no real device directory or network is touched.
//
// Fonts: the app's FontManifest.json supplies the icon fonts under their own
// family names. msyh.ttc from the Windows fonts folder stands in for Ahem,
// Roboto, FlutterTest and every other family the rendered text asks for (the
// page is rendered again after a new family is registered), so Chinese text
// renders as on Windows; emoji families get seguiemj.ttf.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/net/host_connection.dart';

import '../../test/plugin_test_support.dart';

const _imageKey = Key('ui-v3-plugins-capture');

/// Viewports by name; renders use device pixel ratio 1.
const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

/// One state of the app: [build] prepares the real (in-memory) plugin state,
/// the app is pumped and settled, then [act] navigates the real shell.
class PluginCaptureScenario {
  const PluginCaptureScenario(
    this.name,
    this.build, [
    this.act,
    this.sizes = const ['390x844', '1280x960'],
    this.themes = const ['light', 'dark'],
  ]);

  final String name;
  final Future<CaptureModel> Function() build;
  final Future<void> Function(WidgetTester tester, CaptureModel model)? act;

  /// Viewports this scenario is rendered at; the default is all of them.
  final Iterable<String> sizes;

  /// Themes this scenario is rendered in; the default is both.
  final Iterable<String> themes;
}

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<PluginCaptureScenario> captureScenarios = [
  // 首屏：两个已安装插件（一个可运行、一个启用），一个可安装的市场条目。
  // 窄/宽屏、浅/深色。
  PluginCaptureScenario(
    'plugins-center',
    () => _centerModel(runtimeSupported: true, market: true),
    _openCenter,
  ),
  // 没有安装任何插件：诚实的空态与安装入口。
  PluginCaptureScenario(
    'plugins-center-empty',
    () => _centerModel(empty: true),
    _openCenter,
    const ['390x844'],
  ),
  // 有一个未启用的插件：焦点主行动是「启用插件」。
  PluginCaptureScenario(
    'plugins-center-disabled',
    () => _centerModel(disabledSecond: true),
    _openCenter,
    const ['390x844'],
  ),
  // 私有市场里有更高版本：焦点主行动变成「查看市场更新」。
  PluginCaptureScenario(
    'plugins-center-update',
    () => _centerModel(marketUpdate: true),
    _openCenter,
    const ['390x844'],
  ),
  // 坏快照：状态不可读时导入/加入市场都禁用，提示保留。
  PluginCaptureScenario(
    'plugins-center-unreadable',
    () => _centerModel(corrupt: true),
    _openCenter,
    const ['390x844'],
  ),
  // 详情页：已启用且运行适配器可用，状态、权限、入口与操作都真实。
  PluginCaptureScenario(
    'plugins-details',
    () => _centerModel(runtimeSupported: true),
    _openDetails,
  ),
  // 详情页（已停用）：主行动是「启用插件」。
  PluginCaptureScenario(
    'plugins-details-disabled',
    () => _centerModel(disabledFirst: true),
    _openDetails,
    const ['390x844'],
  ),
  // 私有市场 Tab：一个可更新、一个可安装的真实本地条目。
  PluginCaptureScenario(
    'plugins-market',
    () => _centerModel(market: true, marketUpdate: true),
    _openMarket,
  ),
  // 200% 字号：焦点、主行动与列表都不可裁切。
  PluginCaptureScenario(
    'plugins-center-large',
    () => _centerModel(fontScale: 2, market: true),
    _openCenter,
    const ['390x844'],
  ),
  // 详情页 200% 字号。
  PluginCaptureScenario(
    'plugins-details-large',
    () => _centerModel(runtimeSupported: true, fontScale: 2),
    _openDetails,
    const ['390x844'],
  ),
  // 减少动效：内容与状态完全一致。
  PluginCaptureScenario(
    'plugins-center-reduced',
    () => _centerModel(reduceMotion: true, market: true),
    _openCenter,
    const ['390x844'],
  ),
];

/// 真实插件样例：便签面板（页面入口 + 私有存储 + 界面权限）。
BuiltPluginPackage _notesPackage({String version = '1.2.0'}) =>
    buildTestPluginPackage(
      bundleId: 'jingyu.demo.notes',
      name: '便签面板',
      version: version,
      permissions: const ['storage', 'ui.chrome'],
      slots: const ['page.plugin'],
    );

/// 阅读清单：只有私有存储权限，作为第二个已安装插件。
BuiltPluginPackage _readerPackage() => buildTestPluginPackage(
  bundleId: 'jingyu.demo.reader',
  name: '阅读清单',
  version: '0.9.0',
  permissions: const ['storage'],
);

/// 一个尚未安装的市场条目。
BuiltPluginPackage _marketOnlyPackage() => buildTestPluginPackage(
  bundleId: 'jingyu.demo.todo',
  name: '待办便签',
  version: '2.0.0',
  description: '设备本地的待办插件包',
  permissions: const ['storage'],
);

/// 构造真实（内存存储）的插件状态与 fake 宿主连接。
Future<CaptureModel> _centerModel({
  bool empty = false,
  bool runtimeSupported = false,
  bool disabledFirst = false,
  bool disabledSecond = false,
  bool market = false,
  bool marketUpdate = false,
  bool corrupt = false,
  double fontScale = 1,
  bool reduceMotion = false,
}) async {
  final rig = PluginTestRig(
    memory: true,
    runtimeSupported: runtimeSupported,
    managerStore: corrupt ? CorruptManagerStore() : null,
  );
  await rig.initialize();
  if (!corrupt && !empty) {
    await rig.install(_notesPackage());
    await rig.install(_readerPackage());
    if (disabledFirst) {
      await rig.controller.setEnabled('jingyu.demo.notes', false);
    }
    if (disabledSecond) {
      await rig.controller.setEnabled('jingyu.demo.reader', false);
    }
    if (market) {
      await rig.controller.addToMarket(_marketOnlyPackage().bytes);
    }
    if (marketUpdate) {
      await rig.controller.addToMarket(_notesPackage(version: '1.3.0').bytes);
    }
  }
  return CaptureModel(
    rig: rig,
    host: _CaptureConnection(),
    fontScale: fontScale,
    reduceMotion: reduceMotion,
  );
}

/// The fake host transport: no real host is ever contacted.
class _CaptureConnection extends HostConnection {
  _CaptureConnection() : super(Uri.parse('http://capture.invalid'), 'capture-token');

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async => const <Object?>[];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => const <String, Object?>{};
}

/// A signed-in runtime whose plugin controller is the in-memory test rig.
/// Nothing here touches real storage or the network.
class CaptureModel extends ClientRuntime {
  CaptureModel({
    required this._rig,
    HostConnection? host,
    this.fontScale = 1,
    this.reduceMotion = false,
    this.themeMode = ThemeMode.light,
  }) : _host = host {
    connection = host;
  }

  final PluginTestRig _rig;
  final HostConnection? _host;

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

  @override
  bool get pluginControllerReady => true;

  @override
  PluginController get pluginController => _rig.controller;

  Future<void> close() async {
    _rig.dispose();
    await _host?.close();
  }
}

/// Opens the plugin center through the real shell: 设置 → 插件管理.
Future<void> _openCenter(WidgetTester tester, CaptureModel model) async {
  await _openSettings(tester);
  await _tapSettingsEntry(tester, 'open-plugin-center');
}

/// Opens the private-market tab of the plugin center.
Future<void> _openMarket(WidgetTester tester, CaptureModel model) async {
  await _openCenter(tester, model);
  await _tapKey(tester, 'plugin-tab-market');
  await _scrollToTop(tester);
}

/// Start the capture at the page's real top after a tab switch.
Future<void> _scrollToTop(WidgetTester tester) async {
  for (final state in tester.stateList<ScrollableState>(
    find.byType(Scrollable),
  )) {
    if (state.position.axis == Axis.vertical &&
        state.position.hasContentDimensions) {
      state.position.jumpTo(0);
    }
  }
  await tester.pump();
  await _settle(tester);
}

/// Opens the details page of 便签面板 from the installed list.
Future<void> _openDetails(WidgetTester tester, CaptureModel model) async {
  await _openCenter(tester, model);
  await _tapKey(tester, 'plugin-details-jingyu.demo.notes');
}

Future<void> _openSettings(WidgetTester tester) async {
  final button = find.byTooltip('设置');
  if (button.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no settings button');
    return;
  }
  await tester.tap(button.first, warnIfMissed: false);
  await _settle(tester);
}

Future<void> _tapSettingsEntry(WidgetTester tester, String key) async {
  final entry = find.byKey(Key(key));
  if (entry.evaluate().isEmpty) {
    await tester.scrollUntilVisible(entry, 240);
    await _settle(tester);
  }
  if (entry.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing settings entry $key');
    return;
  }
  await tester.ensureVisible(entry.first);
  await tester.pump();
  await tester.tap(entry.first, warnIfMissed: false);
  await _settle(tester);
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  if (finder.evaluate().isEmpty) {
    await tester.scrollUntilVisible(finder, 240);
    await _settle(tester);
  }
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first, warnIfMissed: false);
  await _settle(tester);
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
  PluginCaptureScenario scenario,
  String size,
  String theme,
  String out,
) async {
  final file = '${scenario.name}-$size-$theme.png';
  final mode = theme == 'dark' ? ThemeMode.dark : ThemeMode.light;
  final errors = <String>[];
  final created = <CaptureModel>[];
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
    created.add(await _render(tester, scenario, mode));
    final added = await _alias(_usedFamilies(tester));
    if (added.isNotEmpty) {
      debugPrint('CAPTURE_FONTS +${added.join(', ')} (rendering $file again)');
      errors.clear();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      created.add(await _render(tester, scenario, mode));
    }
    await _writePng(tester, '$out${Platform.pathSeparator}$file', file);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  } finally {
    FlutterError.onError = onError;
    debugDisableShadows = shadows;
    WidgetsApp.debugAllowBannerOverride = banner;
    tester.view.reset();
    for (final model in created) {
      await model.close();
    }
  }
  for (final error in errors) {
    debugPrint('CAPTURE_EXCEPTION $file: $error');
  }
}

Future<CaptureModel> _render(
  WidgetTester tester,
  PluginCaptureScenario scenario,
  ThemeMode mode,
) async {
  final model = (await scenario.build())..themeMode = mode;
  await tester.pumpWidget(
    RepaintBoundary(key: _imageKey, child: WhaleChatApp(model: model)),
  );
  await _settle(tester);
  final act = scenario.act;
  if (act != null) {
    await act(tester, model);
    await _settle(tester);
  }
  return model;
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
    final manifest =
        json.decode(await rootBundle.loadString('FontManifest.json'))
            as List<dynamic>;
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