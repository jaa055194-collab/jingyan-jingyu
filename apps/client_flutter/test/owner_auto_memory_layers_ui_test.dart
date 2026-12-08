import 'dart:convert';

import 'package:client_flutter/features/ai_config/owner_auto_memory_section.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/owner_auto_memory_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

const _target = {
  'providerId': 'fixture-provider',
  'model': 'fixture-model',
  'origin': 'https://provider.example.invalid:8443',
  'token': 'target-token-A',
};
const _created = '2026-01-01T09:00:00.000Z';

Map<String, Object?> _entry(
  String id,
  String text,
  String tier,
  String status,
) => {
  'id': id,
  'text': text,
  'tier': tier,
  'status': status,
  'createdAt': _created,
};

/// A minimal in-memory host that keeps settings/normal/private revisions in
/// step and enforces CAS, mirroring the real service contract.
class _LayersConnection extends HostConnection {
  _LayersConnection() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  int revision = 0;
  bool enabled = true;
  final normal = <Map<String, Object?>>[
    _entry('mem-t0', '记住我喜欢桂花', 't0', 'active'),
    _entry('mem-t1', '我最近睡得很晚', 't1', 'pending'),
  ];
  final private = <Map<String, Object?>>[];
  final calls = <(String method, String path, String raw)>[];

