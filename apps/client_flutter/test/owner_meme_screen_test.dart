import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/companion/owner_meme_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_meme_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final List<({String method, String path})> calls = [];
  bool failReads = false;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method: method, path: path));
    if (failReads) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    if (method == 'PUT') {
      return {'memeId': 'm-1', 'enabled': true, 'revision': 1};
    }
    return {
      'available': true,
      'dailyCap': 2,
      'dailyUses': 0,
      'items': [
        {
          'memeId': 'm-1',
          'triggerTerms': '桂花, 秋天',
          'semanticDescription': '用户喜欢桂花',
          'responseTemplate': '你说过喜欢桂花。',
          'sourceAt': '2026-01-01T00:00:00.000Z',
          'enabled': false,
          'revision': 0,
          'cooldownMinutes': 720,
          'lastUsedAt': null,
          'nextEligibleAt': null,
          'reason': 'disabled',
          'eligible': false,
        },
      ],
    };
  }
}

Future<void> _pump(
  WidgetTester tester,
  _FakeConnection connection, {
  String? aiAccountId = 'ai-1',
  Object? Function()? sessionContext,
  Listenable? sessionChanges,
}) async {
  tester.view.physicalSize = const Size(390, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(Brightness.light),
      home: OwnerMemeScreen(
        api: aiAccountId == null ? null : OwnerMemeApi(connection),
        aiAccountId: aiAccountId,
        aiDisplayName: '小鲸',
        sessionContext: sessionContext,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('lists memes with the disclosure and default-off state',
      (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    expect(find.byKey(const Key('owner-meme-body')), findsOneWidget);
    expect(find.byKey(const Key('owner-meme-item-m-1')), findsOneWidget);
    expect(find.textContaining('仅本机处理'), findsWidgets);
    expect(find.textContaining('未启用'), findsOneWidget);
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);
  });

  testWidgets('enabling requires a second confirmation', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    await _pump(tester, connection);

    await tester.tap(find.byKey(const Key('owner-meme-toggle-m-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('owner-meme-confirm')), findsOneWidget);
    expect(connection.calls.every((call) => call.method == 'GET'), isTrue);

    await tester.tap(find.byKey(const Key('owner-meme-confirm-enable')));
    await tester.pumpAndSettle();
    expect(connection.calls.any((call) => call.method == 'PUT'), isTrue);
  });

  testWidgets('unbound and failed states never fall back to cache',
      (tester) async {
    final failing = _FakeConnection()..failReads = true;
    addTearDown(failing.close);
    await _pump(tester, failing);
    expect(find.byKey(const Key('owner-meme-failed')), findsOneWidget);
    expect(find.byKey(const Key('owner-meme-body')), findsNothing);

    final idle = _FakeConnection();
    addTearDown(idle.close);
    await _pump(tester, idle, aiAccountId: null);
    expect(find.byKey(const Key('owner-meme-unbound')), findsOneWidget);
  });

  testWidgets('a locked or switched session clears the page', (tester) async {
    final connection = _FakeConnection();
    addTearDown(connection.close);
    final session = ValueNotifier<Object?>(Object());
    await _pump(
      tester,
      connection,
      sessionContext: () => session.value,
      sessionChanges: session,
    );
    expect(find.byKey(const Key('owner-meme-body')), findsOneWidget);
    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('owner-meme-session-invalid')), findsOneWidget);
    expect(find.byKey(const Key('owner-meme-body')), findsNothing);
  });
}
