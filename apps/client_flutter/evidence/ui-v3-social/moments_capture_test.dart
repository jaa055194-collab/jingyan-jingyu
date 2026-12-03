// v3 social/moments screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 3: 关系 / 时光 / 待处理). This file captures the 时光（动态）surface.
//
// It renders the real shell and the real moments page from a fake
// ClientRuntime/OfflineMomentsRepository pair into PNG files. These are
// harness renders, not native-window or live-host evidence. Nothing runs
// unless CAPTURE_OUT is set, so a plain `flutter test` of this file reports
// one skipped test. Environment variables:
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
// The same file compiles on the baseline 949da3e (before this batch's page
// changes) and on the batch-3 branch: it only imports the runtime, the moments
// repository/API, HostConnection and WhaleChatApp, plus TestShellModel; all of
// those exist on both revisions. Assertions are only used to print CAPTURE_WARN
// lines, so a baseline render still produces a picture.
//
// Honest scope of the 时光 surface in this revision: the 动态 tab is the
// FR-26/27 moments feed (author, UTC time, visibility, text, topics, likes,
// comments). The data model has no episode, cover, audio or waveform field and
// the page has no player, so this harness never fabricates a "playback" scene;
// `detail` captures the real one-at-a-time detail expansion instead.
//
// Fonts: the app's FontManifest.json supplies the icon fonts under their own
// family names. msyh.ttc from the Windows fonts folder stands in for Ahem,
// Roboto, FlutterTest and every other family the rendered text asks for (the
// page is rendered again after a new family is registered), so Chinese text
// renders as on Windows; emoji families get seguiemj.ttf.

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/moments/moments_offline.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/moments_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _imageKey = Key('ui-v3-social-moments-capture');

/// Viewports by name; renders use device pixel ratio 1.
const Map<String, Size> captureSizes = {
  '390x844': Size(390, 844),
  '1280x960': Size(1280, 960),
};

const List<String> captureThemes = ['light', 'dark'];

/// One state of the app: [build] makes the model for the render's theme, the
/// app is pumped with it and settled, then [act] (if given) drives the app and
/// it settles again.
class CaptureScenario {
  const CaptureScenario(
    this.name,
    this.build, [
    this.act,
    this.sizes = const ['390x844', '1280x960'],
    this.themes = const ['light', 'dark'],
  ]);

  final String name;
  final ShellViewModel Function(ThemeMode mode) build;
  final Future<void> Function(WidgetTester tester, ShellViewModel model)? act;

  /// Viewports this scenario is rendered at; the default is all of them.
  final Iterable<String> sizes;

  /// Themes this scenario is rendered in; the default is both.
  final Iterable<String> themes;
}

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<CaptureScenario> captureScenarios = [
  // The 动态 tab with the host feed: the newest entry open, older entries
  // listed by UTC day behind hairlines (Telegram-like list, no card wall).
  CaptureScenario(
    'feed',
    (mode) => _CaptureShell(mode: _FeedMode.rich, themeMode: mode),
    openMomentsTab,
  ),
  // One older entry opened: one-at-a-time detail with its real actions.
  CaptureScenario(
    'detail',
    (mode) => _CaptureShell(mode: _FeedMode.rich, themeMode: mode),
    (tester, model) async {
      await openMomentsTab(tester, model);
      final row = find.byKey(const ValueKey('moment-moment-evidence-3'));
      if (row.evaluate().isEmpty) {
        debugPrint('CAPTURE_WARN no older entry to open');
        return;
      }
      await tester.tap(row, warnIfMissed: false);
      await _pumpFor(tester);
      await _settle(tester);
    },
  ),
  // No visible moments: the honest empty panel with its real next action.
  CaptureScenario(
    'empty',
    (mode) => _CaptureShell(mode: _FeedMode.empty, themeMode: mode),
    openMomentsTab,
  ),
  // Offline: the encrypted cache (own rows only), last sync time and one
  // pending local publish. Publishing stays available; this is not a live host.
  CaptureScenario(
    'offline',
    (mode) => _CaptureShell(
      mode: _FeedMode.rich,
      themeMode: mode,
      prepareOffline: true,
      seedPending: true,
    ),
    openMomentsTab,
  ),
  // A denied host read: the full honest failure panel with retry.
  CaptureScenario(
    'denied',
    (mode) => _CaptureShell(mode: _FeedMode.denied, themeMode: mode),
    openMomentsTab,
  ),
  // Not connected: the shell's honest gap; no fake feed.
  CaptureScenario('unbound', (mode) => _UnboundModel(mode), openMomentsTab),
  // 200% app font on the phone: no clipping, status and actions stack.
  CaptureScenario(
    'feed-large',
    (mode) =>
        _CaptureShell(mode: _FeedMode.rich, themeMode: mode, fontScale: 2),
    openMomentsTab,
    ['390x844'],
  ),
  // Reduced motion: same surface without entrance/expansion movement.
  CaptureScenario(
    'feed-reduced',
    (mode) => _CaptureShell(
      mode: _FeedMode.rich,
      themeMode: mode,
      reduceMotion: true,
    ),
    openMomentsTab,
    ['390x844'],
  ),
];

