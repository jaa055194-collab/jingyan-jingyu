import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/attachment_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Before/after evidence for the private-chat image preview bound: a large
/// (~13 MiB) phone photo in a direct chat must display as a thumbnail instead
/// of the permanent 「图片暂不可用」 placeholder.
///
/// The real `ChatPane` and `ChatImagePreview` are driven through the real
/// message-scoped read (`AttachmentApi.readMessageImage` over a real loopback
/// HTTP host serving a real, decodable ~13 MiB PNG). Only APIs present on the
/// baseline tree are used, so the very same script runs in a pristine `main`
/// checkout for the `before` image, where the client DTO still caps at 8 MiB
/// and the read is refused.
///
/// Run with:
///   flutter test --no-pub test/chat_image_preview_evidence_capture_test.dart \
///     --dart-define=CAPTURE_MODE=before|after \
///     --dart-define=CAPTURE_DIR=<repo>/apps/client_flutter/evidence/chat-image-preview \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=<flutter>/bin/cache/artifacts/material_fonts/materialicons-regular.otf
const _mode = String.fromEnvironment('CAPTURE_MODE');
const _directory = String.fromEnvironment('CAPTURE_DIR');
const _cjk = String.fromEnvironment('CAPTURE_CJK_FONT');
const _icons = String.fromEnvironment('CAPTURE_ICON_FONT');

const _direct = 'direct-1';
const _message = 'message-image';
const _captureKey = Key('capture-boundary');
const _captureFontFamily = 'CaptureCJK';

Future<void> _loadFonts() async {
  final cjkBytes = File(_cjk).readAsBytesSync();
  final iconBytes = File(_icons).readAsBytesSync();
  for (final family in ['Ahem', 'Roboto', _captureFontFamily]) {
    await (FontLoader(family)
          ..addFont(Future.value(ByteData.sublistView(cjkBytes))))
        .load();
  }
  await (FontLoader('MaterialIcons')
        ..addFont(Future.value(ByteData.sublistView(iconBytes))))
      .load();
}

ThemeData _captureTheme() {
  final ThemeData theme = buildAppTheme(Brightness.light);
  return theme.copyWith(
    textTheme: theme.textTheme.apply(fontFamily: _captureFontFamily),
  );
}

