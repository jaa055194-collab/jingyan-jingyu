import 'package:client_flutter/features/companion/about_me_screen.dart';
import 'package:client_flutter/net/companion_api.dart';
import 'package:client_flutter/net/host_connection.dart';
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

Map<String, Object?> _profileJson() => {
  'revision': 1,
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'profile': {
    'addressTerm': '小鲸',
    'birthday': '06-15',
    'likes': '热牛奶',
    'taboos': '不说教',
    'routine': '早睡',
    'importantDays': <Object?>[],
    'timezoneOffsetMinutes': 480,
  },
};

Map<String, Object?> _contextJson({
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
  late CompanionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = CompanionApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: AboutMeScreen(api: api, aiAccountId: 'ai-1')),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('default-on switch shows the upgrade disclosure and writes nothing', (
    tester,
  ) async {
    connection.getter = (path) => path.endsWith('/about-me-context')
        ? _contextJson()
        : _profileJson();
    await pump(tester);
    expect(find.byKey(const Key('about-me-context-switch')), findsOneWidget);
    expect(find.byKey(const Key('about-me-context-default-note')), findsOneWidget);
    expect(
      find.text('当前为默认开启（尚未显式确认）。开启后，你保存的关于我会用于这个 AI 的对话；不需要可随时关闭。'),
      findsOneWidget,
    );
    expect(
      connection.requests.where((entry) => entry.$1 != 'GET'),
      isEmpty,
    );
  });

  testWidgets('turning it off writes one CAS request and updates the copy', (
    tester,
  ) async {
    connection.getter = (path) => path.endsWith('/about-me-context')
        ? _contextJson()
        : _profileJson();
    connection.writer = (method, path) =>
        _contextJson(revision: 1, enabled: false, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('about-me-context-switch')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(writes.single.$2, '/api/v1/ai-profiles/ai-1/about-me-context');
    expect(connection.bodies.last, {'expectedRevision': 0, 'enabled': false});
    expect(find.text('已关闭：这个 AI 的对话不会使用关于我。'), findsOneWidget);
  });

  testWidgets('turning it on asks for the disclosure first', (tester) async {
    connection.getter = (path) => path.endsWith('/about-me-context')
        ? _contextJson(enabled: false, defaults: false)
        : _profileJson();
    connection.writer = (method, path) =>
        _contextJson(revision: 3, enabled: true, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('about-me-context-switch')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('about-me-context-disclosure')), findsOneWidget);
    expect(
      find.textContaining('开启后，你保存的关于我会用于这个 AI 的对话。'),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('about-me-context-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('about-me-context-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('about-me-context-confirm')));
    await tester.pumpAndSettle();

    expect(connection.requests.where((entry) => entry.$1 == 'PUT').length, 1);
    expect(connection.bodies.last, {'expectedRevision': 0, 'enabled': true});
    expect(find.text('已开启：保存的关于我会用于这个 AI 的对话。'), findsOneWidget);
  });

  testWidgets('an unreadable switch is reported honestly and stays read-only', (
    tester,
  ) async {
    connection.getter = (path) {
      if (path.endsWith('/about-me-context')) {
        throw const HostRequestException(
          Failure(FailureCode.unavailable, '宿主暂不可用'),
        );
      }
      return _profileJson();
    };
    await pump(tester);
    expect(find.byKey(const Key('about-me-context-status')), findsOneWidget);
    expect(find.byKey(const Key('about-me-context-switch')), findsNothing);
  });
}
