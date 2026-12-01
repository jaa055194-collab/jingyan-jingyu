import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'zero remote config sends through an explicitly selected local backend',
    () async {
      // Break caught: the controller requiring an endpoint/key before local generate.
      final backend = _FakeLocalBackend(selected: true);
      final fixture = _Fixture(backend: backend);
      final chat = fixture.open();
      addTearDown(chat.dispose);
      await chat.initialize();
      await chat.loadHostProfile();

      expect(chat.localConfigured, isTrue);
      expect(chat.keyConfigured, isFalse);
      expect(chat.model, '手机本机模型');
      expect(await chat.send('private-hello'), isTrue);
      expect(backend.calls, 1);
      expect(fixture.remoteCalls, 0);
      expect(chat.exchanges.single.assistant, 'local reply');
      expect(chat.localOnlyAt(0), isTrue);
    },
  );

  test('unselected backend still requires the previous remote configuration', () async {
    // Break caught: returning local-null and silently bypassing the old guard.
    final backend = _FakeLocalBackend(selected: false);
    final fixture = _Fixture(backend: backend);
    final chat = fixture.open();
    addTearDown(chat.dispose);
    await chat.initialize();
    await chat.loadHostProfile();

    expect(await chat.send('hello'), isFalse);
    expect(backend.calls, 0);
    expect(fixture.remoteCalls, 0);
  });

  test('selected local failure never calls the remote generator', () async {
    // Break caught: local failure falling back to the old HTTPS path.
    final backend = _FakeLocalBackend(selected: true, fail: true);
    final fixture = _Fixture(backend: backend);
    final chat = fixture.open();
    addTearDown(chat.dispose);
    await chat.initialize();
    await chat.loadHostProfile();

    expect(await chat.send('private'), isFalse);
    expect(backend.calls, 1);
    expect(fixture.remoteCalls, 0);
    expect(chat.exchanges, isEmpty);
  });
}

final class _Fixture {
  _Fixture({required this.backend});

  final DeviceLocalChatBackend backend;
  final events = ChangeNotifier();
  var remoteCalls = 0;
  Map<String, Object?>? stored;

  AndroidPrivateAiChatController open() => AndroidPrivateAiChatController(
    aiName: 'Nora',
    session: events,
    isSessionCurrent: () => true,
    isHostOnline: () => true,
    read: () async => stored,
    write: (value) async => stored = value,
    loadProfile: () async => (
      profileId: 'nora-profile',
      personaName: 'Nora',
      personaText: 'P1: warm',
      personaVersion: 1,
      model: null,
      endpoint: null,
    ),
    parseEndpoint: Uri.parse,
    generate: (endpoint, model, key, persona, text, history) async {
      remoteCalls++;
      return 'remote reply';
    },
    deviceLocal: backend,
    closeModel: () {},
    list: (_, after) async =>
        (items: const <PrivateAiSyncExchange>[], hasMore: false),
    push: (_, id, user, assistant) async => 1,
  );
}

final class _FakeLocalBackend implements DeviceLocalChatBackend {
  _FakeLocalBackend({required this.selected, this.fail = false});

  final bool selected;
  final bool fail;
  var calls = 0;

  @override
  bool get isSelected => selected;

  @override
  Future<String?> replyIfLocal({
    required String persona,
    required String text,
    required List<({String user, String assistant})> history,
  }) async {
    if (!selected) return null;
    calls++;
    if (fail) throw const LocalModelChatUnavailable();
    return 'local reply';
  }

  @override
  Future<void> cancelLocalReply() async {}
}
