import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:client_flutter/features/model_center/android_local_model_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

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

  test('restart resolves persisted local intent before using saved remote config', () async {
    // Break caught: choosing remote before asynchronous selection restoration.
    final backend = _FakeLocalBackend(selected: false);
    final fixture = _Fixture(backend: backend);
    final configured = fixture.open();
    await configured.initialize();
    await configured.loadHostProfile();
    expect(
      await configured.configure(
        endpoint: 'https://remote.example/v1/chat/completions',
        model: 'remote-model',
        apiKey: 'remote-key',
      ),
      isTrue,
    );
    configured.dispose();

    backend.selected = false;
    backend.onEnsure = () async {
      backend.selected = true;
    };
    final reopened = fixture.open();
    addTearDown(reopened.dispose);
    await reopened.initialize();

    expect(await reopened.send('after-restart'), isTrue);
    expect(backend.ensureCalls, 3);
    expect(backend.calls, 1);
    expect(fixture.remoteCalls, 0);
  });

  testWidgets(
    'reopened zero-config screen enables send after local restoration',
    (tester) async {
      // Break caught: the UI gate staying disabled even though send would restore local.
      final backend = _FakeLocalBackend(selected: false);
      final fixture = _Fixture(backend: backend);
      final first = fixture.open();
      await first.initialize();
      await first.loadHostProfile();
      first.dispose();

      backend.onEnsure = () async {
        backend.selected = true;
      };
      final reopened = fixture.open();
      addTearDown(reopened.dispose);
      await tester.pumpWidget(
        MaterialApp(home: AndroidPrivateAiScreen(chat: reopened)),
      );
      await reopened.initialize();
      await tester.pumpAndSettle();

      expect(reopened.localConfigured, isTrue);
      await tester.enterText(
        find.byKey(const Key('private-ai-draft')),
        'hello after restart',
      );
      await tester.pump();
      expect(
        tester
            .widget<IconButton>(find.byKey(const Key('private-ai-send')))
            .onPressed,
        isNotNull,
      );
      await tester.tap(find.byKey(const Key('private-ai-send')));
      await tester.pumpAndSettle();
      expect(backend.calls, 1);
      expect(fixture.remoteCalls, 0);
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

  test('本机模型默认收到超过 5 轮的完整历史', () async {
    final backend = _FakeLocalBackend(selected: true);
    final fixture = _Fixture(backend: backend);
    final chat = fixture.open();
    addTearDown(chat.dispose);
    await chat.initialize();
    await chat.loadHostProfile();
    for (var turn = 1; turn <= 6; turn++) {
      expect(await chat.send('local turn $turn'), isTrue);
    }
    expect(await chat.send('local turn 7'), isTrue);
    final history = backend.histories.last;
    expect(history, hasLength(6));
    expect(history.first.user, 'local turn 1');
    expect(history.last.user, 'local turn 6');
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

  bool selected;
  final bool fail;
  var calls = 0;
  var ensureCalls = 0;
  final histories = <List<({String user, String assistant})>>[];
  Future<void> Function()? onEnsure;

  @override
  Future<void> ensureReady() async {
    ensureCalls++;
    await onEnsure?.call();
  }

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
    histories.add(history);
    if (fail) throw const LocalModelChatUnavailable();
    return 'local reply';
  }

  @override
  Future<void> cancelLocalReply() async {}
}
