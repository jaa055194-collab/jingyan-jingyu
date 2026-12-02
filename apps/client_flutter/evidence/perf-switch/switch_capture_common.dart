// 「切换字体大小 / 背景色」Before / After 视觉证据共享 fixture。
//
// 本文件只 import 基线（main 826c842）也存在的客户端公开 API：生产
// `WhaleChatApp`、生产 ShellViewModel 类型与测试用 TestShellModel。同一份文件
// 在基线工作树（修复前）和本分支（修复后）各跑一次，场景、视口、主题和消息
// 完全相同：
//   1. 浅色主题、100% 字体：聊天页；截图。
//   2. 切到 150% 字体（同一帧完成布局）：截图。
//   3. 回到 100%，从浅色切到深色，在切换后 100ms 截图：
//      修复前是默认 200ms 主题过渡的中段（颜色仍在插值）；修复后同一时刻已
//      是最终深色（不再有过渡帧）。
//   4. 过渡结束后的深色聊天页：截图。
//
// 捕获是真实 Flutter 渲染：RepaintBoundary.toImage() 输出生产 shell 的像素，
// 字体用本机 SimHei 与 SDK MaterialIcons；视口 392x800 DPR1（等于验收机
// HUAWEI <redacted-device> 1176x2400 物理像素 / 3）。不连接宿主、无真实用户数据。

import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const captureSize = Size(392, 800);

/// A small fixed chat: enough rows that the text relayout on a font switch is
/// representative, with CJK/English mixed text and both message sides.
void configureCaptureModel(TestShellModel model) {
  model.connectedAccountId = 'fixture-owner';
  model.onboarded = true;
  model.chatEntered = true;
  model.ready = true;
  model.online = true;
  model.busy = false;
  model.queuedCount = 0;
  model.conversations = const [
    ShellConversation(id: 'group', title: '性能验收群'),
    ShellConversation(id: 'other', title: '另一个会话'),
  ];
  model.selectedConversationId = 'group';
  model.messages = [
    for (var i = 1; i <= 14; i++)
      ShellMessage(
        id: 'm$i',
        text: i.isEven
            ? '晚上好，今天辛苦啦。这是第 $i 条用于对比字体大小与背景颜色的消息。'
            : '收到收到，第 $i 条回复：The quick brown fox jumps over the lazy dog.',
        outgoing: i.isOdd,
        sentAt: DateTime.utc(2026, 12, 2, 12).add(Duration(minutes: i)),
      ),
  ];
}

class CaptureModel extends TestShellModel {
  CaptureModel() {
    configureCaptureModel(this);
  }

  /// Keep the fixture history when the shell opens the conversation; the base
  /// test double replaces messages with a single synthetic row.
  @override
  Future<void> selectConversation(String id) async {
    selectedConversationId = id;
    notifyListeners();
  }

  void applyFontScale(double value) {
    fontScale = value;
    notifyListeners();
  }

  void applyThemeMode(ThemeMode value) {
    themeMode = value;
    notifyListeners();
  }
}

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
  tester.view.physicalSize = captureSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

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
      expect((image.width, image.height), (392, 800));
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      expect(data, isNotNull);
      return data!;
    } finally {
      image.dispose();
    }
  });
  final bytes = png!.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes);
  expect(bytes.length, greaterThan(5000), reason: '$fileName looks empty');
  final directoryFile = Directory(directory)..createSync(recursive: true);
  final file = File('${directoryFile.path}/$fileName');
  file.writeAsBytesSync(bytes);
  // ignore: avoid_print
  print('CAPTURE_PNG ${file.path} ${bytes.length} bytes');
}

/// Writes the four captures for the running revision into [directory].
Future<void> captureSwitchScenarios(
  WidgetTester tester,
  String directory,
) async {
  final boundary = GlobalKey();
  final model = CaptureModel();
  await tester.pumpWidget(
    RepaintBoundary(
      key: boundary,
      child: WhaleChatApp(model: model),
    ),
  );
  await tester.pumpAndSettle();
  // The narrow shell starts on the conversation list; open the fixture chat so
  // the captures show the message surface the acceptance report measured.
  await tester.tap(find.text('性能验收群'));
  await tester.pumpAndSettle();

  // 1. light theme, 100% text.
  await captureBoundary(
    tester,
    boundary,
    directory,
    'perf-1-chat-light-100-392x800.png',
  );

  // 2. light theme, 150% text: same conversation and viewport.
  model.applyFontScale(1.5);
  await tester.pumpAndSettle();
  await captureBoundary(
    tester,
    boundary,
    directory,
    'perf-2-chat-light-150-392x800.png',
  );

  // 3. back to 100%, then paint the background dark and capture 100 ms later:
  //    the baseline is mid-transition, the fixed tree is already final.
  model.applyFontScale(1.0);
  await tester.pumpAndSettle();
  model.applyThemeMode(ThemeMode.dark);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await captureBoundary(
    tester,
    boundary,
    directory,
    'perf-3-theme-switch-plus100ms-392x800.png',
  );

  // 4. the settled dark theme.
  await tester.pumpAndSettle();
  await captureBoundary(
    tester,
    boundary,
    directory,
    'perf-4-chat-dark-100-392x800.png',
  );
}
