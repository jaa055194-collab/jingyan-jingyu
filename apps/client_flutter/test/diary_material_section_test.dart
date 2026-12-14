import 'package:client_flutter/features/companion/diary_material_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_diary_material_api.dart';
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
  bool readItinerary = false,
  bool readChat = false,
  bool defaults = true,
}) => {
  'revision': revision,
  'readItinerary': readItinerary,
  'readChat': readChat,
  'defaults': defaults,
  'updatedAt': defaults ? null : '2026-12-14T00:00:00.000Z',
};

void main() {
  late _FixtureConnection connection;
  late OwnerDiaryMaterialApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = OwnerDiaryMaterialApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DiaryMaterialSection(
            api: api,
            aiAccountId: 'ai-1',
            isCurrent: () => true,
            canContactHost: () => true,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('both switches default to off and nothing is written', (
    tester,
  ) async {
    connection.getter = (_) => _json();
    await pump(tester);
    expect(
      find.byKey(const Key('diary-material-itinerary-switch')),
      findsOneWidget,
    );
    expect(find.byKey(const Key('diary-material-chat-switch')), findsOneWidget);
    expect(find.byKey(const Key('diary-material-default-note')), findsOneWidget);
    expect(find.text('已关闭：日记不读取她的行程。'), findsOneWidget);
    expect(find.text('已关闭：日记不读取任何聊天内容。'), findsOneWidget);
    expect(connection.requests.where((entry) => entry.$1 != 'GET'), isEmpty);
  });

  testWidgets('turning the chat switch on asks for the disclosure first', (
    tester,
  ) async {
    connection.getter = (_) => _json();
    connection.writer = (_, _) =>
        _json(revision: 1, readChat: true, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('diary-material-chat-switch')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const Key('diary-material-chat-disclosure')),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('diary-material-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'PUT'), isEmpty);

    await tester.tap(find.byKey(const Key('diary-material-chat-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('diary-material-confirm')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'expectedRevision': 0,
      'readItinerary': false,
      'readChat': true,
    });
  });

  testWidgets('the two switches are independent', (tester) async {
    connection.getter = (_) =>
        _json(revision: 2, readItinerary: true, defaults: false);
    connection.writer = (_, _) =>
        _json(revision: 3, readItinerary: true, readChat: true, defaults: false);
    await pump(tester);
    expect(find.text('已开启：日记会读取她当天的行程。'), findsOneWidget);

    await tester.tap(find.byKey(const Key('diary-material-chat-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('diary-material-confirm')));
    await tester.pumpAndSettle();

    expect(connection.bodies.last, {
      'expectedRevision': 2,
      'readItinerary': true,
      'readChat': true,
    });
  });

  testWidgets('turning a switch off writes one CAS request without a dialog', (
    tester,
  ) async {
    connection.getter = (_) =>
        _json(revision: 4, readItinerary: true, readChat: true, defaults: false);
    connection.writer = (_, _) => _json(revision: 5, defaults: false);
    await pump(tester);
    await tester.tap(find.byKey(const Key('diary-material-itinerary-switch')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'PUT');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'expectedRevision': 4,
      'readItinerary': false,
      'readChat': true,
    });
    expect(find.byKey(const Key('diary-material-notice')), findsOneWidget);
  });

  testWidgets('an unreadable switch stays read-only', (tester) async {
    connection.getter = (_) => throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    await pump(tester);
    expect(find.byKey(const Key('diary-material-status')), findsOneWidget);
    expect(
      find.byKey(const Key('diary-material-chat-switch')),
      findsNothing,
    );
  });
}
