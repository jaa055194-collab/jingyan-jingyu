// v3 shell/navigation screenshot harness (ticket ui-v3-visual-9380e4052f1b,
// batch 2: shell and navigation).
//
// Renders the real shell and real pages from a fake model into PNG files.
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
// The same file compiles on the pre-change baseline (origin/main 19e7539,
// after batch 1) and on the batch-2 branch: it only uses WhaleChatApp, the
// ShellViewModel data classes and TestShellModel. Image bytes for the image
// scenarios come from an embedded synthetic PNG, so neither side fetches
// anything real.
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
import 'package:material_ui/material_ui.dart';

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/net/attachment_api.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _imageKey = Key('ui-v3-shell-capture');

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
  // The chat tab: page header, the AI partner row, the action row, the rows
  // and (wide) the open three-column shell.
  const CaptureScenario('conversations', CaptureModel.new),
  // Friend chat opened: the narrow shell header must not repeat the object
  // name or the connection state; wide keeps the open three columns.
  CaptureScenario(
    'chat',
    () => CaptureModel(messagesById: {'linwu': friendChat}),
    (tester, model) => openConversation(tester, model, 'linwu'),
  ),
  // The shell while the host is busy: the thin progress line under the header.
  const CaptureScenario('home-busy', busyModel, null, ['390x844']),
  // The shell with a host read error: the inset banner under the header.
  const CaptureScenario('home-error', errorModel, null, ['390x844']),
  // The shell offline: the header status and the honest list state.
  const CaptureScenario('home-offline', offlineModel),
  // No conversations yet: the empty list state inside the shell.
  const CaptureScenario('home-empty', emptyModel, null, ['390x844']),
  // 200% text: the header, partner row, action row and list rows must hold.
  const CaptureScenario(
    'conversations-large',
    largeTextModel,
    null,
    ['390x844'],
  ),
  const CaptureScenario(
    'chat-large',
    largeChatModel,
    openChatLarge,
    ['390x844'],
  ),
  // Reduced motion: the same shell with the dock/rail motion switched off.
  const CaptureScenario(
    'conversations-reduced',
    reducedModel,
    null,
    ['390x844'],
  ),
];

/// The baseline shell with a busy host.
CaptureModel busyModel() => CaptureModel(busy: true);

/// The baseline shell with a host read error.
CaptureModel errorModel() =>
    CaptureModel(error: '宿主动态读取失败，已保留本地内容；你可以重试。');

/// The baseline shell offline.
CaptureModel offlineModel() => CaptureModel(online: false);

/// The baseline shell with no conversations.
CaptureModel emptyModel() => CaptureModel(conversations: const []);

/// The baseline shell at the largest app font scale.
CaptureModel largeTextModel() => CaptureModel(fontScale: 2);

/// An open chat at the largest app font scale.
CaptureModel largeChatModel() =>
    CaptureModel(messagesById: {'linwu': friendChat}, fontScale: 2);

/// Opens the sample chat under the large-text shell.
Future<void> openChatLarge(WidgetTester tester, CaptureModel model) =>
    openConversation(tester, model, 'linwu');

/// The baseline shell with the in-app reduced-motion preference.
CaptureModel reducedModel() => CaptureModel(reduceMotion: true);

const List<ShellConversation> sampleConversations = [
  ShellConversation(
    id: 'xiaojing',
    title: '小鲸',
    preview: '明早有雨，出门记得带伞。',
    unread: 1,
    kind: 'direct',
  ),
  ShellConversation(
    id: 'linwu',
    title: '林雾',
    preview: '周六的展我买到票了！',
    unread: 2,
    kind: 'direct',
  ),
  ShellConversation(
    id: 'hiking',
    title: '周末徒步小队',
    preview: '阿哲：集合时间改到 7:30',
    unread: 12,
    kind: 'group',
  ),
  ShellConversation(id: 'mom', title: '妈妈', preview: '到家了吗？', kind: 'direct'),
  ShellConversation(
    id: 'review',
    title: '设计评审',
    preview: '你：新稿已经发到群文件',
    kind: 'group',
  ),
  ShellConversation(id: 'aqing', title: '阿青', preview: '[图片]', kind: 'direct'),
];

DateTime _at(int hour, int minute) => DateTime(2026, 11, 24, hour, minute);

/// The chat with 林雾, oldest first. The last two are local: one waits to be
/// sent, one failed.
final List<ShellMessage> friendChat = [
  ShellMessage(
    id: 'm-linwu-1',
    text: '周六有空吗？想去看江边那个灯光展。',
    outgoing: true,
    sentAt: _at(20, 2),
  ),
  ShellMessage(
    id: 'm-linwu-2',
    text: '有空！我去看看还有没有票，听说周末人很多，可能要早点去排队。',
    sentAt: _at(20, 5),
  ),
  ShellMessage(
    id: 'm-linwu-3',
    text: '灯光展海报.jpg',
    attachmentId: 'att-poster',
    attachmentName: '灯光展海报.jpg',
    imageAttachment: true,
    sentAt: _at(20, 6),
  ),
  ShellMessage(
    id: 'm-linwu-4',
    text: '好，晚饭的位子我来订。',
    outgoing: true,
    edited: true,
    sentAt: _at(20, 8),
  ),
  ShellMessage(
    id: 'm-linwu-5',
    text: '消息已撤回',
    outgoing: true,
    recalled: true,
    sentAt: _at(20, 9),
  ),
  ShellMessage(id: 'm-linwu-6', text: '周六的展我买到票了！', sentAt: _at(20, 31)),
  const ShellMessage(
    id: 'm-linwu-7',
    text: '太好了，周六见！',
    outgoing: true,
    status: '等待补传',
  ),
  const ShellMessage(
    id: 'm-linwu-8',
    text: '我把餐厅地址发你。',
    outgoing: true,
    status: '发送失败',
  ),
];

