import 'dart:typed_data';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/flash_photo_api.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// Synthetic 1×1 PNG; never a real photo.
const _pngBytes = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, //
  0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, //
  0, 0, 0, 10, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, //
  1, 13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, //
];

class _FlashModel extends TestShellModel {
  _FlashModel({this.supportsFlashPhoto = true}) {
    connectedAccountId = 'reader';
    online = true;
    selectedConversationId = 'g';
    messages = const [
      ShellMessage(id: 'flash-in', text: '闪照 · 点击查看一次', viewOnce: true),
      ShellMessage(id: 'flash-burned', text: '闪照已销毁', viewOnce: true, viewOnceOpenedLocal: true),
      ShellMessage(id: 'flash-mine', text: '闪照已发送', viewOnce: true, outgoing: true),
    ];
  }

  @override
  final bool supportsFlashPhoto;
  final opens = <String>[];
  final consumes = <String>[];
  final flashSends = <String>[];
  bool failOpen = false;

  @override
  Future<void> sendFlashPhoto() async {
    flashSends.add('sent');
    notifyListeners();
  }

  @override
  Future<FlashPhotoOpen?> openFlashPhoto(String messageId) async {
    opens.add(messageId);
    if (failOpen) return null;
    final bytes = Uint8List.fromList(_pngBytes);
    return FlashPhotoOpen(
      mime: 'image/png',
      bytes: bytes,
      sha256: sha256.convert(bytes).toString(),
      expiresInMs: 5000,
    );
  }

  @override
  Future<void> consumeFlashPhoto(String messageId) async {
    consumes.add(messageId);
    messages = [
      for (final message in messages)
        if (message.id == messageId)
          ShellMessage(
            id: message.id,
            text: '闪照已销毁',
            viewOnce: true,
            viewOnceOpenedLocal: true,
          )
        else
          message,
    ];
    notifyListeners();
  }
}

Future<void> _chat(WidgetTester tester, _FlashModel model) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: ListenableBuilder(
        listenable: model,
        builder: (_, _) => Scaffold(body: ChatPane(model: model)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('incoming flash shows one open action; sender keeps a placeholder', (
    tester,
  ) async {
    final model = _FlashModel();
    await _chat(tester, model);
    expect(find.byKey(const Key('flash-hint-flash-in')), findsOneWidget);
    expect(find.byKey(const Key('open-flash-flash-in')), findsOneWidget);
    expect(find.byKey(const Key('flash-destroyed-flash-burned')), findsOneWidget);
    expect(find.byKey(const Key('open-flash-flash-burned')), findsNothing);
    expect(find.byKey(const Key('flash-sent-flash-mine')), findsOneWidget);
    expect(find.byKey(const Key('open-flash-flash-mine')), findsNothing);
    expect(model.opens, isEmpty);
    expect(model.consumes, isEmpty);
  });

  testWidgets('opening shows the countdown then burns and hides the row', (
    tester,
  ) async {
    final model = _FlashModel();
    await _chat(tester, model);
    await tester.tap(find.byKey(const Key('open-flash-flash-in')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('flash-photo-dialog')), findsOneWidget);
    expect(find.byKey(const Key('flash-photo-image')), findsOneWidget);
    expect(find.byKey(const Key('flash-photo-countdown')), findsOneWidget);
    expect(model.opens, ['flash-in']);
    expect(model.consumes, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('flash-photo-dialog')), findsNothing);
    expect(model.consumes, ['flash-in']);
    expect(find.byKey(const Key('open-flash-flash-in')), findsNothing);
    expect(find.byKey(const Key('flash-destroyed-flash-in')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('closing early also burns the row', (tester) async {
    final model = _FlashModel();
    await _chat(tester, model);
    await tester.tap(find.byKey(const Key('open-flash-flash-in')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('flash-photo-close')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('flash-photo-dialog')), findsNothing);
    expect(model.consumes, ['flash-in']);
    expect(model.opens, ['flash-in']);
  });

  testWidgets('a refused open shows an honest notice and burns nothing', (
    tester,
  ) async {
    final model = _FlashModel()..failOpen = true;
    await _chat(tester, model);
    await tester.tap(find.byKey(const Key('open-flash-flash-in')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('flash-photo-dialog')), findsNothing);
    expect(find.text('闪照暂不可用；不会自动重试。'), findsOneWidget);
    expect(model.consumes, isEmpty);
    expect(find.byKey(const Key('open-flash-flash-in')), findsOneWidget);
  });

  testWidgets('non-Android platforms only hide the send action', (
    tester,
  ) async {
    final model = _FlashModel(supportsFlashPhoto: false);
    await _chat(tester, model);
    expect(find.byKey(const Key('send-flash-photo')), findsNothing);
    expect(find.byKey(const Key('open-flash-flash-in')), findsOneWidget);
  });

  testWidgets('composer flash action asks the model to send', (tester) async {
    final model = _FlashModel();
    await _chat(tester, model);
    expect(find.byKey(const Key('send-flash-photo')), findsOneWidget);
    await tester.tap(find.byKey(const Key('send-flash-photo')));
    await tester.pumpAndSettle();
    expect(model.flashSends, ['sent']);
  });
}