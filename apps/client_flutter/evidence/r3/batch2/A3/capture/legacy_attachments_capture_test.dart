// BEFORE evidence capture for R3/A3: the legacy read-only 「附件列表」 screen
// that the old Settings entry opened (main@92a01526). Captured only on the
// baseline revision; the matching AFTER capture is the new 「我的附件」 list
// (`my_attachments_capture_test.dart`) with the same file/image/audio rows.
//
// From `apps/client_flutter`:
//   flutter test --no-pub --update-goldens \
//     --dart-define=CAPTURE_CJK_FONT=C:/Windows/Fonts/msyh.ttc \
//     --dart-define=CAPTURE_ICON_FONT=<flutter-sdk>/bin/cache/artifacts/material_fonts/materialicons-regular.otf \
//     evidence/r3/batch2/A3/capture/legacy_attachments_capture_test.dart
import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/attachments/attachments_list_screen.dart';
import 'package:client_flutter/net/attachment_api.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<List<AttachmentListItem>> _legacyItems({
  String? conversationId,
  required int limit,
  DateTime? before,
}) async => <AttachmentListItem>[
  AttachmentListItem(
    id: 'att_0123456789abcdef',
    conversationId: 'conv_a',
    kind: 'file',
    mime: 'application/pdf',
    size: 12345,
    extractionStatus: 'extracted',
    createdAt: DateTime.utc(2026, 12, 21, 1, 30),
  ),
  AttachmentListItem(
    id: 'att_1123456789abcdef',
    conversationId: 'conv_b',
    kind: 'image',
    mime: 'image/png',
    size: 245760,
    extractionStatus: 'unsupported',
    createdAt: DateTime.utc(2026, 12, 20, 8, 15),
  ),
  AttachmentListItem(
    id: 'att_2123456789abcdef',
    conversationId: 'conv_c',
    kind: 'audio',
    mime: 'audio/mp4',
    size: 81920,
    extractionStatus: 'extracted',
    createdAt: DateTime.utc(2026, 12, 19, 12, 0),
  ),
  AttachmentListItem(
    id: 'att_3123456789abcdef',
    conversationId: 'conv_a',
    kind: 'file',
    mime: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    size: 36864,
    extractionStatus: 'extracted',
    createdAt: DateTime.utc(2026, 12, 18, 2, 45),
  ),
];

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
  const font = String.fromEnvironment('CAPTURE_CJK_FONT');
  const icons = String.fromEnvironment('CAPTURE_ICON_FONT');

  testWidgets('legacy attachments list 390x844 light', (tester) async {
    await _loadFonts(font, icons);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      RepaintBoundary(
        key: const Key('legacy-attachments-evidence'),
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _evidenceTheme(),
          home: Scaffold(
            body: AttachmentsListScreen(listAttachments: _legacyItems),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await expectLater(
      find.byKey(const Key('legacy-attachments-evidence')),
      matchesGoldenFile('legacy-attachments-390x844-before.png'),
    );
  });
}
