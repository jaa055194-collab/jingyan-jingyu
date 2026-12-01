import 'dart:io';
import 'dart:ui' as ui;

import 'package:client_flutter/app/shell_app.dart';
import 'package:client_flutter/features/attachments/attachments_screen.dart';
import 'package:client_flutter/net/attachment_api.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/support/chat_pins_fixture.dart';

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

Future<void> _capture(WidgetTester tester, GlobalKey boundary) async {
  const output = String.fromEnvironment('CAPTURE_PATH');
  expect(output, isNotEmpty);
  await tester.pumpAndSettle(const Duration(milliseconds: 100));
  expect(tester.takeException(), isNull);
  final painter =
      boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final bytes = await tester.runAsync(() async {
    final image = await painter.toImage();
    try {
      expect((image.width, image.height), (390, 844));
      return await image.toByteData(format: ui.ImageByteFormat.png);
    } finally {
      image.dispose();
    }
  });
  File(output).writeAsBytesSync(
    bytes!.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
  );
}

Map<String, Object?> _metadata() => {
  'id': 'attach-1',
  'ownerAccountId': 'owner',
  'conversationId': 'conv-1',
  'kind': 'image',
  'mime': 'image/png',
  'size': 2048,
  'sha256': 'a' * 64,
  'width': 640,
  'height': 480,
  'durationMs': null,
  'extractionStatus': 'extracted',
  'createdAt': '2026-11-17T13:00:00.000Z',
  // Simulate a legacy host that ignores the metadata-only query. The value is
  // synthetic and must never appear in the application or screenshot.
  'extractedText': 'SYNTHETIC-PRIVATE-TEXT',
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  testWidgets('capture the same host/Android compatibility scenario', (
    tester,
  ) async {
    const scene = String.fromEnvironment('CAPTURE_SCENE');
    await _loadFonts();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    if (scene == 'legacy-host') {
      final fixture = (await tester.runAsync(ChatPinsFixture.create))!;
      final runtime = (await tester.runAsync(fixture.openRuntime))!;
      try {
        fixture.hostInfoStatus = 404;
        await tester.runAsync(runtime.refreshConversations);
        const expected = bool.fromEnvironment('EXPECT_ONLINE');
        expect(runtime.online, expected);
        final boundary = GlobalKey();
        await tester.pumpWidget(
          RepaintBoundary(
            key: boundary,
            child: WhaleChatApp(model: runtime),
          ),
        );
        await _capture(tester, boundary);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        runtime.dispose();
        await tester.runAsync(fixture.cleanup);
      }
      return;
    }

    expect(scene, 'attachment-metadata');
    final boundary = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: RepaintBoundary(
          key: boundary,
          child: AttachmentsScreen(
            // Exercise the real DTO and the real screen without introducing a
            // second asynchronous transport into this visual harness. The
            // network contract itself is covered by attachment_api_test.dart.
            readAttachment: (id) async => AttachmentMetadata.fromJson(
              _metadata(),
            ),
          ),
        ),
      ),
    );
    await tester.enterText(
      find.byKey(const Key('attachment-id-input')),
      'attach-1',
    );
    await tester.tap(find.byKey(const Key('attachment-read')));
    await tester.pumpAndSettle();
    const expected = bool.fromEnvironment('EXPECT_SUCCESS');
    expect(
      find.byKey(const Key('attachment-metadata')).evaluate().isNotEmpty,
      expected,
    );
    expect(
      find.byKey(const Key('attachment-notice')).evaluate().isNotEmpty,
      !expected,
    );
    expect(find.textContaining('SYNTHETIC-PRIVATE-TEXT'), findsNothing);
    await _capture(tester, boundary);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