/// Taps the 动态 destination and lets the real repository/read futures finish.
Future<void> openMomentsTab(WidgetTester tester, ShellViewModel model) async {
  if (model is _CaptureShell) {
    await model.prepare();
  }
  final tab = find.text('动态');
  if (tab.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no 动态 tab');
    return;
  }
  await tester.tap(tab.first, warnIfMissed: false);
  await _pumpFor(tester);
  await _settle(tester);
}

/// What the fake host answers for a bounded moments read.
enum _FeedMode { rich, empty, denied }

/// The fake host connection. It never opens a socket; it either answers with
/// the same synthetic feed JSON the shell test fixtures use, or throws the same
/// host failures the real API maps.
class _CannedConnection extends HostConnection {
  _CannedConnection(this.mode)
    : super(Uri.parse('http://moments.invalid'), 'capture');

  final _FeedMode mode;

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    expect(path, '/api/v1/moments');
    expect(maxResponseBytes, greaterThan(0));
    switch (mode) {
      case _FeedMode.denied:
        throw const HostRequestException(
          Failure(FailureCode.unauthenticated, 'capture-denied'),
        );
      case _FeedMode.empty:
        return <String, Object?>{
          'moments': <Object?>[],
          'hasMore': false,
          'nextAfterSeq': null,
        };
      case _FeedMode.rich:
        return _richFeed;
    }
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    // No capture scenario writes to the host: offline publishing is local.
    throw const HostRequestException(
      Failure(FailureCode.unavailable, 'capture-write-unavailable'),
    );
  }

  @override
  Future<void> close() async {}
}

Map<String, Object?> _momentJson({
  required String id,
  required String authorId,
  required String authorName,
  required String visibility,
  required String text,
  required List<String> topics,
  required int seq,
  required String createdAt,
  required int likeCount,
  required int commentCount,
  required bool likedByMe,
}) => <String, Object?>{
  'id': id,
  'authorId': authorId,
  'authorName': authorName,
  'visibility': visibility,
  'text': text,
  'topics': topics,
  'seq': seq,
  'createdAt': createdAt,
  'likeCount': likeCount,
  'commentCount': commentCount,
  'likedByMe': likedByMe,
};

/// Newest first, two UTC days, own and friend rows, topics and counts.
final Map<String, Object?> _richFeed = <String, Object?>{
  'moments': <Object?>[
    _momentJson(
      id: 'moment-evidence-4',
      authorId: 'capture-owner',
      authorName: '小鲸',
      visibility: 'friends',
      text: '傍晚散步时看到一只很胖的橘猫，蹲在路灯下面不肯走。',
      topics: ['日常', '猫'],
      seq: 4,
      createdAt: '2026-11-20T08:00:00.000Z',
      likeCount: 4,
      commentCount: 2,
      likedByMe: true,
    ),
    _momentJson(
      id: 'moment-evidence-3',
      authorId: 'capture-friend',
      authorName: '阿岚',
      visibility: 'all',
      text: '周末去了海边，风很大，但晚霞值得。',
      topics: ['旅行'],
      seq: 3,
      createdAt: '2026-11-20T02:15:00.000Z',
      likeCount: 7,
      commentCount: 1,
      likedByMe: false,
    ),
    _momentJson(
      id: 'moment-evidence-2',
      authorId: 'capture-owner',
      authorName: '小鲸',
      visibility: 'self',
      text: '只写给自己看的一句：今天也辛苦了。',
      topics: <String>[],
      seq: 2,
      createdAt: '2026-11-19T13:40:00.000Z',
      likeCount: 0,
      commentCount: 0,
      likedByMe: false,
    ),
    _momentJson(
      id: 'moment-evidence-1',
      authorId: 'capture-friend',
      authorName: '林雾',
      visibility: 'friends',
      text: '刚做好的桂花拿铁，第一口就很秋天。',
      topics: ['咖啡', '秋天'],
      seq: 1,
      createdAt: '2026-11-19T09:05:00.000Z',
      likeCount: 2,
      commentCount: 0,
      likedByMe: false,
    ),
  ],
  'hasMore': false,
  'nextAfterSeq': null,
};

