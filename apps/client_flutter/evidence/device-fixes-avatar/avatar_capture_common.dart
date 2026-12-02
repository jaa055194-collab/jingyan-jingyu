// 形象创建接口（首次设置「选择你的形象」）Before / After 证据共享 fixture。
//
// 同一份文件在基线（main d2585e5，`ClientRuntime.chooseCharacter` 直接 throw）
// 与本分支（接入宿主 world avatar create+enable）各跑一次，场景、视口、主题、
// 字体完全相同：初次设置第 2 步「选择你的形象」→ 点「下一步」→ 截结果页。
//   - Before：错误条「宿主人物创建接口尚未提供，无法保存形象」，停在 2/3；
//   - After ：进入第 3 步「创建你的房间」。
//
// 捕获是真实 Flutter 渲染 + 真实 ClientRuntime（假宿主 serve 真实 HTTP 形状的
// 响应），生产 OnboardingScreen 由 RepaintBoundary.toImage() 输出；字体用本机
// SimHei 与 SDK MaterialIcons；视口 392x800 DPR1 浅色。不连接真实宿主、不含
// 真实用户数据。

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/onboarding/onboarding_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/runtime_auth_test.dart' show Fixture;

const avatarCaptureId = 'av-capture';

Map<String, Object?> avatarCaptureProfileJson({
  required int profileRev,
  String kind = 'vrm',
  String modelId = 'whale',
}) => {
  'avatarId': avatarCaptureId,
  'ownerId': 'alice',
  'kind': kind,
  'modelId': modelId,
  'profileRev': profileRev,
  'updatedAt': '2026-12-02T00:00:00.000Z',
};

/// Fake host for the avatar slice: minimal conversation reads plus the two
/// mounted avatar routes; everything else keeps the fixture 404.
class AvatarCaptureHost {
  AvatarCaptureHost(this.fixture);

  final Fixture fixture;

  static Future<AvatarCaptureHost> start() async {
    final fixture = await Fixture.create();
    addTearDown(fixture.cleanup);
    final host = AvatarCaptureHost(fixture);
    fixture.secure = jsonEncode(fixture.session());
    fixture.serve = host.serve;
    return host;
  }

  Future<ClientRuntime> open() async {
    final runtime = ClientRuntime();
    addTearDown(runtime.dispose);
    await runtime.initialize();
    runtime.reconnect?.cancel();
    await runtime.refreshConversations();
    return runtime;
  }

  Future<void> serve(HttpRequest request) async {
    final path = request.uri.path;
    final method = request.method;
    if (method == 'POST') {
      await utf8.decoder.bind(request).join();
    } else {
      await request.drain<void>();
    }
    if (method == 'GET' && path == Routes.hostInfo) {
      return fixture.reply(request, {'error': 'forbidden'}, status: 403);
    }
    if (method == 'GET' && path == Routes.conversations) {
      return fixture.reply(request, {'conversations': []});
    }
    if (method == 'GET' && path == Routes.directConversations) {
      return fixture.reply(request, {'conversations': []});
    }
    if (method == 'POST' && path == Routes.worldAvatars) {
      return fixture.reply(request, avatarCaptureProfileJson(profileRev: 1));
    }
    if (method == 'POST' && path.endsWith('/enable')) {
      return fixture.reply(request, avatarCaptureProfileJson(profileRev: 2));
    }
    return fixture.reply(request, {'error': 'not_found'}, status: 404);
  }
}

ThemeData buildAvatarCaptureTheme() => buildAppTheme(Brightness.light);

Widget buildAvatarCaptureApp({
  required GlobalKey boundary,
  required ShellViewModel model,
}) => RepaintBoundary(
  key: boundary,
  child: MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: buildAvatarCaptureTheme(),
    home: ListenableBuilder(
      listenable: model,
      builder: (_, _) => OnboardingScreen(model: model, initialStep: 1),
    ),
  ),
);

/// Loads SimHei as every text family and MaterialIcons for deterministic glyphs.
Future<void> loadAvatarCaptureFonts({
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

const avatarCaptureSize = Size(392, 800);

void useAvatarCaptureViewport(WidgetTester tester) {
  tester.view.physicalSize = avatarCaptureSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

/// Captures the real Flutter render tree under `RepaintBoundary` to a PNG and
/// asserts the exact logical size before writing.
Future<void> captureAvatarBoundary(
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
