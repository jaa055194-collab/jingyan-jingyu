import 'dart:io';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:client_flutter/features/plugins/plugin_document.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _CaptureChat extends AndroidPrivateAiChatPort {
  var activeMode = PrivateAiChatMode.chat;
  @override
  String get aiName => '潮汐';
  @override
  bool get isCurrent => true;
  @override
  bool get busy => false;
  @override
  bool get online => true;
  @override
  bool get initialized => true;
  @override
  String? get model => 'synthetic-chat';
  @override
  String? get endpoint => 'https://model.example.test/v1/chat/completions';
  @override
  String? get personaName => '潮汐';
  @override
  String? get personaText => '温柔但有边界，回答自然、简洁。';
  @override
  int? get personaVersion => 7;
  @override
  String? get notice => null;
  @override
  bool get keyConfigured => true;
  @override
  bool get syncEnabled => false;
  @override
  PrivateAiChatMode get mode => activeMode;
  @override
  bool setMode(PrivateAiChatMode next) {
    activeMode = next;
    notifyListeners();
    return true;
  }

  @override
  List<PrivateAiExchange> get exchanges => const [
    (user: '今天把插件文档整理一下。', assistant: '好，我会先把需求和工作台草案理清。', seq: 12),
  ];
  @override
  Future<bool> loadHostProfile() async => true;
  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async => true;
  @override
  Future<bool> send(String text) async => true;
  @override
  Future<void> setSyncEnabled(bool enabled) async {}
  @override
  Future<void> sync() async {}
}

Future<void> _loadFont() async {
  final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
  if (!font.existsSync()) return;
  final bytes = font.readAsBytesSync();
  final iconFont = File(
    '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf',
  );
  if (iconFont.existsSync()) {
    await (FontLoader('MaterialIcons')
          ..addFont(Future.value(ByteData.sublistView(iconFont.readAsBytesSync()))))
        .load();
  }
  for (final family in ['Ahem', 'Roboto']) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(bytes))))
        .load();
  }
}

void main() {
  const capture = bool.fromEnvironment('WORK_MODES_AFTER');
  testWidgets('after work mode and local document preview 390x844 light', (
    tester,
  ) async {
    await _loadFont();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final chat = _CaptureChat();
    addTearDown(chat.dispose);
    const imageKey = Key('work-modes-capture');
    Widget app({PluginDocumentPayload? document}) => RepaintBoundary(
      key: imageKey,
      child: MaterialApp(
        theme: buildAppTheme(Brightness.light),
        home: AndroidPrivateAiScreen(
          chat: chat,
          onOpenWorkbench: () {},
          document: document,
          onDismissDocument: () {},
        ),
      ),
    );
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('private-ai-mode-selector')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('private-ai-mode-work')));
    await tester.tap(find.byKey(const Key('private-ai-mode-work')));
    await tester.pumpAndSettle();
    expect(chat.mode, PrivateAiChatMode.work);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile('../evidence/work-modes/after-work-390x844-light.png'),
    );

    await tester.pumpWidget(
      app(
        document: PluginDocumentPayload(
          name: '项目汇报.docx',
          mime:
              'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
          bytes: Uint8List.fromList(const [80, 75, 3, 4]),
          previewTitle: '项目汇报',
          previewLines: const [
            '目标：安卓本地制作与预览',
            '进展：生成真实 OOXML',
            '下一步：真机验收',
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(imageKey),
      matchesGoldenFile(
        '../evidence/work-modes/after-document-390x844-light.png',
      ),
    );
  }, skip: !capture);
}
