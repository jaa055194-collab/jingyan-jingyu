// AFTER evidence capture for R3/A3: a canonical chat `file` message bubble.
//
// AFTER (this PR): the real `ChatPane` renders the shared
// `ChatFileDownloadCard` with the deterministic refId, download / verify /
// save / share; a plain text message stays unchanged. The paired BEFORE capture
// is `chat_file_before_capture_test.dart` on main@92a01526, where the same file
// message fell through to plain text with no download affordance. Uses a plain
// `TestShellModel` (no runtime, no network).
//
// From `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=CAPTURE_STAGE=before|after \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/A3/capture/chat_file_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../../../test/ui_test.dart' show TestShellModel;

class _ChatModel extends TestShellModel {
  _ChatModel() {
    connectedAccountId = 'owner';
    online = true;
    queuedCount = 0;
    conversations = const [
      ShellConversation(id: 'a', title: '林雾', kind: 'direct'),
    ];
    selectedConversationId = 'a';
    messages = const <ShellMessage>[
      ShellMessage(
        id: 'msg_0123456789abcdef',
        text: '季度报告.pdf',
        attachmentId: 'att_0123456789abcdef',
        attachmentName: '季度报告.pdf',
        fileAttachment: true,
      ),
      ShellMessage(
        id: 'msg_text_02',
        text: '收到，我晚点看一下这份报告。',
        outgoing: true,
      ),
    ];
  }
}

Future<void> _loadFonts(String fontPath, String iconPath) async {
  expect(fontPath, isNotEmpty);
  expect(iconPath, isNotEmpty);
  for (final (family, path) in [
    ('Roboto', fontPath),
    ('Ahem', fontPath),
    ('FlutterTest', fontPath),
    ('MaterialIcons', iconPath),
  ]) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

ThemeData _evidenceTheme() {
  final base = buildAppTheme(Brightness.light);
  return base.copyWith(textTheme: base.textTheme.apply(fontFamily: 'Roboto'));
}

void main() {
  const stage = String.fromEnvironment('CAPTURE_STAGE');
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  testWidgets('chat file message 390x844 light', (tester) async {
    expect(stage, 'after');
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final model = _ChatModel();
    addTearDown(model.dispose);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('chat-file-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (BuildContext context, Widget? _) =>
                  ChatPane(model: model),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('chat-file-evidence')),
      matchesGoldenFile('chat-file-390x844-$stage.png'),
    );
  });
}
