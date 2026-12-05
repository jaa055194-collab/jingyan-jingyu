import 'dart:async';

import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Fixture {
  final events = ChangeNotifier();
  bool current = true;
  Map<String, Object?>? stored;
  final streamedCalls = <String>[];
  final oneShotCalls = <String>[];
  final controller = StreamController<String>();
  Completer<String>? reply;
  int closes = 0;

  AndroidPrivateAiChatController open() => AndroidPrivateAiChatController(
    aiName: 'Nora',
    session: events,
    isSessionCurrent: () => current,
    isHostOnline: () => true,
    read: () async => stored,
    write: (value) async => stored = value,
    loadProfile: () async => (
      profileId: 'nora-profile',
      personaName: 'Nora (P0)',
      personaText: 'P1: be warm',
      personaVersion: 7,
      model: 'demo-chat',
      endpoint: 'https://provider.example/v1/chat/completions',
    ),
    parseEndpoint: Uri.parse,
    generate: (endpoint, model, key, persona, text, history) async {
      oneShotCalls.add(text);
      return await reply?.future ?? 'hello back';
    },
    generateStream: (endpoint, model, key, persona, text, history) {
      streamedCalls.add(text);
      return controller.stream;
    },
    closeModel: () => closes++,
    list: (_, after) async => (
      items: const <PrivateAiSyncExchange>[],
      hasMore: false,
    ),
    push: (_, id, user, assistant) async => 1,
  );

  Future<AndroidPrivateAiChatController> setup() async {
    final chat = open();
    addTearDown(chat.dispose);
    await chat.initialize();
    expect(await chat.loadHostProfile(), isTrue);
    expect(
      await chat.configure(
        endpoint: chat.endpoint!,
        model: chat.model!,
        apiKey: 'fixture-provider-secret',
      ),
      isTrue,
    );
    return chat;
  }
}

Future<void> _until(bool Function() condition) async {
  for (var turn = 0; turn < 200 && !condition(); turn++) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  test('streaming stays opt-in and the choice survives a reopen', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    expect(chat.streamEnabled, isFalse);
    await chat.setStreamEnabled(true);
    expect(chat.streamEnabled, isTrue);
    expect(fixture.stored?['streamEnabled'], isTrue);

    final reopened = fixture.open();
    addTearDown(reopened.dispose);
    await reopened.initialize();
    expect(reopened.streamEnabled, isTrue);
    await reopened.setStreamEnabled(false);
    expect(fixture.stored?['streamEnabled'], isFalse);
  });

  test('a legacy snapshot without the field keeps streaming off', () async {
    final fixture = _Fixture();
    fixture.stored = {
      'version': 1,
      'after': 0,
      'syncEnabled': false,
      'exchanges': const <Object?>[],
    };
    final chat = fixture.open();
    addTearDown(chat.dispose);
    await chat.initialize();
    expect(chat.streamEnabled, isFalse);
  });

  test('send echoes immediately and streams before the answer is saved', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    await chat.setStreamEnabled(true);

    final sending = chat.send('今天怎么样');
    await _until(() => fixture.streamedCalls.isNotEmpty);
    expect(fixture.streamedCalls, ['今天怎么样']);
    expect(fixture.oneShotCalls, isEmpty);
    expect(chat.pendingUserText, '今天怎么样');
    expect(chat.pendingAssistantText, isEmpty);
    expect(chat.exchanges, isEmpty);

    fixture.controller.add('今天');
    await _until(() => chat.pendingAssistantText == '今天');
    fixture.controller.add('不错');
    await _until(() => chat.pendingAssistantText == '今天不错');
    expect(chat.exchanges, isEmpty);
    expect(fixture.stored.toString(), isNot(contains('今天不错')));

    await fixture.controller.close();
    expect(await sending, isTrue);
    expect(chat.exchanges.single.user, '今天怎么样');
    expect(chat.exchanges.single.assistant, '今天不错');
    expect(chat.pendingUserText, isNull);
    expect(chat.pendingAssistantText, isEmpty);
  });

  test('streaming off keeps the one-shot call and still echoes the turn', () async {
    final fixture = _Fixture()..reply = Completer<String>();
    final chat = await fixture.setup();

    final sending = chat.send('secret text');
    await _until(() => fixture.oneShotCalls.isNotEmpty);
    expect(chat.pendingUserText, 'secret text');
    expect(fixture.streamedCalls, isEmpty);

    fixture.reply!.complete('hello back');
    expect(await sending, isTrue);
    expect(chat.exchanges.single.assistant, 'hello back');
    expect(chat.pendingUserText, isNull);
  });

  test('a failed stream leaves no partial answer or saved turn', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    await chat.setStreamEnabled(true);

    final sending = chat.send('你好');
    await _until(() => fixture.streamedCalls.isNotEmpty);
    fixture.controller.add('半截回答');
    await _until(() => chat.pendingAssistantText == '半截回答');
    fixture.controller.addError(
      const AndroidPrivateModelException(AndroidPrivateModelFailure.unavailable),
    );
    expect(await sending, isFalse);
    expect(chat.exchanges, isEmpty);
    expect(chat.pendingUserText, isNull);
    expect(chat.pendingAssistantText, isEmpty);
    expect(fixture.stored.toString(), isNot(contains('半截回答')));
    expect(chat.notice, isNotNull);
  });

  test('a session change during streaming discards the in-flight turn', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    await chat.setStreamEnabled(true);

    final sending = chat.send('secret text');
    await _until(() => fixture.streamedCalls.isNotEmpty);
    fixture.controller.add('late');
    await _until(() => chat.pendingAssistantText == 'late');
    fixture.current = false;
    fixture.events.notifyListeners();
    // The route's closeModel aborts the provider stream on session loss.
    await fixture.controller.close();
    expect(await sending, isFalse);
    expect(chat.exchanges, isEmpty);
    expect(chat.pendingUserText, isNull);
    expect(chat.pendingAssistantText, isEmpty);
    expect(fixture.closes, greaterThan(0));
    expect(fixture.stored.toString(), isNot(contains('late')));
  });
}
