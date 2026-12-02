// CR-04 情绪天气 Before/After 证据的共享合成 fixture 与捕获工具。
//
// 本文件只 import 基线（7d8e8b4，树等于 upstream main d7fb89e5）也存在的
// 客户端公开 API，因此同一份文件可被 Before 驱动（在基线工作树中运行）和
// After 驱动共同使用。会话、消息、账号与天气均是合成值；不连接真实宿主、
// 不读取本机用户数据、不发声音、不生成网络图片。
//
// 证据是真实 Flutter 渲染：生产 ChatPane 由 RepaintBoundary.toImage() 逐像素
// 输出，字体用本机 SimHei 与 SDK MaterialIcons，视口固定 390x844 DPR1 浅色。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const captureOwnerId = 'fixture-owner';
const captureAiAccountId = 'fixture-ai-account';
const captureAiDisplayName = '小鲸';
const captureConversationId = 'canonical-owner-ai-direct';
const captureConversationTitle = '小鲸';
const captureFriendConversationId = 'direct-friend';
const captureGroupConversationId = 'group-1';

/// 宿主契约里的 2026-12-02 日键；宿主按客户端 UTC offset 计算，客户端不传日期。
const captureDayKey = '2026-12-02';

const captureMessages = <ShellMessage>[
  ShellMessage(
    id: 'message-1',
    text: '今天也在忙，晚点再聊。',
    outgoing: true,
    status: '已发送',
  ),
  ShellMessage(id: 'message-2', text: '好，我先去忙；记得喝水。', status: '已发送'),
];

const captureConversations = <ShellConversation>[
  ShellConversation(
    id: captureConversationId,
    title: captureConversationTitle,
    preview: '好，我先去忙；记得喝水。',
    kind: 'direct',
    ownerAccountId: captureOwnerId,
  ),
  ShellConversation(
    id: captureFriendConversationId,
    title: '好友',
    preview: '周末见。',
    kind: 'direct',
  ),
  ShellConversation(
    id: captureGroupConversationId,
    title: 'QA-Group',
    preview: '今天开会吗？',
    kind: 'group',
  ),
];

/// 真实宿主今日天气路由的精确响应（enabled + 双方各一条 entry）。
Map<String, Object?> captureMoodTodayJson({
  bool enabled = true,
  String? ownerWeather = 'sunny',
  String? aiWeather = 'rainy',
  String dayKey = captureDayKey,
}) => <String, Object?>{
  'enabled': enabled,
  'dayKey': dayKey,
  'owner': ownerWeather == null
      ? null
      : captureMoodEntryJson(
          subject: 'owner',
          weather: ownerWeather,
          source: 'manual',
          dayKey: dayKey,
        ),
  'ai': aiWeather == null
      ? null
      : captureMoodEntryJson(
          subject: 'ai',
          weather: aiWeather,
          source: 'life_engine',
          dayKey: dayKey,
        ),
};

Map<String, Object?> captureMoodEntryJson({
  required String subject,
  required String weather,
  required String source,
  String dayKey = captureDayKey,
}) => <String, Object?>{
  'subject': subject,
  'weather': weather,
  'source': source,
  'dayKey': dayKey,
  'updatedAt': '2026-12-02T01:02:03.000Z',
};

/// 真实宿主设置路由的精确响应。
Map<String, Object?> captureMoodSettingsJson({
  bool enabled = true,
  bool allowInferred = false,
  bool allowCare = false,
}) => <String, Object?>{
  'enabled': enabled,
  'allowInferred': allowInferred,
  'allowCare': allowCare,
};

/// 只读选择器：让 Before（无 moods 接线）和 After（接线后同一会话）使用同一套
/// 会话、消息和选中项。Before 驱动调用它也不引用任何 After-only 符号。
void configureMoodCaptureModel(TestShellModel model) {
  model.connectedAccountId = captureOwnerId;
  model.ready = true;
  model.onboarded = true;
  model.chatEntered = true;
  model.online = true;
  model.busy = false;
  model.queuedCount = 0;
  model.conversations = captureConversations;
  model.selectedConversationId = captureConversationId;
  model.messages = captureMessages;
}

/// 证据用主题：生产 [buildAppTheme]，只额外把 chip 标签文字的字体族显式指到
/// 已加载的 SimHei。原因仅是 headless flutter_test 在 fontFamily 为空时使用的
/// 引擎默认字体不含 CJK 字形（真机上该默认字体由系统提供、可显示中文）；
/// 颜色、字号、间距和布局仍完全来自生产主题。
ThemeData buildMoodCaptureTheme() {
  final ThemeData base = buildAppTheme(Brightness.light);
  return base.copyWith(
    chipTheme: base.chipTheme.copyWith(
      labelStyle: base.chipTheme.labelStyle?.copyWith(fontFamily: 'Roboto'),
    ),
  );
}

/// 把生产 ChatPane 放进最小的真实 Flutter 宿主：浅色主题、Scaffold、390x844。
/// RepaintBoundary 包住整个 MaterialApp，因此底部面板等 overlay 也会被捕获；
/// 为证据可读关闭 debug 角标（与应用启动屏无关）。
Widget buildMoodCaptureApp({
  required GlobalKey boundary,
  required ShellViewModel model,
}) => RepaintBoundary(
  key: boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildMoodCaptureTheme(),
    home: Scaffold(
      body: ListenableBuilder(
        listenable: model,
        builder: (_, _) => ChatPane(model: model, onBack: () {}),
      ),
    ),
  ),
);

/// Loads SimHei as every text family and MaterialIcons for deterministic glyphs.
Future<void> loadCaptureFonts({
  required String cjkPath,
  required String iconPath,
}) async {
  for (final (family, path) in <(String, String)>[
    ('Roboto', cjkPath),
    ('Ahem', cjkPath),
    ('FlutterTest', cjkPath),
    ('MaterialIcons', iconPath),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

void useCaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Captures the real Flutter render tree under `RepaintBoundary` to a PNG and
/// asserts the exact logical size before writing. Re-decodes the bytes once to
/// prove the file is a non-empty, non-uniform image.
Future<void> captureBoundary(
  WidgetTester tester,
  GlobalKey boundary,
  String directory,
  String fileName,
) async {
  expect(
    tester.takeException(),
    isNull,
    reason: 'no exception before $fileName',
  );
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final png = await tester.runAsync(() async {
    final image = await painter.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      return data!;
    } finally {
      image.dispose();
    }
  });
  final bytes = png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  expect(bytes.length, greaterThan(5000), reason: '$fileName looks empty');
  final decoded = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(bytes);
    try {
      final frame = await codec.getNextFrame();
      final data = await frame.image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      );
      try {
        expect(data, isNotNull);
        final raw = data!.buffer.asUint8List(
          data.offsetInBytes,
          data.lengthInBytes,
        );
        final first = raw.sublist(0, 4);
        var varied = false;
        for (var offset = 4; offset + 4 <= raw.length; offset += 4) {
          if (raw[offset] != first[0] ||
              raw[offset + 1] != first[1] ||
              raw[offset + 2] != first[2]) {
            varied = true;
            break;
          }
        }
        expect(varied, isTrue, reason: '$fileName is a flat/black frame');
        return true;
      } finally {
        frame.image.dispose();
      }
    } finally {
      codec.dispose();
    }
  });
  expect(decoded, isTrue);
  final directoryFile = Directory(directory)..createSync(recursive: true);
  final file = File('${directoryFile.path}/$fileName');
  file.writeAsBytesSync(bytes);
  // ignore: avoid_print
  print('CAPTURE_PNG ${file.path} ${bytes.length} bytes');
}
