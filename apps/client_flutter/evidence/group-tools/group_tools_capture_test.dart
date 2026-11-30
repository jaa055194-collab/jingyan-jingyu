// 阶段六：群工具入口 Before/After 证据驱动（同一文件可在 fa83b0a 基线运行）。
//
// 场景：真实 `WhaleChatApp` + `TestShellModel`（`test/ui_test.dart`），390×844 DPR1 浅色，
// 合成群会话「阶段六冒烟群」，从会话列表进入群聊，截取聊天页顶部动作区 + 输入区。
// Before（fa83b0a）没有「群工具」入口；After 有 `open-group-tools`。
//
// 运行（在 apps/client_flutter 下）：
//   flutter test --no-pub evidence/group-tools/group_tools_capture_test.dart `
//     --dart-define=CAPTURE_MODE=before `
//     --dart-define=CAPTURE_DIR=<输出目录> `
//     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf `
//     --dart-define=CAPTURE_ICON_FONT=<Flutter>\bin\cache\artifacts\material_fonts\materialicons-regular.otf
//
// 本驱动只使用基线已存在的公开 API（WhaleChatApp / ShellViewModel / TestShellModel /
// ShellConversation / Key('composer')），新 widget 一律不 import，保证 before 模式可编译。
import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;

const _groupId = 'group-phase6-smoke';
const _groupTitle = '阶段六冒烟群';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture group chat header/composer for before and after', (
    tester,
  ) async {
    const mode = String.fromEnvironment('CAPTURE_MODE');
    const dir = String.fromEnvironment('CAPTURE_DIR');
    const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
    const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
    if (mode.isEmpty || dir.isEmpty) {
      // 普通 `flutter test` 全量运行时不产出证据，直接跳过。
      return;
    }
    expect(mode, anyOf('before', 'after'), reason: 'CAPTURE_MODE must be before|after');
    expect(cjk, isNotEmpty, reason: 'CAPTURE_CJK_FONT missing');
    expect(icons, isNotEmpty, reason: 'CAPTURE_ICON_FONT missing');

    for (final (family, font) in [
      ('Roboto', cjk),
      ('Ahem', cjk),
      ('MaterialIcons', icons),
    ]) {
      final bytes = File(font).readAsBytesSync();
      await (FontLoader(
        family,
      )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    }
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    final model = TestShellModel()
      ..ready = true
      ..onboarded = true
      ..online = true
      ..locked = false
      ..busy = false
      ..themeMode = ThemeMode.light
      ..connectedAccountId = 'account-phase6-owner'
      ..conversations = const [
        ShellConversation(
          id: _groupId,
          title: _groupTitle,
          preview: '群工具与闪照',
          unread: 1,
          kind: 'group',
          ownerAccountId: 'account-phase6-owner',
        ),
        ShellConversation(id: 'direct-1', title: '小鲸', preview: '晚上好'),
      ];

    final boundary = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(key: boundary, child: WhaleChatApp(model: model)),
    );
    await tester.pumpAndSettle();

    // 移动端布局：从会话列表进入群聊。
    await tester.tap(find.text(_groupTitle));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('composer')), findsOneWidget);
    expect(find.text(_groupTitle), findsWidgets);

    if (mode == 'before') {
      expect(
        find.byKey(const Key('open-group-tools')),
        findsNothing,
        reason: 'baseline must not have the group tools entry',
      );
    } else {
      expect(
        find.byKey(const Key('open-group-tools')),
        findsOneWidget,
        reason: 'candidate must show the group tools entry in a group chat',
      );
    }
    expect(tester.takeException(), isNull);

    final file = File('$dir/$mode-chat-group-390x844-light.png');
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final png = (await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        expect((image.width, image.height), (390, 844));
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    }))!;
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
    );
    // ignore: avoid_print
    print('CAPTURE_PNG ${file.uri.pathSegments.last}');
  });
}