/// A real, decodable PNG of deterministic noise, ~13 MiB (above the old 8 MiB
/// preview bound and above the user's 11 MB photos).
Future<Uint8List> _largePng() async {
  const width = 2100;
  const height = 2100;
  final pixels = Uint8List(width * height * 4);
  var seed = 0x12345678;
  for (var i = 0; i < pixels.length; i++) {
    seed = (seed * 1103515245 + 12345) & 0x7fffffff;
    pixels[i] = (seed >> 16) & 0xff;
  }
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    pixels,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  final image = await completer.future;
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

/// A direct-chat view model whose image read is the real message-scoped route.
class _DirectImageModel extends ShellViewModel {
  _DirectImageModel(this.api);

  final AttachmentApi api;

  @override
  bool ready = true;
  @override
  bool busy = false;
  @override
  bool onboarded = true;
  @override
  bool chatEntered = true;
  @override
  bool locked = false;
  @override
  bool online = true;
  @override
  String? error;
  @override
  String? connectedAccountId = 'alice';
  @override
  String? selectedConversationId = _direct;
  @override
  int queuedCount = 0;
  @override
  String get draft => '';
  @override
  bool aiConsentGranted = true;
  @override
  bool appLockEnabled = false;
  @override
  bool hideNotificationBody = true;
  @override
  bool autoStart = false;
  @override
  ThemeMode themeMode = ThemeMode.light;
  @override
  double fontScale = 1;
  @override
  String? roomPreview;
  @override
  bool get canAddMembersToSelectedGroup => false;
  @override
  bool get canMentionAi => false;
  @override
  String? get selectedAttachmentName => null;

  @override
  List<ShellConversation> conversations = const [
    ShellConversation(id: _direct, title: '私聊', kind: 'direct'),
  ];

  @override
  List<ShellMessage> messages = const [
    ShellMessage(
      id: _message,
      text: '01.jpg',
      outgoing: true,
      attachmentId: 'attachment-1',
      attachmentName: '01.jpg',
      imageAttachment: true,
    ),
  ];

  @override
  Future<MessageImage?> openImageAttachment(String messageId) async {
    try {
      return await api.readMessageImage(
        conversationId: _direct,
        messageId: messageId,
      );
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> selectConversation(String id) async {}
  @override
  Future<void> sendMessage() async {}
  @override
  void updateDraft(String value) {}
  @override
  Future<void> attachFile(String kind) async {}
  @override
  Future<void> sendSelectedAttachment() async {}
  @override
  Future<void> discardSelectedAttachment() async {}
  @override
  Future<void> sendMentionedMessage({
    required String conversationId,
    required String expectedDraft,
    required String aiAccountId,
  }) async {}
  @override
  Future<void> setAiConsent(bool allowed) async {}
  @override
  Future<void> addGroupMember(String groupId, String accountId) async {}
  @override
  Future<void> createGroup(String name) async {}
  @override
  Future<void> setAppLock(bool enabled, String pin) async {}
  @override
  Future<void> unlock(String pin) async {}
  @override
  Future<void> setHideNotificationBody(bool value) async {}
  @override
  Future<void> setAutoStart(bool value) async {}
  @override
  Future<void> setThemeMode(ThemeMode value) async {}
  @override
  Future<void> setFontScale(double value) async {}
  @override
  void clearError() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (_mode.isEmpty || _directory.isEmpty) {
    test('evidence capture skipped without --dart-define', () {}, skip: true);
    return;
  }
  HttpOverrides.global = null;
  setUpAll(_loadFonts);

  testWidgets('capture private-chat large image preview ($_mode)', (
    tester,
  ) async {
    void step(String label) => debugPrint('capture $_mode: $label');
    final png = await tester.runAsync(_largePng);
    step('png ${png!.length}');
    final payload = jsonEncode(<String, Object?>{
      'mime': 'image/png',
      'size': png.length,
      'sha256': crypto.sha256.convert(png).toString(),
      'dataBase64': base64Encode(png),
    });

    final server = await tester.runAsync(
      () => HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    final subscription = server!.listen((request) async {
      await request.drain<void>();
      request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json
        ..write(payload);
      await request.response.close();
    });
    final connection = HostConnection(
      Uri.parse('http://127.0.0.1:${server.port}'),
      'token',
    );
    final model = _DirectImageModel(AttachmentApi(connection));

    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      RepaintBoundary(
        key: _captureKey,
        child: MaterialApp(
          theme: _captureTheme(),
          debugShowCheckedModeBanner: false,
          home: Scaffold(body: ChatPane(model: model)),
        ),
      ),
    );
    step('pumped');
    for (var attempt = 0; attempt < 150; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      final settled =
          find
              .byKey(Key('message-image-thumbnail-$_message'))
              .evaluate()
              .isNotEmpty ||
          find.byKey(Key('message-image-error-$_message')).evaluate().isNotEmpty;
      if (settled) break;
    }
    step('settled');
    // Wait until the bounded thumbnail codec has produced a frame; until then
    // the row shows the decode placeholder icon.
    for (var attempt = 0; attempt < 100; attempt++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      if (find.byIcon(Icons.image_outlined).evaluate().isEmpty) break;
    }
    step('decoded');
    // Let the row entrance animation finish so the captured frame is opaque.
    await tester.pumpAndSettle();

    final boundary =
        tester.renderObject<RenderRepaintBoundary>(find.byKey(_captureKey));
    final data = await tester.runAsync(() async {
      final image = await boundary.toImage(pixelRatio: 1);
      try {
        return await image.toByteData(format: ui.ImageByteFormat.png);
      } finally {
        image.dispose();
      }
    });
    final file = File('$_directory/$_mode/chat-image.png');
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(
      data!.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
    step('written');

    await tester.pumpWidget(const SizedBox.shrink());
    await connection.close();
    await tester.runAsync(() async {
      await subscription.cancel();
      await server.close(force: true);
    });
  });
}
