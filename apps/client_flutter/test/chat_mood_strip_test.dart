// CR-04 情绪天气常驻条 + 设置面板的 UI 契约。
//
// 生产 ChatPane 只在该会话是「本人 ↔ 本人 AI」canonical 1:1 聊天且
// `moodApiFor` 可用时渲染条；其他会话、分组、锁屏/离线/会话失效都不渲染。
// 条上的每一个字都来自宿主回执或诚实的本地状态；读取失败不自动重试。

import 'dart:async';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/mood_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

const _ownerId = 'owner-1';
const _aiId = 'ai-1';
const _aiConversation = 'c-ai';
const _friendConversation = 'c-friend';
const _groupConversation = 'g-1';
const _dayKey = '2026-12-02';
const _todayPath = '/api/v1/ai-profiles/$_aiId/mood/today';
const _settingsPath = '/api/v1/ai-profiles/$_aiId/mood/settings';

Map<String, Object?> _entry({
  String subject = 'owner',
  String weather = 'sunny',
  String source = 'manual',
}) => <String, Object?>{
  'subject': subject,
  'weather': weather,
  'source': source,
  'dayKey': _dayKey,
  'updatedAt': '2026-12-02T01:02:03.000Z',
};

Map<String, Object?> _today({
  bool enabled = true,
  String? ownerWeather = 'sunny',
  String? aiWeather = 'rainy',
}) => <String, Object?>{
  'enabled': enabled,
  'dayKey': _dayKey,
  'owner': ownerWeather == null
      ? null
      : _entry(weather: ownerWeather, source: 'manual'),
  'ai': aiWeather == null
      ? null
      : _entry(subject: 'ai', weather: aiWeather, source: 'life_engine'),
};

Map<String, Object?> _settings({
  bool enabled = true,
  bool allowInferred = false,
  bool allowCare = false,
}) => <String, Object?>{
  'enabled': enabled,
  'allowInferred': allowInferred,
  'allowCare': allowCare,
};

class _Call {
  _Call(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, Object?> body;
  String get key => '$method $path';
}

/// Receipt-shaped fake transport. It never opens a socket, returns only exact
/// host payloads, and records every request so the tests can prove one explicit
/// request per user action (no automatic retry).
class _FakeMoodConnection extends HostConnection {
  _FakeMoodConnection() : super(Uri.parse('http://mood.invalid'), 'test-token');

  final List<_Call> calls = <_Call>[];
  Map<String, Object?> today = _today();
  Map<String, Object?> settings = _settings();
  final List<Map<String, Object?>> todayWrites = <Map<String, Object?>>[];
  final List<Map<String, Object?>> settingsWrites = <Map<String, Object?>>[];
  bool failToday = false;
  bool failSettings = false;
  Completer<void>? holdToday;

  List<String> get operations => [for (final call in calls) call.key];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    final call = _Call(
      method,
      path,
      Map<String, Object?>.unmodifiable(body ?? const <String, Object?>{}),
    );
    calls.add(call);
    if (path == _todayPath) {
      if (method == 'GET') {
        final hold = holdToday;
        if (hold != null) await hold.future;
        if (failToday) {
          throw const HostRequestException(
            Failure(FailureCode.unavailable, '宿主暂不可用'),
          );
        }
        return today;
      }
      if (method == 'PUT') {
        todayWrites.add(call.body);
        final entry = _entry(weather: call.body['weather']! as String);
        today = <String, Object?>{...today, 'enabled': true, 'owner': entry};
        return entry;
      }
    }
    if (path == _settingsPath) {
      if (method == 'GET') {
        if (failSettings) {
          throw const HostRequestException(
            Failure(FailureCode.unavailable, '宿主暂不可用'),
          );
        }
        return settings;
      }
      if (method == 'PUT') {
        settingsWrites.add(call.body);
        settings = <String, Object?>{...settings, ...call.body};
        today = call.body['enabled'] == false
            ? <String, Object?>{
                ...today,
                'enabled': false,
                'owner': null,
                'ai': null,
              }
            : <String, Object?>{...today, 'enabled': true};
        return settings;
      }
    }
    throw StateError('unexpected $method $path');
  }
}

class _MoodModel extends TestShellModel {
  _MoodModel({required this.connection, this.hasAiName = true}) {
    connectedAccountId = _ownerId;
    online = true;
    locked = false;
    conversations = const [
      ShellConversation(id: _aiConversation, title: '小鲸', kind: 'direct'),
      ShellConversation(id: _friendConversation, title: '好友', kind: 'direct'),
      ShellConversation(
        id: _groupConversation,
        title: 'QA-Group',
        kind: 'group',
      ),
    ];
    selectedConversationId = _aiConversation;
    messages = const [
      ShellMessage(id: 'message-1', text: '今天也在忙。', outgoing: true),
      ShellMessage(id: 'message-2', text: '好，我先去忙。', status: '已发送'),
    ];
    queuedCount = 0;
  }

