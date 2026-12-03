import 'dart:async';

import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _Model extends TestShellModel {
  _Model({
    this.supportsVoicePlayback = true,
    this.supportsAssistantVoice = true,
  }) {
    connectedAccountId = 'reader';
    online = true;
    selectedConversationId = 'a';
    queuedCount = 0;
    messages = [
      ShellMessage(
        id: 'ai-text',
        text: '今天过得怎么样？',
        senderOwnedAi: true,
        copyText: '今天过得怎么样？',
      ),
      ShellMessage(id: 'voice-one', text: '一条语音', voiceAttachment: true),
      ShellMessage(id: 'human-text', text: '我挺好的', copyText: '我挺好的'),
      ShellMessage(
        id: 'my-own',
        text: '我自己发的',
        outgoing: true,
        senderOwnedAi: true,
        copyText: '我自己发的',
      ),
      ShellMessage(
        id: 'ai-recalled',
        text: '消息已撤回',
        senderOwnedAi: true,
        copyText: '不该朗读',
        recalled: true,
      ),
      ShellMessage(
        id: 'ai-image',
        text: '图片',
        senderOwnedAi: true,
        imageAttachment: true,
        attachmentId: 'img-1',
      ),
      ShellMessage(
        id: 'ai-multiline',
        text: '第一行\n第二行',
        senderOwnedAi: true,
        copyText: '第一行\n第二行',
      ),
      ShellMessage(
        id: 'ai-too-long',
        text: '长' * 501,
        senderOwnedAi: true,
        copyText: '长' * 501,
      ),
    ];
  }

  @override
  final bool supportsVoicePlayback;
  @override
  final bool supportsAssistantVoice;
  @override
  ShellVoicePlayback? voicePlayback;
  @override
  ShellVoicePlayback? assistantVoicePlayback;
  @override
  String? assistantVoiceNotice;
  final plays = <String>[];
  final stops = <String>[];
  bool Function()? viewGuard;

  @override
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    expect(viewIsCurrent(), isTrue);
    viewGuard = viewIsCurrent;
    plays.add('voice:$messageId');
    voicePlayback = ShellVoicePlayback(messageId, ShellVoicePhase.loading);
    notifyListeners();
  }

  @override
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    expect(viewIsCurrent(), isTrue);
    viewGuard = viewIsCurrent;
    plays.add(messageId);
    assistantVoicePlayback = ShellVoicePlayback(
      messageId,
      ShellVoicePhase.loading,
    );
    notifyListeners();
  }

  @override
  void stopVoicePlayback({bool Function()? viewIsCurrent}) {
    if (voicePlayback == null ||
        (viewIsCurrent != null && !identical(viewIsCurrent, viewGuard))) {
      return;
    }
    stops.add('voice');
    voicePlayback = null;
    // A pane can stop during Flutter's build/disposal pass, like the runtime.
    scheduleMicrotask(notifyListeners);
  }

  @override
  void stopAssistantVoice({bool Function()? viewIsCurrent}) {
    if (assistantVoicePlayback == null ||
        (viewIsCurrent != null && !identical(viewIsCurrent, viewGuard))) {
      return;
    }
    stops.add('assistant');
    assistantVoicePlayback = null;
    scheduleMicrotask(notifyListeners);
  }
}

Finder readAloud(String id) => find.byKey(Key('read-aloud-$id'));
Finder stopReadAloud(String id) => find.byKey(Key('stop-read-aloud-$id'));

