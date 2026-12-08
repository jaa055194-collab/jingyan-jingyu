import 'dart:async';

import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'selected device backend answers without contacting the HTTPS endpoint',
    () async {
      // Break caught: sending a locally selected private prompt to the remote URL.
      final local = _FakeLocalBackend(selected: true, answer: '本机回复');
      final api = AndroidPrivateModelApi(localBackend: local);

      final answer = await api.reply(
        endpoint: 'https://example.com/chat/completions',
        model: 'remote-model',
        apiKey: 'remote-key',
        persona: 'persona-marker',
        text: 'private-text-marker',
        history: const [(user: 'old-user', assistant: 'old-assistant')],
      );

      expect(answer, '本机回复');
      expect(local.calls, 1);
      expect(local.lastPersona, 'persona-marker');
      expect(local.lastText, 'private-text-marker');
      expect(local.lastHistory.single.user, 'old-user');
      api.close();
      expect(local.cancelCalls, 1);
    },
  );

  test(
    'selected device failure is returned instead of silent remote fallback',
    () async {
      // Break caught: treating local failure as permission to use the cloud.
      final local = _FakeLocalBackend(selected: true, fail: true);
      final api = AndroidPrivateModelApi(localBackend: local);

      await expectLater(
        api.reply(
          endpoint: 'https://example.com/chat/completions',
          model: 'remote-model',
          apiKey: 'remote-key',
          persona: 'persona',
          text: 'text',
        ),
        throwsA(
          isA<AndroidPrivateModelException>().having(
            (e) => e.kind,
            'kind',
            AndroidPrivateModelFailure.unavailable,
          ),
        ),
      );
      expect(local.calls, 1);
      api.close();
    },
  );

  test(
    'unselected device backend preserves the existing endpoint validation',
    () async {
      // Break caught: bypassing the remote endpoint contract when local is off.
      final local = _FakeLocalBackend(selected: false);
      final api = AndroidPrivateModelApi(localBackend: local);

      await expectLater(
        api.reply(
          endpoint: 'http://example.com/chat/completions',
          model: 'remote-model',
          apiKey: 'remote-key',
          persona: 'persona',
          text: 'text',
        ),
        throwsA(
          isA<AndroidPrivateModelException>().having(
            (e) => e.kind,
            'kind',
            AndroidPrivateModelFailure.invalidInput,
          ),
        ),
      );
      expect(local.calls, 0);
      api.close();
    },
  );
  test('local timeout requests cancellation instead of leaving native work running', () async {
    // Break caught: returning a timeout while the local operation continues.
    final local = _FakeLocalBackend(selected: true);
    local.pendingReply = Completer<String?>();
    final api = AndroidPrivateModelApi(
      localBackend: local,
      timeout: const Duration(milliseconds: 20),
    );

    await expectLater(
      api.reply(
        endpoint: 'https://example.com/chat/completions',
        model: 'remote-model',
        apiKey: 'remote-key',
        persona: 'persona',
        text: 'private',
      ),
      throwsA(
        isA<AndroidPrivateModelException>().having(
          (e) => e.kind,
          'kind',
          AndroidPrivateModelFailure.timeout,
        ),
      ),
    );
    expect(local.cancelCalls, 1);
    api.close();
  });

  test('6+ 轮历史原样传给本机后端（传输层不截断）', () async {
    final local = _FakeLocalBackend(selected: true, answer: '本机回复');
    final api = AndroidPrivateModelApi(localBackend: local);
    final history = [
      for (var turn = 1; turn <= 7; turn++)
        (user: '问$turn', assistant: '答$turn'),
    ];
    final answer = await api.reply(
      endpoint: 'https://example.com/chat/completions',
      model: 'remote-model',
      apiKey: 'remote-key',
      persona: 'persona',
      text: '当前',
      history: history,
    );
    expect(answer, '本机回复');
    expect(local.lastHistory, hasLength(7));
    expect(local.lastHistory.first.user, '问1');
    expect(local.lastHistory.last.user, '问7');
    api.close();
  });
}

final class _FakeLocalBackend implements DeviceLocalChatBackend {
  _FakeLocalBackend({
    required this.selected,
    this.answer = 'ok',
    this.fail = false,
  });

  final bool selected;
  final String answer;
  final bool fail;
  var calls = 0;
  var cancelCalls = 0;
  String? lastPersona;
  String? lastText;
  List<({String user, String assistant})> lastHistory = const [];
  Completer<String?>? pendingReply;

  @override
  bool get isSelected => selected;

  @override
  Future<void> ensureReady() async {}

  @override
  Future<String?> replyIfLocal({
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) async {
    if (!selected) return null;
    calls++;
    lastPersona = persona;
    lastText = text;
    lastHistory = history;
    if (fail) throw const LocalModelChatUnavailable();
    if (pendingReply case final pending?) return pending.future;
    return answer;
  }

  @override
  Future<void> cancelLocalReply() async {
    cancelCalls++;
    if (pendingReply case final pending?) {
      if (!pending.isCompleted) {
        pending.completeError(const LocalModelChatUnavailable());
      }
    }
  }
}
