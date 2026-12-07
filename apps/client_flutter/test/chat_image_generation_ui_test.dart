import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const _settings = ImageGenerationSettings(
  ownerId: 'owner',
  aiProfileId: 'profile-1',
  imageEnabled: true,
  onUserRequest: true,
  chatUnprompted: false,
  diaryIllustration: false,
  momentIllustration: false,
  stickerGeneration: false,
  selfieShare: false,
  proactiveToOwner: false,
  toFriends: false,
  approvalRequired: true,
  dailyCap: 5,
  generateImageVisible: true,
);

final _record = GeneratedImageRecord(
  id: 'generation-1',
  ownerId: 'owner',
  aiProfileId: 'profile-1',
  requestId: 'request-1',
  status: 'completed',
  scene: 'user_request',
  usageDay: '2026-12-07',
  providerId: 'provider-1',
  model: 'image-model',
  attachmentId: 'attachment-1',
  policyCategory: null,
  generated: true,
  generatedLabel: '生成',
  createdAt: DateTime.parse('2026-12-07T00:00:00Z'),
  completedAt: DateTime.parse('2026-12-07T00:00:01Z'),
);

class _ImageChatModel extends TestShellModel {
  _ImageChatModel({ImageGenerationSettings? settings = _settings})
    : imageSettings = settings {
    connectedAccountId = 'owner';
    selectedConversationId = 'conversation-1';
    online = true;
    conversations = const [
      ShellConversation(id: 'conversation-1', title: '小鲸', kind: 'direct'),
    ];
  }

  ImageGenerationSettings? imageSettings;
  final requests = <Map<String, Object?>>[];
  int ordinarySends = 0;

  @override
  Future<ImageGenerationSettings?> imageGenerationSettingsFor(
    String conversationId,
  ) async => imageSettings;

  @override
  Future<GeneratedImageRecord?> generateImageFor(
    String conversationId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    requests.add({
      'conversationId': conversationId,
      'prompt': prompt,
      'negativePrompt': negativePrompt,
      'style': style,
      'aspectRatio': aspectRatio,
      'seed': seed,
    });
    messages = [
      ...messages,
      const ShellMessage(
        id: 'generated-message',
        text: '图片',
        imageAttachment: true,
        attachmentId: 'attachment-copy',
        generated: true,
        generatedLabel: '生成',
      ),
    ];
    notifyListeners();
    return _record;
  }

  @override
  Future<void> sendMessage() async {
    ordinarySends++;
    await super.sendMessage();
  }
}

Future<_ImageChatModel> _pump(
  WidgetTester tester, {
  ImageGenerationSettings? settings = _settings,
  Brightness brightness = Brightness.light,
  double textScale = 1,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final model = _ImageChatModel(settings: settings);
  addTearDown(model.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(brightness),
      home: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (context, _) => ChatPane(model: model),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

void main() {
  testWidgets('unavailable /画图 stays hidden', (tester) async {
    final model = await _pump(tester, settings: null);
    expect(find.byKey(const Key('image-generation-command')), findsNothing);
    expect(model.requests, isEmpty);
  });

  testWidgets('visible workbench submits prompt and advanced fields', (
    tester,
  ) async {
    final model = await _pump(tester);
    final entry = find.byKey(const Key('image-generation-command'));
    expect(entry, findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('image-generation-workbench')), findsOneWidget);
    await tester.enterText(
      find.byKey(const Key('image-prompt')),
      '一座漂浮在海上的玻璃图书馆',
    );
    await tester.tap(find.byKey(const Key('image-advanced')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('image-negative-prompt')),
      '模糊，文字',
    );
    await tester.enterText(find.byKey(const Key('image-style')), '水彩');
    await tester.tap(find.byKey(const Key('image-ratio-16:9')));
    await tester.enterText(find.byKey(const Key('image-seed')), '7');
    await tester.tap(find.byKey(const Key('image-generate')));
    await tester.pumpAndSettle();

    expect(model.ordinarySends, 0);
    expect(model.requests.single, {
      'conversationId': 'conversation-1',
      'prompt': '一座漂浮在海上的玻璃图书馆',
      'negativePrompt': '模糊，文字',
      'style': '水彩',
      'aspectRatio': '16:9',
      'seed': 7,
    });
    expect(
      find.byKey(const Key('generated-label-generated-message')),
      findsOneWidget,
    );
  });

  testWidgets('manually typed unavailable command never becomes plain chat', (
    tester,
  ) async {
    final model = await _pump(tester, settings: null);
    await tester.enterText(find.byKey(const Key('composer')), '/画图 一只鲸鱼');
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.send))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.byTooltip('发送'));
    await tester.pumpAndSettle();
    expect(model.ordinarySends, 0);
    expect(model.requests, isEmpty);
    expect(find.text('画图工具未绑定或已关闭'), findsOneWidget);
    expect(model.draft, '/画图 一只鲸鱼');
  });

  testWidgets('workbench remains usable in dark mode with 200% text', (
    tester,
  ) async {
    await _pump(tester, brightness: Brightness.dark, textScale: 2);
    await tester.tap(find.byKey(const Key('image-generation-command')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('image-generation-workbench')), findsOneWidget);
    await tester.tap(find.byKey(const Key('image-advanced')));
    await tester.pumpAndSettle();
    final generate = find.byKey(const Key('image-generate'));
    await tester.ensureVisible(generate);
    expect(generate.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