  final _FakeMoodConnection connection;
  final bool hasAiName;
  Object? sessionContext = 'session-1';

  @override
  Object? get ownAiSessionContext => sessionContext;

  @override
  List<ShellOwnedAi> get ownAiAccounts => hasAiName
      ? <ShellOwnedAi>[
          const ShellOwnedAi(
            accountId: _aiId,
            displayName: '小鲸',
            disabled: false,
          ),
        ]
      : const <ShellOwnedAi>[];

  @override
  String? stickyAiForConversation(String conversationId) =>
      conversationId == _aiConversation ? _aiId : null;

  @override
  MoodApi? moodApiFor(String aiAccountId) {
    if (aiAccountId != _aiId || !authenticated || !online || locked) {
      return null;
    }
    return MoodApi(connection);
  }
}

Future<void> _pumpPane(
  WidgetTester tester,
  _MoodModel model, {
  double width = 390,
  double textScale = 1,
  bool reducedMotion = false,
  bool settle = true,
}) async {
  tester.view.physicalSize = Size(width, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(textScale),
            disableAnimations: reducedMotion,
          ),
          child: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (_, _) => ChatPane(model: model, onBack: () {}),
            ),
          ),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Finder _strip() => find.byKey(const Key('chat-mood-strip'));
Finder _sheet() => find.byKey(const Key('chat-mood-sheet'));

int _todayReads(_FakeMoodConnection connection) =>
    connection.calls.where((call) => call.key == 'GET $_todayPath').length;

