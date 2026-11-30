import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _TranscriptionModel extends TestShellModel {
  _TranscriptionModel({this.fail = false, bool pending = false}) {
    connectedAccountId = 'reader';
    online = true;
    selectedConversationId = 'a';
    messages = [
      ShellMessage(
        id: 'voice-one',
        text: '一条语音',
        voiceAttachment: true,
        transcriptPending: pending,
      ),
      const ShellMessage(id: 'text-one', text: '普通消息'),
    ];
  }

  @override
  bool supportsVoicePlayback = true;
  bool fail;
  final calls = <String>[];
  bool? viewWasCurrent;

  @override
  Future<String?> transcribeVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
  }) async {
    viewWasCurrent = viewIsCurrent();
    calls.add(messageId);
    if (fail) return null;
    const text = '这是宿主确认的转写文本。';
    messages = [
      for (final message in messages)
        if (message.id == messageId)
          ShellMessage(
            id: message.id,
            text: message.text,
            voiceAttachment: true,
            transcript: text,
          )
        else
          message,
    ];
    notifyListeners();
    return text;
  }

  @override
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    voicePlayback = ShellVoicePlayback(messageId, ShellVoicePhase.loading);
    notifyListeners();
  }

  @override
  ShellVoicePlayback? voicePlayback;

  @override
  void stopVoicePlayback({bool Function()? viewIsCurrent}) {
    voicePlayback = null;
  }
}

Future<void> _chat(WidgetTester tester, _TranscriptionModel model) async {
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
  testWidgets('only audio rows offer the explicit transcription action', (
    tester,
  ) async {
    final model = _TranscriptionModel();
    await _chat(tester, model);
    expect(find.byKey(const Key('transcribe-voice-one')), findsOneWidget);
    expect(find.byKey(const Key('transcribe-text-one')), findsNothing);
    expect(find.byKey(const Key('play-voice-voice-one')), findsOneWidget);
  });

  testWidgets('tap asks the runtime once and renders the host text', (
    tester,
  ) async {
    final model = _TranscriptionModel();
    await _chat(tester, model);
    await tester.tap(find.byKey(const Key('transcribe-voice-one')));
    await tester.pumpAndSettle();
    expect(model.calls, ['voice-one']);
    expect(model.viewWasCurrent, isTrue);
    expect(model.viewWasCurrent, isTrue);
    expect(find.byKey(const Key('transcript-voice-one')), findsOneWidget);
    expect(find.text('这是宿主确认的转写文本。'), findsOneWidget);
    expect(find.byKey(const Key('transcribe-voice-one')), findsNothing);
  });

  testWidgets('failure is honest, retryable and never blocks playback', (
    tester,
  ) async {
    final model = _TranscriptionModel(fail: true);
    await _chat(tester, model);
    await tester.tap(find.byKey(const Key('transcribe-voice-one')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('transcribe-failure-voice-one')),
      findsOneWidget,
    );
    expect(find.text('转写暂不可用，语音仍可播放。'), findsOneWidget);
    expect(find.byKey(const Key('play-voice-voice-one')), findsOneWidget);
    expect(find.byKey(const Key('transcript-voice-one')), findsNothing);
    // The same control allows an explicit retry; nothing is auto-retried.
    expect(find.byKey(const Key('transcribe-voice-one')), findsOneWidget);
    await tester.tap(find.byKey(const Key('transcribe-voice-one')));
    await tester.pumpAndSettle();
    expect(model.calls, ['voice-one', 'voice-one']);
  });

  testWidgets('a pending host request disables the action with honest copy', (
    tester,
  ) async {
    final model = _TranscriptionModel(pending: true);
    await _chat(tester, model);
    expect(find.text('正在转写…'), findsOneWidget);
    final button = tester.widget<TextButton>(
      find.byKey(const Key('transcribe-voice-one')),
    );
    expect(button.onPressed, isNull);
    expect(model.calls, isEmpty);
  });
}