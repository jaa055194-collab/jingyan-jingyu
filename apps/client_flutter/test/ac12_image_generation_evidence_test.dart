import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:flutter/services.dart';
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

class _EvidenceModel extends TestShellModel {
  _EvidenceModel() {
    connectedAccountId = 'owner';
    selectedConversationId = 'conversation-1';
    online = true;
    conversations = const [
      ShellConversation(id: 'conversation-1', title: '小鲸', kind: 'direct'),
    ];
  }

  @override
  Future<ImageGenerationSettings?> imageGenerationSettingsFor(
    String conversationId,
  ) async => _settings;
}

void main() {
  const capture = bool.fromEnvironment('CAPTURE_AC12');
  const baseline = bool.fromEnvironment('AC12_BASELINE');
  testWidgets('AC-12 real Flutter chat/workbench comparison', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final font = File('${Platform.environment['WINDIR']}/Fonts/msyh.ttc');
    if (font.existsSync()) {
      final bytes = font.readAsBytesSync();
      for (final family in ['Ahem', 'Roboto']) {
        await (FontLoader(
          family,
        )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
    }
    final icons = File(
      'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
    );
    if (icons.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(
            Future.value(ByteData.sublistView(icons.readAsBytesSync())),
          ))
          .load();
    }
    final model = _EvidenceModel();
    addTearDown(model.dispose);
    final appTheme = buildAppTheme(Brightness.light);
    const boundary = Key('ac12-evidence');
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: appTheme.copyWith(
            chipTheme: appTheme.chipTheme.copyWith(
              labelStyle: const TextStyle(fontFamily: 'Roboto'),
            ),
          ),
          home: Scaffold(body: ChatPane(model: model)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await expectLater(
      find.byKey(boundary),
      matchesGoldenFile(
        baseline
            ? '../evidence/ac12-chat-before-53177f7.png'
            : '../evidence/ac12-chat-after.png',
      ),
    );
    if (!baseline) {
      await tester.tap(find.byKey(const Key('image-generation-command')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('image-prompt')),
        '一座漂浮在海上的玻璃图书馆，清晨，柔和光线',
      );
      await tester.tap(find.byKey(const Key('image-advanced')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await expectLater(
        find.byKey(boundary),
        matchesGoldenFile('../evidence/ac12-workbench-after.png'),
      );
    }
  }, skip: !capture);
}
