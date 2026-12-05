import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Chat extends AndroidPrivateAiChatPort {
  @override
  String get aiName => '琉璃鲸';
  @override
  bool isCurrent = true;
  @override
  bool busy = false;
  @override
  bool online = true;
  @override
  bool initialized = true;
  @override
  String? model = 'reef/chat-v3';
  @override
  String? endpoint = 'https://model.example.test/v1/chat/completions';
  @override
  String? personaName = '潮汐';
  @override
  String? personaText = '温和地倾听，回答保持简短。';
  @override
  int? personaVersion = 7;
  @override
  String? notice;
  @override
  bool keyConfigured = true;
  @override
  bool syncEnabled = false;
  @override
  List<PrivateAiExchange> exchanges = [];
  @override
  bool streamEnabled = false;
  @override
  String? pendingUserText;
  @override
  String pendingAssistantText = '';

  final streamChoices = <bool>[];

  void changed() => notifyListeners();

  @override
  Future<void> setStreamEnabled(bool enabled) async {
    streamChoices.add(enabled);
    streamEnabled = enabled;
    changed();
  }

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

Future<void> _open(WidgetTester tester, _Chat chat) async {
  addTearDown(chat.dispose);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff16776e)),
      ),
      home: AndroidPrivateAiScreen(chat: chat),
    ),
  );
  await tester.pump();
}

void main() {
  testWidgets('私聊设置里的流式开关默认关闭并可切换', (tester) async {
    final chat = _Chat();
    await _open(tester, chat);
    await tester.tap(find.byKey(const Key('private-ai-menu')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('private-ai-streaming-settings')));
    await tester.pumpAndSettle();

    expect(find.text('AI 流式回答'), findsOneWidget);
    final toggle = find.byKey(const Key('private-ai-streaming-switch'));
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    expect(find.text('已关闭：整段返回'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(chat.streamChoices, [true]);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    expect(find.text('已开启：边生成边显示'), findsOneWidget);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(chat.streamChoices, [true, false]);
  });

  testWidgets('发送中的回合立即显示，流式文本随增量更新并在结束后消失', (tester) async {
    final chat = _Chat();
    await _open(tester, chat);
    expect(find.byKey(const Key('private-ai-pending-hint')), findsNothing);

    chat
      ..pendingUserText = '今天怎么样'
      ..pendingAssistantText = '';
    chat.changed();
    await tester.pump();
    expect(find.text('今天怎么样'), findsOneWidget);
    expect(find.text('正在等待模型回复…'), findsOneWidget);
    expect(find.byKey(const Key('private-ai-pending-hint')), findsOneWidget);

    chat
      ..streamEnabled = true
      ..pendingAssistantText = '今天';
    chat.changed();
    await tester.pump();
    expect(find.text('今天'), findsOneWidget);
    expect(find.text('正在等待模型回复…'), findsNothing);

    chat.pendingAssistantText = '今天不错';
    chat.changed();
    await tester.pump();
    expect(find.text('今天不错'), findsOneWidget);

    chat
      ..pendingUserText = null
      ..pendingAssistantText = '';
    chat.changed();
    await tester.pump();
    expect(find.text('今天怎么样'), findsNothing);
    expect(find.text('今天不错'), findsNothing);
    expect(find.byKey(const Key('private-ai-pending-hint')), findsNothing);
  });
}
