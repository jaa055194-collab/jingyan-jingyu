// v3 social pages screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 3: relations and pending).
//
// Renders the real shell and the real contacts/inbox pages from a fake runtime
// into PNG files. These are harness renders, not native-window or live-host
// evidence. Nothing runs unless CAPTURE_OUT is set, so a plain `flutter test`
// of this file reports one skipped test. Environment variables:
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
// The same file compiles and runs on the pre-change baseline (949da3e, after
// batch 2) and on the batch-3 branch: it only uses WhaleChatApp,
// ClientRuntime and HostConnection from the app, and the fakes below only
// override members that already existed on the baseline. Host responses come
// from the in-memory fake connection, so neither side reaches a real host.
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
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/net/host_connection.dart';

const _imageKey = Key('ui-v3-social-capture');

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

const List<Map<String, Object?>> _friendRows = [
  {'accountId': 'acct-linwu', 'displayName': '林雾', 'state': 'friends'},
  {'accountId': 'acct-mama', 'displayName': '妈妈', 'state': 'friends'},
  {'accountId': 'acct-azhe', 'displayName': '阿哲', 'state': 'incomingPending'},
  {'accountId': 'acct-aqing', 'displayName': '阿青', 'state': 'incomingPending'},
  {'accountId': 'acct-chen', 'displayName': '陈一', 'state': 'outgoingPending'},
];

Map<String, Object?> _invite(
  String refId, {
  String kind = 'friendRequest',
  String title = '好友邀请',
  String status = 'pending',
  String createdAt = '2026-11-18T09:12:00.000Z',
}) => {
  'kind': kind,
  'title': title,
  'status': status,
  'createdAt': createdAt,
  'refId': refId,
};

const List<Map<String, Object?>> _inboxRows = [
  {
    'kind': 'friendRequest',
    'title': '好友邀请',
    'status': 'pending',
    'createdAt': '2026-11-18T09:12:00.000Z',
    'refId': 'acct-linwu',
  },
  {
    'kind': 'friendRequest',
    'title': '好友邀请',
    'status': 'pending',
    'createdAt': '2026-11-18T08:40:00.000Z',
    'refId': 'acct-aqing',
  },
  {
    'kind': 'systemNotice',
    'title': '系统通知',
    'status': 'unread',
    'createdAt': '2026-11-17T20:05:00.000Z',
    'refId': 'notice-weekly',
  },
];

/// The scenarios; CAPTURE_SCENARIO takes these names.
final List<CaptureScenario> captureScenarios = [
  // Contacts with two incoming requests, two friends and one outgoing request:
  // the focal request plus the open list. Narrow and wide, light and dark.
  CaptureScenario('contacts', () => _contactsModel(), _openContacts),
  // No contacts yet: the honest empty state inside the shell.
  CaptureScenario(
    'contacts-empty',
    () => _contactsModel(friends: const []),
    _openContacts,
    const ['390x844'],
  ),
  // No host connection: the page must not fabricate contacts.
  CaptureScenario(
    'contacts-offline',
    () => _contactsModel(offline: true),
    _openContacts,
    const ['390x844'],
  ),
  // A denied/failed host read.
  CaptureScenario(
    'contacts-error',
    () => _contactsModel(failFriends: true),
    _openContacts,
    const ['390x844'],
  ),
  // 200% text: the focal action and the list must stay reachable.
  CaptureScenario(
    'contacts-large',
    () => _contactsModel(fontScale: 2),
    _openContacts,
    const ['390x844'],
  ),
  // Reduced motion: the same page with the focus hand-over switched off.
  CaptureScenario(
    'contacts-reduced',
    () => _contactsModel(reduceMotion: true),
    _openContacts,
    const ['390x844'],
  ),
  // Inbox with two pending invitations and one read-only notice: the one
  // decision focus plus the open list. Narrow and wide, light and dark.
  CaptureScenario('inbox', () => _inboxModel(), _openInbox),
  // Nothing waiting.
  CaptureScenario(
    'inbox-empty',
    () => _inboxModel(notifications: const []),
    _openInbox,
    const ['390x844'],
  ),
  // No host connection.
  CaptureScenario(
    'inbox-offline',
    () => _inboxModel(offline: true),
    _openInbox,
    const ['390x844'],
  ),
  // A failed host read.
  CaptureScenario(
    'inbox-error',
    () => _inboxModel(failNotifications: true),
    _openInbox,
    const ['390x844'],
  ),
  // After a host-confirmed accept: the result and its history entry.
  CaptureScenario(
    'inbox-handled',
    () => _inboxModel(notifications: [_invite('acct-linwu')]),
    _acceptFirstInvite,
    const ['390x844'],
  ),
  // 200% text.
  CaptureScenario(
    'inbox-large',
    () => _inboxModel(fontScale: 2),
    _openInbox,
    const ['390x844'],
  ),
  // Reduced motion.
  CaptureScenario(
    'inbox-reduced',
    () => _inboxModel(reduceMotion: true),
    _openInbox,
    const ['390x844'],
  ),
];