  Map<String, Object?> _list(List<Map<String, Object?>> entries) => {
    'revision': revision,
    'maxEntries': 50,
    'entries': entries,
  };

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    calls.add(('GET', path, ''));
    if (path.endsWith('/settings')) {
      return {'revision': revision, 'enabled': enabled, 'target': _target};
    }
    if (path.endsWith('/private')) {
      return Map<String, Object?>.from(_list(private));
    }
    return Map<String, Object?>.from(_list(normal));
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
    final raw = body == null ? '' : jsonEncode(body);
    calls.add((method, path, raw));
    final expected = body!['expectedRevision'];
    if (expected is! int || expected != revision) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, 'revision changed'),
      );
    }
    final segments = path.split('/');
    if (method == 'POST' && path.endsWith('/confirm')) {
      final target = normal.firstWhere(
        (e) => e['id'] == segments[segments.length - 2],
      );
      target['status'] = 'active';
    } else if (method == 'POST' && path.endsWith('/reject')) {
      normal.removeWhere((e) => e['id'] == segments[segments.length - 2]);
    } else if (method == 'POST' && path.endsWith('/private')) {
      final mid = segments[segments.length - 2];
      final idx = normal.indexWhere((e) => e['id'] == mid);
      final moved = Map<String, Object?>.from(normal.removeAt(idx));
      moved['tier'] = 't2';
      private.add(moved);
    } else if (method == 'DELETE' && path.contains('/private/')) {
      private.removeWhere((e) => e['id'] == segments.last);
    } else {
      throw StateError('unexpected route $method $path');
    }
    revision += 1;
    if (path.contains('/private')) {
      return Map<String, Object?>.from(_list(private));
    }
    return Map<String, Object?>.from(_list(normal));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _LayersConnection connection;
  late OwnerAutoMemoryApi api;
  setUp(() {
    connection = _LayersConnection();
    api = OwnerAutoMemoryApi(connection);
  });
  tearDown(() async => connection.close());

  Finder key(String value) => find.byKey(Key(value));

  Future<void> settle(WidgetTester t, String stage) async {
    try {
      await t.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 8),
      );
    } on FlutterError catch (error) {
      // Diagnostics for the evidence run; never expected to fire.
      // ignore: avoid_print
      print('SETTLE TIMEOUT at $stage: ${error.message}');
      rethrow;
    }
  }

  Future<void> pump(WidgetTester t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.resetPhysicalSize);
    addTearDown(t.view.resetDevicePixelRatio);
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: OwnerAutoMemorySection(
              api: api,
              profile: 'profile-a',
              aiLabel: '示例 A',
              isCurrent: () => true,
              canContactHost: () => true,
            ),
          ),
        ),
      ),
    );
    await settle(t, 'initial');
    await t.ensureVisible(key('auto-memory-read'));
    await t.tap(key('auto-memory-read'));
    await settle(t, 'read');
  }

  Future<void> tap(WidgetTester t, String value) async {
    final found = key(value);
    expect(found, findsOneWidget, reason: value);
    await t.ensureVisible(found);
    await t.pumpAndSettle();
    await t.tap(found);
    await t.pumpAndSettle();
  }

  testWidgets('summary shows all three tiers and the pending count', (t) async {
    connection.private.add(_entry('mem-t2', '私密内容', 't2', 'active'));
    await pump(t);
    expect(key('auto-memory-tier-summary'), findsOneWidget);
    expect(find.textContaining('待确认 1'), findsOneWidget);
    expect(find.textContaining('T2 私密 1'), findsOneWidget);
    expect(find.textContaining('T0 明确记忆 1'), findsOneWidget);
    expect(find.textContaining('T1 普通陈述 1'), findsOneWidget);
  });

  testWidgets('owner confirm activates a pending T1 through a dialog', (
    t,
  ) async {
    await pump(t);
    expect(key('auto-memory-confirm-mem-t1'), findsOneWidget);
    await tap(t, 'auto-memory-confirm-mem-t1');
    expect(key('auto-memory-confirm-dialog'), findsOneWidget);
    await tap(t, 'auto-memory-confirm-cancel');
    expect(connection.calls.where((c) => c.$1 == 'POST'), isEmpty);
    await tap(t, 'auto-memory-confirm-mem-t1');
    await tap(t, 'auto-memory-confirm-accept');
    expect(connection.calls.last.$2, endsWith('/mem-t1/confirm'));
    expect(find.textContaining('待确认 0'), findsOneWidget);
  });

  testWidgets('owner reject removes a pending T1 through a dialog', (t) async {
    await pump(t);
    await tap(t, 'auto-memory-reject-mem-t1');
    expect(key('auto-memory-reject-dialog'), findsOneWidget);
    await tap(t, 'auto-memory-reject-accept');
    expect(connection.calls.last.$2, endsWith('/mem-t1/reject'));
    expect(key('auto-memory-entry-mem-t1'), findsNothing);
    expect(find.textContaining('待确认 0'), findsOneWidget);
  });

  testWidgets('mark private moves an entry into the owner-only T2 block', (
    t,
  ) async {
    await pump(t);
    await tap(t, 'auto-memory-private-mem-t0');
    expect(key('auto-memory-private-dialog'), findsOneWidget);
    await tap(t, 'auto-memory-private-accept');
    expect(connection.calls.last.$2, endsWith('/mem-t0/private'));
    expect(key('auto-memory-entry-mem-t0'), findsNothing);
    expect(key('auto-memory-private-entry-mem-t0'), findsOneWidget);
    expect(find.textContaining('T2 私密 1'), findsOneWidget);
  });

  testWidgets('T2 entries are deletable only from the private block', (
    t,
  ) async {
    connection.private.add(_entry('mem-t2', '私密内容', 't2', 'active'));
    await pump(t);
    expect(key('auto-memory-private-entry-mem-t2'), findsOneWidget);
    // T2 never appears as a normal manager entry.
    expect(key('auto-memory-entry-mem-t2'), findsNothing);
    await tap(t, 'auto-memory-private-delete-mem-t2');
    expect(key('auto-memory-private-delete-dialog'), findsOneWidget);
    await tap(t, 'auto-memory-private-delete-accept');
    expect(connection.calls.last.$2, endsWith('/private/mem-t2'));
    expect(key('auto-memory-private-entry-mem-t2'), findsNothing);
    expect(find.textContaining('T2 私密 0'), findsOneWidget);
  });
}
