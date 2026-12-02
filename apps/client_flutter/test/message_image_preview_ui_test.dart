import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_image_preview.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/chat/message_image_viewer.dart';
import 'package:client_flutter/net/attachment_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _pngBytes = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, //
  0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, //
  0, 0, 0, 10, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, //
  1, 13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, //
];

class _ImageModel extends ShellViewModel {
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
  String? connectedAccountId = 'account';
  @override
  String? selectedConversationId = 'group';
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

  MessageImage? result = MessageImage(
    mime: 'image/png',
    bytes: Uint8List.fromList(_pngBytes),
    sha256: 'digest',
  );
  int openCalls = 0;
  final requested = <String>[];

  @override
  List<ShellConversation> conversations = const [
    ShellConversation(id: 'group', title: '小鲸', kind: 'group'),
  ];

  @override
  List<ShellMessage> messages = const [
    ShellMessage(
      id: 'message-image',
      text: 'report.png',
      attachmentId: 'attachment-1',
      attachmentName: 'report.png',
      imageAttachment: true,
    ),
    ShellMessage(
      id: 'message-text',
      text: '普通消息',
      attachmentId: 'attachment-2',
      attachmentName: 'notes.pdf',
    ),
  ];

  @override
  Future<MessageImage?> openImageAttachment(String messageId) async {
    openCalls++;
    requested.add(messageId);
    return result;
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

Future<void> _pump(
  WidgetTester tester,
  ShellViewModel model, {
  bool listen = false,
}) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final Widget pane = ChatPane(model: model);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: listen
            ? ListenableBuilder(
                listenable: model,
                builder: (BuildContext context, Widget? child) =>
                    ChatPane(model: model),
              )
            : pane,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<Uint8List> _solidPng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(
    ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
    ui.Paint()..color = const ui.Color(0xFF2F6FED),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}

Future<_ImageModel> _wideImageModel(WidgetTester tester) async {
  final bytes = await tester.runAsync(() => _solidPng(2400, 1200));
  return _ImageModel()
    ..result = MessageImage(mime: 'image/png', bytes: bytes!, sha256: 'wide');
}

Finder get _viewer => find.byKey(messageImageViewerKey);
Finder _open(String messageId) => find.byKey(Key('open-image-$messageId'));
Finder _thumbnail(String messageId) =>
    find.byKey(Key('message-image-thumbnail-$messageId'));
Finder _retry(String messageId) =>
    find.byKey(Key('message-image-retry-$messageId'));
Finder get _viewerImage =>
    find.descendant(of: _viewer, matching: find.byType(Image));
Finder get _viewerRawImage =>
    find.descendant(of: _viewer, matching: find.byType(RawImage));

/// Opens the viewer and lets the real image codec finish decoding.
Future<ui.Image> _waitForDecodedViewerImage(WidgetTester tester) async {
  for (var attempt = 0; attempt < 50; attempt++) {
    final Iterable<RawImage> images = tester.widgetList<RawImage>(
      _viewerRawImage,
    );
    if (images.isNotEmpty && images.first.image != null) {
      return images.first.image!;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
  fail('the full-screen image never finished decoding');
}

Future<void> _openViewer(WidgetTester tester) async {
  await tester.tap(_open('message-image'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a visible image row loads bounded bytes once for the session', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel();
    await _pump(tester, model);

    expect(model.openCalls, 1);
    expect(model.requested, ['message-image']);
    expect(_open('message-image'), findsOneWidget);
    expect(find.text('查看图片'), findsNothing);
    expect(find.text('图片暂不可用'), findsNothing);
    expect(_thumbnail('message-image'), findsOneWidget);

    final Image thumbnail = tester.widget<Image>(
      find.descendant(
        of: _thumbnail('message-image'),
        matching: find.byType(Image),
      ),
    );
    final ResizeImage provider = thumbnail.image as ResizeImage;
    expect(provider.width, 480);
    expect(provider.height, 480);
    expect(provider.policy, ResizeImagePolicy.fit);

    // Rebuilds and settling frames do not start another read for the same row.
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(model.openCalls, 1);
  });

  testWidgets('tapping the thumbnail opens the viewer without a second fetch', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel();
    await _pump(tester, model);

    await _openViewer(tester);

    expect(model.openCalls, 1);
    expect(_viewer, findsOneWidget);
    expect(
      tester
          .widget<Text>(find.byKey(const Key('message-image-viewer-name')))
          .data,
      'report.png',
    );
    final Image viewerImage = tester.widget<Image>(_viewerImage);
    final ResizeImage provider = viewerImage.image as ResizeImage;
    expect(provider.width, 1080);
    expect(provider.height, 1080);

    await tester.tap(find.byKey(const Key('message-image-viewer-close')));
    await tester.pumpAndSettle();
    expect(_viewer, findsNothing);
    expect(model.openCalls, 1);
  });

  testWidgets('a locked session never fetches an inline image', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel()..locked = true;
    await _pump(tester, model);

    expect(model.openCalls, 0);
    expect(
      find.byKey(const Key('message-image-locked-message-image')),
      findsOneWidget,
    );
    expect(find.byType(Image), findsNothing);

    await tester.tap(_open('message-image'));
    await tester.pumpAndSettle();
    expect(model.openCalls, 0);
    expect(_viewer, findsNothing);
  });

  testWidgets('a signed-out session never fetches an inline image', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel()..connectedAccountId = null;
    await _pump(tester, model);

    expect(model.openCalls, 0);
    expect(
      find.byKey(const Key('message-image-signed-out-message-image')),
      findsOneWidget,
    );
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('a busy shell shows a still notice instead of a spinner', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel()..busy = true;
    await _pump(tester, model);

    expect(model.openCalls, 0);
    expect(
      find.byKey(const Key('message-image-busy-message-image')),
      findsOneWidget,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets(
    'an unavailable image shows an honest error and only retries on request',
    (WidgetTester tester) async {
      final model = _ImageModel()..result = null;
      await _pump(tester, model);

      expect(model.openCalls, 1);
      expect(
        find.byKey(const Key('message-image-error-message-image')),
        findsOneWidget,
      );
      expect(find.text('图片暂不可用'), findsOneWidget);
      expect(_viewer, findsNothing);
      expect(find.byType(Image), findsNothing);

      // The error is cached: extra frames must not hammer the host.
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(model.openCalls, 1);

      await tester.tap(_retry('message-image'));
      await tester.pumpAndSettle();
      expect(model.openCalls, 2);
      expect(find.text('图片暂不可用'), findsOneWidget);
    },
  );

  testWidgets(
    'a wide image decodes bounded in the viewer and keeps proportions',
    (WidgetTester tester) async {
      final model = await _wideImageModel(tester);
      await _pump(tester, model);
      await _openViewer(tester);

      final ui.Image decoded = await _waitForDecodedViewerImage(tester);
      expect(decoded.width, lessThanOrEqualTo(1080));
      expect(decoded.height, lessThanOrEqualTo(1080));
      expect(decoded.width / decoded.height, closeTo(2, 0.02));
    },
  );

  testWidgets('the full-screen viewer can be pinched to zoom', (
    WidgetTester tester,
  ) async {
    final model = await _wideImageModel(tester);
    await _pump(tester, model);
    await _openViewer(tester);
    await _waitForDecodedViewerImage(tester);

    final Rect before = tester.getRect(_viewerRawImage);
    final Offset center = before.center;
    final TestGesture left = await tester.startGesture(
      center - const Offset(20, 0),
    );
    final TestGesture right = await tester.startGesture(
      center + const Offset(20, 0),
    );
    for (var step = 1; step <= 5; step++) {
      final Offset spread = Offset(20.0 + step * 16, 0);
      await left.moveTo(center - spread);
      await right.moveTo(center + spread);
      await tester.pump();
    }
    await left.up();
    await right.up();
    await tester.pumpAndSettle();

    expect(
      tester.getRect(_viewerRawImage).width,
      greaterThan(before.width * 1.5),
    );
  });

  testWidgets('double tap zooms the viewer, even with reduced motion', (
    WidgetTester tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final model = _ImageModel();
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(Brightness.light),
        builder: (BuildContext context, Widget? child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        home: Scaffold(body: ChatPane(model: model)),
      ),
    );
    await tester.pumpAndSettle();
    await _openViewer(tester);

    InteractiveViewer zoom() => tester.widget<InteractiveViewer>(
      find.byKey(const Key('message-image-viewer-zoom')),
    );
    final Offset center = tester.getCenter(
      find.byKey(const Key('message-image-viewer-zoom')),
    );
    expect(zoom().transformationController!.value.getMaxScaleOnAxis(), 1);

    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await tester.pumpAndSettle();
    expect(
      zoom().transformationController!.value.getMaxScaleOnAxis(),
      greaterThan(1.5),
    );

    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tapAt(center);
    await tester.pumpAndSettle();
    expect(
      zoom().transformationController!.value.getMaxScaleOnAxis(),
      closeTo(1, 0.01),
    );
  });

  testWidgets('an account switch clears the cached image and reads it again', (
    WidgetTester tester,
  ) async {
    final model = _ImageModel();
    await _pump(tester, model, listen: true);
    expect(model.openCalls, 1);

    model.connectedAccountId = 'another-account';
    model.notifyListeners();
    await tester.pumpAndSettle();

    expect(model.openCalls, 2);
    expect(_thumbnail('message-image'), findsOneWidget);
  });

  test('the cache is bounded and serves a hit without another read', () async {
    final model = _ImageModel();
    final store = ChatImageStore(readModel: () => model);
    store.syncSession();
    store.load('image-0');
    await Future<void>.delayed(Duration.zero);
    expect(model.openCalls, 1);
    expect(store.entryFor('image-0').phase, ChatImagePhase.ready);

    store.load('image-0');
    await Future<void>.delayed(Duration.zero);
    expect(model.openCalls, 1);

    for (var index = 1; index <= ChatImageStore.maxEntries; index++) {
      store.load('image-$index');
    }
    for (var settle = 0; settle < 4; settle++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(store.entryFor('image-0').phase, ChatImagePhase.idle);
    expect(
      store.entryFor('image-${ChatImageStore.maxEntries}').phase,
      ChatImagePhase.ready,
    );
    store.dispose();
  });
}