Future<void> _chat(
  WidgetTester tester,
  _Model model, {
  GlobalKey<NavigatorState>? navigator,
}) async {
  // Tall enough that every fixture row is built and hittable; a reversed lazy
  // list would otherwise only build the newest rows. The v3 bubble cap (80% of
  // the pane width) makes the long fixture row taller, so the viewport grew.
  tester.view.physicalSize = const Size(420, 2600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  tester.platformDispatcher.textScaleFactorTestValue = 1.3;
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(
    MaterialApp(
      navigatorKey: navigator,
      home: ListenableBuilder(
        listenable: model,
        builder: (_, _) => Scaffold(body: ChatPane(model: model)),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('only AI-owned plain live text offers read-aloud', (
    tester,
  ) async {
    final model = _Model();
    await _chat(tester, model);
    expect(readAloud('ai-text').hitTestable(), findsOneWidget);
    // Multi-line plain text is normalized to one line, not silently truncated.
    expect(readAloud('ai-multiline').hitTestable(), findsOneWidget);
    for (final id in [
      'voice-one',
      'human-text',
      'my-own',
      'ai-recalled',
      'ai-image',
      'ai-too-long',
    ]) {
      expect(readAloud(id), findsNothing, reason: 'no read-aloud for $id');
    }
  });

  testWidgets('tapping reads one message and shows a stoppable attempt', (
    tester,
  ) async {
    final model = _Model();
    await _chat(tester, model);
    expect(model.plays, isEmpty);
    await tester.tap(readAloud('ai-text'));
    await tester.pumpAndSettle();
    expect(model.plays, ['ai-text']);
    expect(model.assistantVoicePlayback?.phase, ShellVoicePhase.loading);
    expect(stopReadAloud('ai-text').hitTestable(), findsOneWidget);
    expect(find.text('正在准备朗读…'), findsOneWidget);
    await tester.tap(stopReadAloud('ai-text'));
    await tester.pumpAndSettle();
    expect(model.stops, ['assistant']);
    expect(readAloud('ai-text').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('playing state offers stop and blocks the shared slot', (
    tester,
  ) async {
    final model = _Model()
      ..assistantVoicePlayback = const ShellVoicePlayback(
        'ai-text',
        ShellVoicePhase.playing,
      );
    await _chat(tester, model);
    expect(stopReadAloud('ai-text').hitTestable(), findsOneWidget);
    expect(find.text('停止朗读'), findsOneWidget);
    // The audio-attachment control shares the runtime's single playback slot.
    final attachment = tester.widget<TextButton>(
      find.byKey(const Key('play-voice-voice-one')),
    );
    expect(attachment.onPressed, isNull);
  });

  testWidgets('unsupported platforms and unauthenticated panes stay honest', (
    tester,
  ) async {
    await _chat(tester, _Model(supportsVoicePlayback: false));
    expect(readAloud('ai-text'), findsNothing);
    await _chat(tester, _Model(supportsAssistantVoice: false));
    expect(readAloud('ai-text'), findsNothing);
    await _chat(tester, _Model()..connectedAccountId = null);
    expect(readAloud('ai-text'), findsNothing);
    await _chat(tester, _Model()..locked = true);
    expect(readAloud('ai-text'), findsNothing);
  });

  testWidgets('offline and busy chat cannot start a reading', (tester) async {
    final offline = _Model()..online = false;
    await _chat(tester, offline);
    expect(tester.widget<TextButton>(readAloud('ai-text')).onPressed, isNull);

    final busy = _Model()..busy = true;
    await _chat(tester, busy);
    expect(tester.widget<TextButton>(readAloud('ai-text')).onPressed, isNull);
  });

  testWidgets('a route covering the pane stops the pending reading', (
    tester,
  ) async {
    final navigator = GlobalKey<NavigatorState>();
    final model = _Model();
    await _chat(tester, model, navigator: navigator);
    await tester.tap(readAloud('ai-text'));
    await tester.pumpAndSettle();
    navigator.currentState!.push<void>(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Text('Other page')),
      ),
    );
    expect(model.viewGuard!(), isFalse, reason: 'router changed before frame');
    await tester.pumpAndSettle();
    expect(model.stops, ['assistant']);
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(model.plays, ['ai-text']);
    expect(readAloud('ai-text'), findsOneWidget);
  });

  testWidgets(
    'an unconfigured host shows an honest status, not a dead button',
    (tester) async {
      await _chat(
        tester,
        _Model(supportsAssistantVoice: false)
          ..assistantVoiceNotice = '本机语音合成未配置，朗读暂不可用；可继续用文字聊天。',
      );
      expect(find.byKey(const Key('assistant-voice-notice')), findsOneWidget);
      expect(find.text('本机语音合成未配置，朗读暂不可用；可继续用文字聊天。'), findsOneWidget);
      expect(readAloud('ai-text'), findsNothing);

      // The notice is tied to a platform that could play; unsupported stays silent.
      await _chat(
        tester,
        _Model(supportsVoicePlayback: false)
          ..assistantVoiceNotice = '本机语音合成未配置，朗读暂不可用；可继续用文字聊天。',
      );
      expect(find.byKey(const Key('assistant-voice-notice')), findsNothing);
    },
  );
}
