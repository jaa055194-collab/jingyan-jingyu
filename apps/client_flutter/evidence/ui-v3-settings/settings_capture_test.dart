// v3 settings / AI model settings screenshot harness
// (ticket ui-v3-visual-9380e4052f1b, batch 6).
//
// Renders the real shell and real settings/developer/AI-config/profile pages
// from a fake runtime into PNG files. These are harness renders, not native
// windows or live-host evidence. Nothing runs unless CAPTURE_OUT is set.
//
// * CAPTURE_OUT: absolute output directory (required).
// * CAPTURE_SCENARIO: a scenario name, a comma-separated list, or `all`.
// * CAPTURE_THEME: `light`, `dark` or `both` (the default).
// * CAPTURE_SIZE: `390x844`, `1280x960` or `both` (the default).
//
// The same file compiles and runs on the batch-6 baseline (0505668): it only
// uses WhaleChatApp, ClientRuntime and HostConnection members that already
// existed there. The fake host connection answers the AI-profile registration
// read used when the editor opens; no real network or storage is touched.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/host_connection.dart';

const _imageKey = Key('ui-v3-settings-capture');

const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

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
  final Iterable<String> sizes;
  final Iterable<String> themes;
}

/// A signed-in runtime with a fixed host connection and the v3 preferences the
/// scenario needs. Nothing here touches real storage or the network.
class CaptureModel extends ClientRuntime {
  CaptureModel({
    HostConnection? host,
    this.fontScale = 1,
    this.reduceMotion = false,
    this.themeMode = ThemeMode.light,
  }) : _host = host is _CaptureConnection ? host : null {
    connection = host;
  }

  final _CaptureConnection? _host;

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
  List<ShellOwnedAi> get ownAiAccounts => const [
    ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
  ];

  Future<void> closeHost() async {
    await _host?.close();
  }
}

/// Minimal fake host: register/resolve one owned AI profile, and return a small
/// model catalog when the editor explicitly asks for it.
class _CaptureConnection extends HostConnection {
  _CaptureConnection() : super(Uri.parse('http://capture.invalid'), 'capture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (method == 'POST' && path == '/api/v1/ai-profiles/register') {
      return const {
        'accountId': 'ai-1',
        'ownerAccountId': 'capture-owner',
        'profileId': 'profile-1',
      };
    }
    if (method == 'GET' && path.endsWith('/models')) {
      return const {
        'models': [
          {'id': 'model-a'},
          {'id': 'model-b'},
        ],
      };
    }
    if (method == 'GET' && path.endsWith('/persona')) {
      return const {
        'aiId': 'profile-1',
        'version': 1,
        'locked': false,
        'layers': {
          'p0': {'name': '小鲸'},
          'p1': {'style': '温和'},
          'p2': {'mood': '平静'},
        },
      };
    }
    throw StateError('Unexpected capture request $method $path');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async => const <Object?>[];
}

final List<CaptureScenario> captureScenarios = [
  // Settings: account identity, appearance preview, theme/font/motion controls.
  CaptureScenario('settings', CaptureModel.new, _openSettings),
  // 200% text: the same page with the largest app font scale.
  CaptureScenario(
    'settings-large',
    () => CaptureModel(fontScale: 2),
    _openSettings,
    const ['390x844'],
  ),
  // Reduced motion: no entrance or switch animation.
  CaptureScenario(
    'settings-reduced',
    () => CaptureModel(reduceMotion: true),
    _openSettings,
    const ['390x844'],
  ),
  // The secondary developer page, where advanced/diagnostic entries live.
  CaptureScenario('developer', CaptureModel.new, _openDeveloper, const [
    '390x844',
  ]),
  // The AI model settings editor reached through the developer page.
  CaptureScenario('ai-config', CaptureModel.new, _openAiConfig),
  // The profile page opened from the account row in Settings.
  CaptureScenario('profile', CaptureModel.new, _openProfile, const ['390x844']),
];

Future<void> _openSettings(WidgetTester tester, CaptureModel model) async {
  // The shell settings entry is an IconButton with tooltip 设置; tap it and
  // let the collapsed narrow header and the page settle.
  final entry = find.byTooltip('设置');
  if (entry.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no settings tooltip');
    return;
  }
  await tester.ensureVisible(entry.first);
  await tester.pump();
  await tester.tap(entry.first, warnIfMissed: false);
  await tester.pump();
  await _settle(tester);
}

Future<void> _openDeveloper(WidgetTester tester, CaptureModel model) async {
  await _openSettings(tester, model);
  await _settle(tester);
  await _tapKey(tester, 'open-developer-settings');
}

Future<void> _openAiConfig(WidgetTester tester, CaptureModel model) async {
  await _openDeveloper(tester, model);
  await _settle(tester);
  await _tapKey(tester, 'open-ai-config-write');
}

Future<void> _openProfile(WidgetTester tester, CaptureModel model) async {
  await _openSettings(tester, model);
  await _settle(tester);
  await _tapKey(tester, 'settings-account-card');
}

Future<void> _tapKey(WidgetTester tester, String key) async {
  final finder = find.byKey(Key(key));
  // Settings and the developer page are lazy ListViews: entries below the fold
  // are not built until scrolled into view. Drag the topmost route's scrollable
  // (the last one in the tree) until the target key exists.
  for (var i = 0; i < 60 && finder.evaluate().isEmpty; i++) {
    final scrollables = find.byType(Scrollable);
    if (scrollables.evaluate().isEmpty) break;
    await tester.drag(scrollables.last, const Offset(0, -320));
    await tester.pump(const Duration(milliseconds: 120));
  }
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN missing key $key');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first, warnIfMissed: false);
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
      await model.closeHost();
    }
  }
  for (final error in errors) {
    debugPrint('CAPTURE_EXCEPTION $file: $error');
  }
}

Future<CaptureModel> _render(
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
  return model;
}

/// Fixed-length pumps: page transitions and busy states must finish without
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
