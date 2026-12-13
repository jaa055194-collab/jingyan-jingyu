import 'package:client_flutter/features/ai_config/owner_history_context_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_history_context_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FixtureConnection extends HostConnection {
  _FixtureConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  Map<String, Object?> Function(String path)? getter;
  Map<String, Object?> Function(String method, String path)? writer;
  final List<(String, String)> requests = [];
  final List<Map<String, Object?>?> bodies = [];

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    requests.add((method, path));
    bodies.add(body);
    if (method == 'GET') {
      final json = getter?.call(path);
      if (json == null) throw StateError('unexpected GET $path');
      return json;
    }
    final json = writer?.call(method, path);
    if (json == null) throw StateError('unexpected $method $path');
    return json;
  }
}

Map<String, Object?> _json({
  int revision = 0,
  bool enabled = true,
  bool defaults = true,
}) => {
  'revision': revision,
  'enabled': enabled,
  'defaults': defaults,
  'updatedAt': defaults ? null : '2026-12-14T00:00:00.000Z',
};

void main() {
  late _FixtureConnection connection;
  late OwnerHistoryContextApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = OwnerHistoryContextApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OwnerHistoryContextSection(
            api: api,
            profile: 'profile-a',
            aiLabel: '小鲸',
            isCurrent: () => true,
            canContactHost: () => true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('default-on shows the upgrade disclosure and writes nothing', (
    tester,
  ) async {
    connection.getter = (_) => _json();
    await pump(tester);
    expect(find.byKey(const Key('history-context-switch')), findsOneWidget);
    expect(
      find.byKey(const Key('history-context-default-note')),
      findsOneWidget,
    );
    expect(
      find.textContaining('开启后近期对话会交给模型'),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 != 'GET'), isEmpty);
  });

  testWidgets('turning it off writes one CAS request', (tester) async {
    connection.getter = (_) => _json();
    connection.writer = (_, _) => _json(revision: 1, enabled: false, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('history-context-switch')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(writes.single.$2, '/api/v1/ai-profiles/profile-a/owner-history-context');
    expect(connection.bodies.last, {'expectedRevision': 0, 'enabled': false});
    expect(find.byKey(const Key('history-context-notice')), findsOneWidget);
    expect(
      find.text('已关闭：这个 AI 的对话不再附带历史。'),
      findsWidgets,
    );
  });

  testWidgets('turning it on asks for the disclosure first', (tester) async {
    connection.getter = (_) => _json(enabled: false, defaults: false);
    connection.writer = (_, _) => _json(revision: 3, enabled: true, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('history-context-switch')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('history-context-disclosure')), findsOneWidget);
    expect(find.textContaining('开启后近期对话会交给模型'), findsWidgets);
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('history-context-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('history-context-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('history-context-confirm')));
    await tester.pumpAndSettle();

    expect(connection.requests.where((entry) => entry.$1 == 'PUT').length, 1);
    expect(connection.bodies.last, {'expectedRevision': 0, 'enabled': true});
    expect(find.text('已开启：近期对话会交给模型。'), findsOneWidget);
  });

  testWidgets('an unreadable switch is reported honestly and stays read-only', (
    tester,
  ) async {
    connection.getter = (_) => throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    await pump(tester);
    expect(find.byKey(const Key('history-context-status')), findsOneWidget);
    expect(find.byKey(const Key('history-context-switch')), findsNothing);
  });
}
