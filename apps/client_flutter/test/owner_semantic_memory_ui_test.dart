import 'dart:convert';

import 'package:client_flutter/features/ai_config/ai_config_problem_line.dart';
import 'package:client_flutter/features/ai_config/owner_semantic_memory_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_semantic_memory_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _updated = '2026-01-02T03:04:05.000Z';

Map<String, Object?> _state({
  int revision = 0,
  bool semanticEnabled = false,
  bool defaults = true,
  Object? updatedAt = _updated,
}) => {
  'revision': revision,
  'semanticEnabled': semanticEnabled,
  'defaults': defaults,
  'updatedAt': updatedAt,
};

class _SemanticConnection extends HostConnection {
  _SemanticConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  final states = <String, Map<String, Object?>>{
    'profile-a': _state(),
    'profile-b': _state(),
  };
  final calls = <(String method, String path, String raw)>[];
  int readStatus = 200;
  int writeStatus = 200;

  String _profileOf(String path) => path.split('/')[4];

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    calls.add(('GET', path, ''));
    if (readStatus != 200) {
      throw HostRequestException(
        Failure(switch (readStatus) {
          401 || 403 || 404 => FailureCode.forbidden,
          409 => FailureCode.conflict,
          _ => FailureCode.unavailable,
        }, 'semantic memory read failed'),
      );
    }
    return Map<String, Object?>.from(states[_profileOf(path)]!);
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    calls.add((method, path, body == null ? '' : jsonEncode(body)));
    if (writeStatus != 200) {
      throw HostRequestException(
        Failure(switch (writeStatus) {
          409 => FailureCode.conflict,
          401 || 403 || 404 => FailureCode.forbidden,
          _ => FailureCode.unavailable,
        }, 'semantic memory write failed'),
      );
    }
    final current = states[_profileOf(path)]!;
    final expected = body!['expectedRevision'];
    if (expected is! int || expected != current['revision']) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'semantic memory revision changed'),
      );
    }
    current['semanticEnabled'] = body['semanticEnabled']! as bool;
    current['revision'] = expected + 1;
    current['defaults'] = false;
    current['updatedAt'] = _updated;
    return Map<String, Object?>.from(current);
  }
}

