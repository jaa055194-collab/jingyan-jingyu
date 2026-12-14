import 'package:client_flutter/features/ai_config/owner_recall_authorization_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_recall_authorization_api.dart';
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
  bool enabled = false,
  String preset = 'safe',
  bool defaults = true,
}) => {
  'revision': revision,
  'enabled': enabled,
  'preset': preset,
  'defaults': defaults,
  'updatedAt': defaults ? null : '2026-12-14T00:00:00.000Z',
};

void main() {
  late _FixtureConnection connection;
  late OwnerRecallAuthorizationApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = OwnerRecallAuthorizationApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OwnerRecallAuthorizationSection(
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

  testWidgets('default-off shows the disclosure and writes nothing', (
    tester,
  ) async {
    connection.getter = (_) => _json();
    await pump(tester);
    expect(find.byKey(const Key('recall-auth-switch')), findsOneWidget);
    expect(find.byKey(const Key('recall-auth-default-note')), findsOneWidget);
    expect(
      find.textContaining('开启后该 AI 会在回复前检索你的历史与记忆'),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 != 'GET'), isEmpty);
  });

  testWidgets('the three short-named tiers are shown with one line each', (
    tester,
  ) async {
    connection.getter = (_) => _json();
    await pump(tester);
    expect(find.byKey(const Key('recall-preset-safe')), findsOneWidget);
    expect(find.byKey(const Key('recall-preset-balanced')), findsOneWidget);
    expect(find.byKey(const Key('recall-preset-memoryFirst')), findsOneWidget);
    expect(find.text('稳妥'), findsOneWidget);
    expect(find.text('均衡'), findsOneWidget);
    expect(find.text('记忆优先'), findsOneWidget);
    expect(find.text('回忆更多，但可能夹带不相关内容。'), findsOneWidget);
  });

  testWidgets('turning it on asks for the disclosure first', (tester) async {
    connection.getter = (_) => _json();
    connection.writer = (_, _) =>
        _json(revision: 1, enabled: true, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('recall-auth-switch')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('recall-auth-disclosure')), findsOneWidget);
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('recall-auth-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('recall-auth-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recall-auth-confirm')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'expectedRevision': 0,
      'enabled': true,
      'preset': 'safe',
    });
  });

  testWidgets('a non-default tier needs a second confirmation', (tester) async {
    connection.getter = (_) => _json(revision: 2, enabled: true, defaults: false);
    connection.writer = (_, _) =>
        _json(revision: 3, enabled: true, preset: 'memoryFirst', defaults: false);
    await pump(tester);

    await tester.tap(find.byKey(const Key('recall-preset-memoryFirst')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const Key('recall-auth-preset-disclosure')),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('recall-auth-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('recall-preset-memoryFirst')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('recall-auth-confirm')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'expectedRevision': 2,
      'enabled': true,
      'preset': 'memoryFirst',
    });
  });

  testWidgets('turning it off writes one CAS request', (tester) async {
    connection.getter = (_) => _json(revision: 3, enabled: true, defaults: false);
    connection.writer = (_, _) => _json(revision: 4, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('recall-auth-switch')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'expectedRevision': 3,
      'enabled': false,
      'preset': 'safe',
    });
    expect(find.byKey(const Key('recall-auth-notice')), findsOneWidget);
  });

  testWidgets('an unreadable switch stays read-only', (tester) async {
    connection.getter = (_) => throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    await pump(tester);
    expect(find.byKey(const Key('recall-auth-status')), findsOneWidget);
    expect(find.byKey(const Key('recall-auth-switch')), findsNothing);
  });
}
