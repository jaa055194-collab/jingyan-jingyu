import 'package:client_flutter/features/ai_config/owner_image_vision_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_image_vision_api.dart';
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

Map<String, Object?> _json({int revision = 0, bool enabled = false}) => {
  'conversationId': 'direct-1',
  'enabled': enabled,
  'revision': revision,
  'allowRemote': false,
  'remoteRecipient': null,
  'disclosure': 'host disclosure',
};

void main() {
  late _FixtureConnection connection;
  late OwnerImageVisionApi api;

  setUp(() {
    connection = _FixtureConnection();
    api = OwnerImageVisionApi(connection);
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: OwnerImageVisionSection(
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
    expect(find.byKey(const Key('image-vision-switch')), findsOneWidget);
    expect(find.byKey(const Key('image-vision-disclosure-note')), findsOneWidget);
    expect(
      find.textContaining('图片只在本机处理；远程视觉服务默认关闭'),
      findsOneWidget,
    );
    expect(connection.requests.where((entry) => entry.$1 != 'GET'), isEmpty);
  });

  testWidgets('turning it on asks for the disclosure first', (tester) async {
    connection.getter = (_) => _json();
    connection.writer = (_, _) => _json(revision: 1, enabled: true);
    await pump(tester);
    await tester.tap(find.byKey(const Key('image-vision-switch')));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('image-vision-disclosure')), findsOneWidget);
    expect(find.textContaining('开启需单独授权并可能产生费用'), findsWidgets);
    expect(connection.requests.where((entry) => entry.$1 == 'POST'), isEmpty);

    await tester.tap(find.byKey(const Key('image-vision-cancel')));
    await tester.pumpAndSettle();
    expect(connection.requests.where((entry) => entry.$1 == 'POST'), isEmpty);

    await tester.tap(find.byKey(const Key('image-vision-switch')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('image-vision-confirm')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'POST');
    expect(writes.length, 1);
    expect(
      writes.single.$2,
      '/api/v1/ai-profiles/profile-a/owner-image-vision',
    );
    expect(connection.bodies.last, {
      'action': 'set',
      'expectedRevision': 0,
      'enabled': true,
      'allowRemote': false,
      'acknowledgeDisclosure': true,
    });
  });

  testWidgets('turning it off writes one CAS request', (tester) async {
    connection.getter = (_) => _json(revision: 3, enabled: true);
    connection.writer = (_, _) => _json(revision: 4);
    await pump(tester);
    await tester.tap(find.byKey(const Key('image-vision-switch')));
    await tester.pumpAndSettle();

    final writes = connection.requests.where((entry) => entry.$1 == 'POST');
    expect(writes.length, 1);
    expect(connection.bodies.last, {
      'action': 'set',
      'expectedRevision': 3,
      'enabled': false,
      'allowRemote': false,
      'acknowledgeDisclosure': false,
    });
    expect(find.byKey(const Key('image-vision-notice')), findsOneWidget);
  });

  testWidgets('an unreadable switch stays read-only', (tester) async {
    connection.getter = (_) => throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
    await pump(tester);
    expect(find.byKey(const Key('image-vision-status')), findsOneWidget);
    expect(find.byKey(const Key('image-vision-switch')), findsNothing);
  });
}