void _expectProblemIcon(Finder text) {
  final line = find.ancestor(
    of: text,
    matching: find.byType(AiConfigProblemLine, skipOffstage: false),
  );
  expect(
    find.descendant(
      of: line,
      matching: find.byIcon(Icons.error_outline, skipOffstage: false),
      skipOffstage: false,
    ),
    findsOneWidget,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _SemanticConnection connection;
  late OwnerSemanticMemoryApi api;
  setUp(() {
    connection = _SemanticConnection();
    api = OwnerSemanticMemoryApi(connection);
  });
  tearDown(() async {
    await connection.close();
  });

  Finder key(String value) => find.byKey(Key(value));

  Future<void> pumpSection(
    WidgetTester t, {
    bool Function()? isCurrent,
    bool Function()? canContactHost,
  }) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OwnerSemanticMemorySection(
              api: api,
              profile: 'profile-a',
              aiLabel: '示例 A',
              isCurrent: isCurrent ?? () => true,
              canContactHost: canContactHost ?? () => true,
            ),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
  }

  Future<void> tap(WidgetTester t, String value) async {
    final found = key(value);
    expect(found, findsOneWidget, reason: value);
    await t.ensureVisible(found);
    await t.pumpAndSettle();
    await t.tap(found);
    await t.pumpAndSettle();
  }

  testWidgets('states the Kurolace scope and stays unloaded until read', (
    t,
  ) async {
    await pumpSection(t);
    expect(find.text('Kurolace 语义检索'), findsOneWidget);
    expect(find.textContaining('默认关闭'), findsOneWidget);
    expect(find.textContaining('生效 T0/T1'), findsOneWidget);
    expect(find.textContaining('不新增采集'), findsOneWidget);
    expect(find.textContaining('群聊'), findsOneWidget);
    expect(find.textContaining('按时间倒序'), findsOneWidget);
    expect(find.textContaining('不下载模型'), findsOneWidget);
    expect(find.text('尚未读取宿主状态。'), findsOneWidget);
    expect(key('auto-memory-semantic'), findsNothing);
    expect(connection.calls, isEmpty);

    await tap(t, 'auto-memory-semantic-read');
    expect(connection.calls.single.$1, 'GET');
    expect(key('auto-memory-semantic'), findsOneWidget);
    expect(
      t.widget<SwitchListTile>(key('auto-memory-semantic')).value,
      isFalse,
    );
    expect(find.textContaining('未开启'), findsOneWidget);
    expect(find.textContaining('2026-01-02T03:04:05.000Z'), findsOneWidget);
  });

  testWidgets('toggle sends the exact CAS body and reflects the receipt', (
    t,
  ) async {
    await pumpSection(t);
    await tap(t, 'auto-memory-semantic-read');
    await tap(t, 'auto-memory-semantic');
    expect(t.widget<SwitchListTile>(key('auto-memory-semantic')).value, isTrue);
    expect(jsonDecode(connection.calls.last.$3), {
      'expectedRevision': 0,
      'semanticEnabled': true,
    });
    expect(key('auto-memory-semantic-confirmed'), findsOneWidget);
    expect(find.textContaining('已开启'), findsOneWidget);

    await tap(t, 'auto-memory-semantic');
    expect(
      t.widget<SwitchListTile>(key('auto-memory-semantic')).value,
      isFalse,
    );
    expect(jsonDecode(connection.calls.last.$3), {
      'expectedRevision': 1,
      'semanticEnabled': false,
    });
    expect(connection.calls.where((c) => c.$1 == 'PUT'), hasLength(2));
  });

  testWidgets('a stale revision retires the switch and demands a fresh read', (
    t,
  ) async {
    await pumpSection(t);
    await tap(t, 'auto-memory-semantic-read');
    // Someone else changed the state between read and toggle: the CAS must
    // surface the conflict instead of guessing the new value.
    connection.states['profile-a']!['revision'] = 5;
    await tap(t, 'auto-memory-semantic');
    expect(key('auto-memory-semantic-unknown'), findsOneWidget);
    _expectProblemIcon(key('auto-memory-semantic-unknown'));
    expect(key('auto-memory-semantic'), findsNothing);
    expect(key('auto-memory-semantic-read'), findsOneWidget);
    expect(connection.calls.where((c) => c.$1 == 'PUT'), hasLength(1));
  });

  testWidgets('read refusals and failures are reported honestly', (t) async {
    connection.readStatus = 403;
    await pumpSection(t);
    await tap(t, 'auto-memory-semantic-read');
    expect(key('auto-memory-semantic-read-error'), findsOneWidget);
    _expectProblemIcon(key('auto-memory-semantic-read-error'));
    expect(key('auto-memory-semantic'), findsNothing);
    expect(key('auto-memory-semantic-read'), findsOneWidget);

    connection.readStatus = 500;
    await tap(t, 'auto-memory-semantic-read');
    expect(key('auto-memory-semantic-read-error'), findsOneWidget);

    connection.readStatus = 200;
    connection.states['profile-a'] = {..._state(), 'revision': -1};
    await tap(t, 'auto-memory-semantic-read');
    expect(key('auto-memory-semantic-read-error'), findsOneWidget);
  });

  testWidgets('a host 409 on the write is reported and never retried', (
    t,
  ) async {
    await pumpSection(t);
    await tap(t, 'auto-memory-semantic-read');
    connection.writeStatus = 409;
    await tap(t, 'auto-memory-semantic');
    expect(key('auto-memory-semantic-unknown'), findsOneWidget);
    expect(connection.calls.where((c) => c.$1 == 'PUT'), hasLength(1));
  });

  testWidgets('offline section refuses to read or write', (t) async {
    await pumpSection(t, canContactHost: () => false);
    expect(key('auto-memory-semantic-offline'), findsOneWidget);
    await tap(t, 'auto-memory-semantic-read');
    expect(connection.calls, isEmpty);
    expect(key('auto-memory-semantic'), findsNothing);
  });

  testWidgets('a detached section renders nothing and reads nothing', (
    t,
  ) async {
    await pumpSection(t, isCurrent: () => false);
    expect(key('owner-semantic-memory-section'), findsNothing);
    expect(find.text('Kurolace 语义检索'), findsNothing);
    expect(connection.calls, isEmpty);
  });
}
