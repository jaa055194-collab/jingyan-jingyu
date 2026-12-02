import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Chat extends AndroidPrivateAiChatPort {
  static const _local = bool.fromEnvironment('CAPTURE_LOCAL');

  @override
  bool get localConfigured => _local;
  @override
  String get aiName => '小鲸';
  @override
  bool get isCurrent => true;
  @override
  bool get busy => false;
  @override
  bool get online => false;
  @override
  bool get initialized => true;
  @override
  String get model => 'private-chat-model';
  @override
  String get endpoint => 'https://provider.example/v1/chat/completions';
  @override
  String get personaName => '小鲸';
  @override
  String get personaText => '温和、简短地陪伴。';
  @override
  int get personaVersion => 3;
  @override
  String? get notice => null;
  @override
  bool get keyConfigured => true;
  @override
  bool get syncEnabled => false;
  @override
  List<PrivateAiExchange> get exchanges => const [
    (user: '今天在家陪你。', assistant: '即使宿主暂时不在，我也会在这里。', seq: null),
  ];
  @override
  int get hostPendingCount => 0;
  @override
  bool localOnlyAt(int index) => true;

  @override
  Future<bool> loadHostProfile() async => false;
  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async => false;
  @override
  Future<bool> send(String text) async => false;
  @override
  Future<void> setSyncEnabled(bool enabled) async {}
  @override
  Future<void> sync() async {}
}

Future<void> _loadFonts() async {
  const cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');
  for (final (family, path) in [
    ('Ahem', cjk),
    ('Roboto', cjk),
    ('MaterialIcons', icons),
  ]) {
    await (FontLoader(family)..addFont(
          Future.value(ByteData.sublistView(File(path).readAsBytesSync())),
        ))
        .load();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('capture real private AI screen in selected routing mode', (
    tester,
  ) async {
    await _loadFonts();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final boundary = GlobalKey();
    final chat = _Chat();
    addTearDown(chat.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: RepaintBoundary(
          key: boundary,
          child: AndroidPrivateAiScreen(chat: chat, onOpenVoiceCall: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    final render =
        boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final bytes = await tester.runAsync(() async {
      final image = await render.toImage();
      try {
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    File(const String.fromEnvironment('CAPTURE_PATH'))
        .writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}
