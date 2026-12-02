// D2「从历史位置发送后不回到最新端」的 Before / After 证据共享 fixture。
//
// 本文件只 import 基线（main d2585e5）也存在的客户端公开 API：生产 ChatPane、
// 生产主题与测试用 ShellViewModel。同一份文件在基线工作树（修复前）和本分支
// （修复后）各跑一次，场景、视口、主题和消息完全相同：
//   1. 进入群聊，发送 7 条 Hello-final-1..7，翻到历史（最新端不可见）；
//   2. 截「发送前：停在历史」；
//   3. 在输入框发送 Hello-final-9，宿主稍后（250ms，模拟真实 runtime 的
//      submit 只回执、正典消息行要等下一次历史同步才落本地）才把该行合并进列表；
//   4. 截「发送后」：修复前视口仍在历史、看不到 Hello-final-9；修复后视口回到
//      最新端并显示 Hello-final-9。
//
// 捕获是真实 Flutter 渲染：RepaintBoundary.toImage() 输出生产 ChatPane 的像素，
// 字体用本机 SimHei 与 SDK MaterialIcons；视口 392x800 DPR1 浅色（等于验收机
// HUAWEI <redacted-device> 的 1176x2400 物理像素 / 3）。不连接宿主、不发声音、不含
// 真实用户数据。

import 'dart:async';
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

const d2GroupId = 'group-final';
const d2GroupTitle = 'QA-Final-Acceptance-Group-Long-Name';

/// Mirrors the acceptance group: a long own-message history, newest at the
/// bottom. The count is large enough that the reversed headless list scrolls
/// at 392x800, so "send from history" is the same state as on the device.
void configureD2CaptureModel(TestShellModel model, {int history = 30}) {
  model.connectedAccountId = 'fixture-owner';
  model.ready = true;
  model.onboarded = true;
  model.chatEntered = true;
  model.online = true;
  model.busy = false;
  model.queuedCount = 0;
  model.conversations = const [
    ShellConversation(
      id: d2GroupId,
      title: d2GroupTitle,
      kind: 'group',
      ownerAccountId: 'fixture-owner',
    ),
  ];
  model.selectedConversationId = d2GroupId;
  model.messages = [
    for (var number = 1; number <= history; number++)
      ShellMessage(
        id: 'hello-$number',
        text: 'Hello-final-$number',
        outgoing: true,
        status: '已发送',
      ),
  ];
}

/// Reproduces the real send ordering: the composer empties now, the send
/// returns after the host acknowledgement, and the canonical row is only
/// merged into the local list on a later history sync.
class D2CaptureModel extends TestShellModel {
  D2CaptureModel({int history = 30}) {
    configureD2CaptureModel(this, history: history);
  }

  @override
  Future<void> sendMessage() async {
    final text = draft;
    updateDraft('');
    Timer(const Duration(milliseconds: 250), () {
      messages = [
        ...messages,
        ShellMessage(
          id: 'canonical-${messages.length}',
          text: text,
          outgoing: true,
          status: '已发送',
        ),
      ];
      notifyListeners();
    });
  }
}

ThemeData buildD2CaptureTheme() => buildAppTheme(Brightness.light);

Widget buildD2CaptureApp({
  required GlobalKey boundary,
  required ShellViewModel model,
}) => RepaintBoundary(
  key: boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildD2CaptureTheme(),
    home: Scaffold(
      body: ListenableBuilder(
        listenable: model,
        builder: (_, _) => ChatPane(model: model, onBack: () {}),
      ),
    ),
  ),
);

/// Loads SimHei as every text family and MaterialIcons for deterministic glyphs.
Future<void> loadD2CaptureFonts({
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

const d2CaptureSize = Size(392, 800);

void useD2CaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = d2CaptureSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Captures the real Flutter render tree under `RepaintBoundary` to a PNG and
/// asserts the exact logical size before writing.
Future<void> captureD2Boundary(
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