void main() {
  testWidgets('strip renders only in the canonical owner-AI direct chat', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);

    expect(_strip(), findsOneWidget);
    expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);

    model.selectedConversationId = _friendConversation;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_strip(), findsNothing);

    model.selectedConversationId = _groupConversation;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_strip(), findsNothing);

    model.selectedConversationId = _aiConversation;
    model.locked = true;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_strip(), findsNothing);
  });

  testWidgets('shows a short honest loading state, then host weather', (
    tester,
  ) async {
    final connection = _FakeMoodConnection()..holdToday = Completer<void>();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model, settle: false);
    await tester.pump();

    expect(_strip(), findsOneWidget);
    expect(find.text('正在读取今日天气…'), findsOneWidget);
    expect(_todayReads(connection), 1);

    connection.holdToday!.complete();
    connection.holdToday = null;
    await tester.pumpAndSettle();
    expect(find.text('正在读取今日天气…'), findsNothing);
    expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);
    expect(_todayReads(connection), 1);
  });

  testWidgets('renders 未记录 for a side without a host entry', (tester) async {
    final connection = _FakeMoodConnection()..today = _today(aiWeather: null);
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);
    expect(find.text('你：晴 · 小鲸：未记录'), findsOneWidget);
  });

  testWidgets('falls back to TA when the own-AI display name is unknown', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection, hasAiName: false);
    await _pumpPane(tester, model);
    expect(find.text('你：晴 · TA：雨'), findsOneWidget);
  });

  testWidgets('renders the disabled state with an explicit 开启 affordance', (
    tester,
  ) async {
    final connection = _FakeMoodConnection()
      ..today = _today(enabled: false, ownerWeather: null, aiWeather: null)
      ..settings = _settings(enabled: false);
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);
    expect(find.text('情绪天气已关闭 · 开启'), findsOneWidget);
    expect(_todayReads(connection), 1);
  });

  testWidgets('read failure shows retry and never retries automatically', (
    tester,
  ) async {
    final connection = _FakeMoodConnection()..failToday = true;
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);

    expect(find.textContaining('读取失败'), findsOneWidget);
    expect(find.byKey(const Key('chat-mood-retry')), findsOneWidget);
    expect(_todayReads(connection), 1);

    connection.failToday = false;
    await tester.tap(find.byKey(const Key('chat-mood-retry')));
    await tester.pumpAndSettle();
    expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);
    expect(_todayReads(connection), 2);
  });

  testWidgets(
    'tapping the enabled strip opens the sheet and saves a manual pick',
    (tester) async {
      final connection = _FakeMoodConnection();
      final model = _MoodModel(connection: connection);
      await _pumpPane(tester, model);

      await tester.tap(_strip());
      await tester.pumpAndSettle();
      expect(_sheet(), findsOneWidget);
      expect(find.text('情绪天气'), findsOneWidget);
      expect(find.text('今天你的天气'), findsOneWidget);
      expect(connection.settingsWrites, isEmpty);

      await tester.tap(find.byKey(const Key('mood-weather-cloudy')));
      await tester.pumpAndSettle();
      expect(connection.todayWrites, hasLength(1));
      expect(connection.todayWrites.single['weather'], 'cloudy');
      expect(connection.todayWrites.single['utcOffsetMinutes'], isA<int>());
      expect(find.textContaining('已保存'), findsOneWidget);

      await tester.tap(find.byKey(const Key('mood-sheet-close')));
      await tester.pumpAndSettle();
      expect(_sheet(), findsNothing);
      expect(find.text('你：多云 · 小鲸：雨'), findsOneWidget);
      // closes the sheet with one explicit refresh; no polling/retry loop.
      expect(_todayReads(connection), 2);
    },
  );

  testWidgets('disabled weather is enabled first, then today is written', (
    tester,
  ) async {
    final connection = _FakeMoodConnection()
      ..today = _today(enabled: false, ownerWeather: null, aiWeather: null)
      ..settings = _settings(enabled: false);
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);
    expect(find.text('情绪天气已关闭 · 开启'), findsOneWidget);

    await tester.tap(_strip());
    await tester.pumpAndSettle();
    expect(connection.settings['enabled'], isFalse);

    await tester.tap(find.byKey(const Key('mood-weather-rainy')));
    await tester.pumpAndSettle();
    expect(connection.settingsWrites, [
      {'enabled': true},
    ]);
    expect(connection.todayWrites.single['weather'], 'rainy');
    expect(
      connection.operations.indexOf('PUT $_settingsPath'),
      lessThan(connection.operations.indexOf('PUT $_todayPath')),
    );
    expect(find.textContaining('已保存'), findsOneWidget);
  });

  testWidgets('settings toggles persist only the changed host field', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);

    await tester.tap(_strip());
    await tester.pumpAndSettle();
    expect(find.textContaining('只保存宿主设置'), findsOneWidget);

    await tester.tap(find.byKey(const Key('mood-allow-care')));
    await tester.pumpAndSettle();
    expect(connection.settingsWrites.last, {'allowCare': true});

    await tester.tap(find.byKey(const Key('mood-enabled')));
    await tester.pumpAndSettle();
    expect(connection.settingsWrites.last, {'enabled': false});

    await tester.tap(find.byKey(const Key('mood-sheet-close')));
    await tester.pumpAndSettle();
    expect(find.text('情绪天气已关闭 · 开启'), findsOneWidget);
  });

  testWidgets('a session epoch change clears stale data and re-reads once', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);
    expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);

    connection.today = _today(ownerWeather: 'snowy');
    model.sessionContext = 'session-2';
    model.notifyListeners();
    await tester.pump();
    expect(find.text('你：晴 · 小鲸：雨'), findsNothing);
    expect(find.text('正在读取今日天气…'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(find.text('你：雪 · 小鲸：雨'), findsOneWidget);
    expect(_todayReads(connection), 2);
  });

  testWidgets('lock or logout removes the strip without a background retry', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);
    expect(_strip(), findsOneWidget);

    model.locked = true;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_strip(), findsNothing);

    model.locked = false;
    model.connectedAccountId = null;
    model.notifyListeners();
    await tester.pumpAndSettle();
    expect(_strip(), findsNothing);
    expect(_todayReads(connection), 1);
  });

  testWidgets('reduced motion still opens a usable sheet', (tester) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model, reducedMotion: true);

    await tester.tap(_strip());
    await tester.pumpAndSettle();
    expect(_sheet(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byKey(const Key('mood-allow-inferred')));
    await tester.pumpAndSettle();
    expect(connection.settingsWrites.last, {'allowInferred': true});
  });

  testWidgets('375 px at 2x text keeps the strip and sheet overflow-free', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model, width: 375, textScale: 2);
    expect(_strip(), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.tap(_strip());
    await tester.pumpAndSettle();
    expect(_sheet(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.ensureVisible(find.byKey(const Key('mood-allow-care')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('1280 px wide pane keeps the strip overflow-free', (
    tester,
  ) async {
    final connection = _FakeMoodConnection();
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model, width: 1280);
    expect(_strip(), findsOneWidget);
    expect(find.text('你：晴 · 小鲸：雨'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings read failure blocks writes honestly', (tester) async {
    final connection = _FakeMoodConnection()..failSettings = true;
    final model = _MoodModel(connection: connection);
    await _pumpPane(tester, model);

    await tester.tap(_strip());
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mood-settings-retry')), findsOneWidget);
    expect(find.textContaining('设置读取失败'), findsOneWidget);

    connection.failSettings = false;
    await tester.tap(find.byKey(const Key('mood-settings-retry')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('mood-settings-retry')), findsNothing);
    expect(connection.settingsWrites, isEmpty);
  });
}