/// The in-memory persistence the real repository caches through; nothing
/// touches the device vault in a harness render.
class _MemoryPersistence implements ClientPersistence {
  Map<String, Object?>? snapshot;

  @override
  Future<Map<String, Object?>?> read() async =>
      snapshot == null ? null : Map<String, Object?>.of(snapshot!);

  @override
  Future<void> write(Map<String, Object?> value) async =>
      snapshot = Map<String, Object?>.of(value);
}

/// A minimal ClientRuntime: enough live shell wiring for the 动态 tab to bind
/// the account-scoped repository, with no sockets and no real credentials.
class _CaptureShell extends ClientRuntime {
  _CaptureShell({
    required _FeedMode mode,
    this.themeMode = ThemeMode.light,
    this.fontScale = 1,
    this.reduceMotion = false,
    this.prepareOffline = false,
    this.seedPending = false,
  }) {
    connectedAccountId = 'capture-owner';
    ownAiSessionContext = Object();
    connection = _CannedConnection(mode);
    _repository = OfflineMomentsRepository(
      storage: _MemoryPersistence(),
      ownerId: 'capture-owner',
      api: () {
        final live = connection;
        if (live == null) throw const FormatException('离线');
        return MomentsApi(live);
      },
      isOnline: () => repositoryOnline && connection != null,
      ownerDisplayName: '小鲸',
    );
  }

  final bool prepareOffline;
  final bool seedPending;
  late final OfflineMomentsRepository _repository;

  /// Whether the repository may use the fake host. Separate from [online]
  /// (the shell header/state) so the offline scenario can seed its encrypted
  /// cache once and then read only the cache.
  bool repositoryOnline = true;

  @override
  bool reduceMotion;
  @override
  ThemeMode themeMode;
  @override
  double fontScale;

  @override
  OfflineMomentsRepository get offlineMoments => _repository;

  /// Seeds the encrypted-style cache online, then goes offline; optionally
  /// queues one local publish, exactly like the real offline path.
  Future<void> prepare() async {
    if (!prepareOffline) return;
    try {
      await _repository.loadFeed(limit: 20);
    } on Object {
      debugPrint('CAPTURE_WARN cache seed read failed');
    }
    repositoryOnline = false;
    online = false;
    if (seedPending) {
      try {
        await _repository.create(
          text: '离线时写下的一条动态，联网后自动同步。',
          visibility: MomentVisibility.self,
          topics: const ['离线'],
        );
      } on Object {
        debugPrint('CAPTURE_WARN local pending publish failed');
      }
    }
    notifyListeners();
  }

  // No capture scenario writes to a live host; these keep the shell honest.
  @override
  bool ready = true;
  @override
  bool busy = false;
  @override
  bool onboarded = true;
  @override
  bool chatEntered = true;
  @override
  bool locked = false;
  @override
  bool online = true;
  @override
  String? error;
  @override
  String? connectedAccountId = 'capture-owner';
  @override
  Object? ownAiSessionContext = Object();
  @override
  String? selectedConversationId;
  @override
  List<ShellConversation> conversations = const [];
  @override
  List<ShellMessage> messages = const [];
  @override
  int queuedCount = 0;
  @override
  String draft = '';
  @override
  bool aiConsentGranted = false;
  @override
  bool appLockEnabled = false;
  @override
  bool hideNotificationBody = false;
  @override
  bool autoStart = false;
  @override
  String? roomPreview;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
}

/// Not a ClientRuntime: the shell keeps its honest 未连接宿主 moments gap.
class _UnboundModel extends TestShellModel {
  _UnboundModel(ThemeMode mode) {
    themeMode = mode;
    connectedAccountId = null;
    queuedCount = 0;
  }

  @override
  bool reduceMotion = false;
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
  final model = scenario.build(mode);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _imageKey,
      child: WhaleChatApp(model: model),
    ),
  );
  await _pumpFor(tester);
  final act = scenario.act;
  if (act != null) {
    await act(tester, model);
    await _settle(tester);
  }
}

/// Lets real async work (repository storage/read futures) finish, then pumps
/// its frames. Fixed-length: some states animate while loading.
Future<void> _pumpFor(
  WidgetTester tester, {
  int rounds = 16,
  Duration step = const Duration(milliseconds: 10),
}) async {
  for (var i = 0; i < rounds; i++) {
    await tester.runAsync(() => Future<void>.delayed(step));
    await tester.pump(const Duration(milliseconds: 50));
  }
}

/// Fixed-length pumps: busy states animate forever, so no pumpAndSettle.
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