/// The fake host transport: fixed friend/notification reads and no-op writes.
class _CaptureConnection extends HostConnection {
  _CaptureConnection({
    List<Map<String, Object?>>? friends,
    List<Map<String, Object?>>? notifications,
    this.failFriends = false,
    this.failNotifications = false,
  }) : friends = friends ?? const [],
       notifications = notifications ?? const [],
       super(Uri.parse('http://capture.invalid'), 'capture-token');

  final List<Map<String, Object?>> friends;
  final List<Map<String, Object?>> notifications;
  final bool failFriends;
  final bool failNotifications;
  final List<String> writes = [];

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    switch (path) {
      case '/api/v1/friends':
        if (failFriends) {
          throw const HostRequestException(
            Failure(FailureCode.forbidden, 'capture fixture'),
          );
        }
        return friends;
      case '/api/v1/notifications':
        if (failNotifications) {
          throw const HostRequestException(
            Failure(FailureCode.unavailable, 'capture fixture'),
          );
        }
        return notifications;
      default:
        return const <Object?>[];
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
    writes.add(path);
    return const <String, Object?>{};
  }
}

/// A signed-in runtime with a fixed host connection, a stable session epoch and
/// the v3 preferences the scenario needs. Nothing here touches real storage or
/// the network.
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

  Future<void> closeHost() async {
    await _host?.close();
  }
}

/// Contacts with two incoming requests, two friends and one outgoing request.
CaptureModel _contactsModel({
  List<Map<String, Object?>> friends = _friendRows,
  bool failFriends = false,
  bool offline = false,
  double fontScale = 1,
  bool reduceMotion = false,
}) => CaptureModel(
  host: offline
      ? null
      : _CaptureConnection(friends: friends, failFriends: failFriends),
  fontScale: fontScale,
  reduceMotion: reduceMotion,
);

/// Inbox with two pending invitations and one read-only notice.
CaptureModel _inboxModel({
  List<Map<String, Object?>> notifications = _inboxRows,
  bool failNotifications = false,
  bool offline = false,
  double fontScale = 1,
  bool reduceMotion = false,
}) => CaptureModel(
  host: offline
      ? null
      : _CaptureConnection(
          notifications: notifications,
          failNotifications: failNotifications,
        ),
  fontScale: fontScale,
  reduceMotion: reduceMotion,
);

/// Opens the contacts destination by tapping its real dock/rail label.
Future<void> _openContacts(WidgetTester tester, CaptureModel model) =>
    _openTab(tester, '联系人');

/// Opens the inbox destination by tapping its real dock/rail label.
Future<void> _openInbox(WidgetTester tester, CaptureModel model) =>
    _openTab(tester, '收件箱');

/// Opens the inbox, accepts the only invitation and confirms the dialog.
/// Both keys exist before and after batch 3.
Future<void> _acceptFirstInvite(WidgetTester tester, CaptureModel model) async {
  await _openInbox(tester, model);
  // Let the host read arrive before looking for its row.
  await _settle(tester);
  await _tapKey(tester, 'inbox-accept-acct-linwu');
  await _tapKey(tester, 'inbox-confirm-ok');
}

Future<void> _openTab(WidgetTester tester, String label) async {
  final finder = find.text(label);
  if (finder.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no tab labelled $label');
    return;
  }
  await tester.ensureVisible(finder.first);
  await tester.pump();
  await tester.tap(finder.first, warnIfMissed: false);
  await tester.pump();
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