/// Opens conversation [id] the way a user does, by tapping its row in the
/// list (found by its key, else by its title). Prints CAPTURE_WARN when the
/// row is missing or the tap did not open the conversation.
Future<void> openConversation(
  WidgetTester tester,
  CaptureModel model,
  String id,
) async {
  final title = model.conversations
      .firstWhere((conversation) => conversation.id == id)
      .title;
  var row = find.byKey(ValueKey(id));
  if (row.evaluate().isEmpty) row = find.text(title, findRichText: true);
  if (row.evaluate().isEmpty) {
    debugPrint('CAPTURE_WARN no row for conversation $id ($title)');
    return;
  }
  await tester.ensureVisible(row.first);
  await tester.pump();
  await tester.tap(row.first, warnIfMissed: false);
  await tester.pump();
  if (model.selectedConversationId != id) {
    debugPrint('CAPTURE_WARN tapping $title did not open conversation $id');
  }
}

/// The user's own AI companion; its direct chat is `xiaojing`.
const ShellOwnedAi sampleCompanion = ShellOwnedAi(
  accountId: 'ai-xiaojing',
  displayName: '小鲸',
  disabled: false,
);

/// A synthetic 320x200 landscape PNG (sky, sun, two hills) used by the image
/// preview scenarios. It is embedded so no host or file is read.
const String _sampleImagePngBase64 =
    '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';

/// The embedded sample image bytes.
Uint8List _sampleImagePng() => base64Decode(_sampleImagePngBase64);

/// Signed in as account-a with [sampleCompanion] as the own AI (signed out
/// and not onboarded when [signedIn] is false), onboarded unless [onboarded]
/// is false (a signed-in user then stays in onboarding unless [chatEntered]),
/// online and without an error unless [online] or [error] say otherwise,
/// nothing queued. Opening a conversation shows its entry in [messagesById]
/// (none when absent).
class CaptureModel extends TestShellModel {
  CaptureModel({
    List<ShellConversation> conversations = sampleConversations,
    this.messagesById = const {},
    bool signedIn = true,
    bool? onboarded,
    bool? chatEntered,
    bool online = true,
    bool busy = false,
    String? error,
    double fontScale = 1,
    this.reduceMotion = false,
  }) {
    this.onboarded = onboarded ?? signedIn;
    this.chatEntered = chatEntered ?? this.onboarded;
    connectedAccountId = signedIn ? 'account-a' : null;
    this.online = online;
    this.busy = busy;
    this.error = error;
    this.fontScale = fontScale;
    queuedCount = 0;
    this.conversations = signedIn ? conversations : const [];
  }

  final Map<String, List<ShellMessage>> messagesById;
  final Object _ownAiEpoch = Object();

  @override
  bool reduceMotion = false;

  @override
  List<ShellOwnedAi> get ownAiAccounts =>
      authenticated ? const [sampleCompanion] : const [];

  @override
  bool get ownAiLoaded => authenticated;

  @override
  Object? get ownAiDirectContext => authenticated ? _ownAiEpoch : null;

  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      authenticated && aiAccountId == sampleCompanion.accountId
      ? const ShellOwnAiDirectState(
          phase: ShellOwnAiDirectPhase.ready,
          profileId: 'profile-xiaojing',
          revision: 1,
          enabled: true,
          conversationId: 'xiaojing',
        )
      : const ShellOwnAiDirectState();

  /// Returns the embedded synthetic PNG for any image message, so the image
  /// row and the viewer render real pixels without a host.
  @override
  Future<MessageImage?> openImageAttachment(String messageId) async {
    if (messageId != 'm-linwu-3') return null;
    return MessageImage(
      mime: 'image/png',
      bytes: _sampleImagePng(),
      sha256: 'synthetic-sample',
    );
  }

  @override
  Future<void> selectConversation(String id) async {
    selectedConversationId = id;
    messages = messagesById[id] ?? const [];
    notifyListeners();
  }

  /// Applies [change] and notifies the app.
  void update(void Function(CaptureModel model) change) {
    change(this);
    notifyListeners();
  }

  /// Members that neither this class nor TestShellModel implements.
  @override
  dynamic noSuchMethod(Invocation invocation) {
    debugPrint('CAPTURE_NO_SUCH_METHOD ${invocation.memberName}');
    return super.noSuchMethod(invocation);
  }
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
    // Image messages decode through the real codec asynchronously; give the
    // decoder real time and pump its result before the screenshot.
    await _decodePause(tester);
  }
}

/// Lets real async work (image decoding) finish, then pumps its frames.
Future<void> _decodePause(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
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
