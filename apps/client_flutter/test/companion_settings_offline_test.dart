import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/features/sticky/sticky_notes_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:material_ui/material_ui.dart';

class _MemoryStore implements ClientPersistence {
  Map<String, Object?>? value;
  @override
  Future<Map<String, Object?>?> read() async => value;
  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    value = Map<String, Object?>.of(snapshot);
  }
}

class _Host extends HostConnection {
  _Host() : super(Uri.parse('http://fixture.invalid'), 'fixture');
  final requests = <(String, String)>[];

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
    throw StateError('offline settings must not reach the host');
  }

  @override
  Future<List<Object?>> requestList(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
  }) async {
    requests.add((method, path));
    throw StateError('offline settings must not reach the host');
  }
}

Map<String, Object?> _noteJson() => {
  'id': 'sticky-1',
  'aiAccountId': 'ai-1',
  'conversationId': 'direct-ai',
  'kind': 'todo',
  'text': '周五交报告',
  'quote': '周五要交报告',
  'sourceMessageIds': ['message-1'],
  'status': 'confirmed',
  'revision': 2,
  'boardRevision': 3,
  'dueAt': '2026-12-05T02:00:00.000Z',
  'utcOffsetMinutes': 480,
  'createdAt': '2026-11-29T02:00:00.000Z',
  'updatedAt': '2026-11-29T02:00:00.000Z',
  'decidedAt': '2026-11-29T02:00:00.000Z',
  'proposalExpiresAt': null,
  'upgradedCommitmentId': null,
  'reminderDeliveredAt': null,
};

class _BoardGateway implements StickyGateway {
  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 100,
  }) async => StickyBoardSnapshot(
    items: [StickyNote.fromJson(_noteJson())],
    boardRevision: 3,
  );

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async => throw StateError('clear is not part of this test');
}

class _OfflineRuntime extends ClientRuntime {
  _OfflineRuntime(List<ShellOwnedAi> rows) : rows = List.unmodifiable(rows) {
    connection = host;
    storage = _MemoryStore();
    _gateway = _BoardGateway();
    _repository = OfflineStickyRepository(
      storage: storage,
      accountId: 'owner',
      aiAccountId: 'ai-1',
      api: () => _gateway,
      isOnline: () => true,
    );
  }

  final List<ShellOwnedAi> rows;
  final host = _Host();
  late final _BoardGateway _gateway;
  late final OfflineStickyRepository _repository;
  bool lockedValue = false;

  Future<void> seedStickyCache() async {
    await _repository.load();
  }

  @override
  String? get connectedAccountId => 'owner';
  @override
  bool get online => false;
  @override
  bool get locked => lockedValue;
  @override
  bool get ownAiLoaded => true;
  @override
  List<ShellOwnedAi> get ownAiAccounts => rows;
  @override
  Object? get ownAiSessionContext => 1;

  @override
  OfflineStickyRepository? stickyRepositoryFor(String aiAccountId) {
    if (lockedValue || aiAccountId != 'ai-1') return null;
    return rows.any((row) => row.accountId == aiAccountId && !row.disabled)
        ? _repository
        : null;
  }

  @override
  bool stickySessionActive(
    String aiAccountId, {
    required Object? expectedContext,
    required String? expectedAccount,
  }) =>
      !lockedValue &&
      expectedContext == 1 &&
      expectedAccount == 'owner' &&
      rows.any((row) => row.accountId == aiAccountId && !row.disabled);

  void lockForTest() {
    lockedValue = true;
    notifyListeners();
  }

  void unlockForTest() {
    lockedValue = false;
    notifyListeners();
  }
}

Future<void> _openCompanion(WidgetTester tester, _OfflineRuntime runtime) async {
  addTearDown(runtime.dispose);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(430, 900);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SettingsScreen(model: runtime, onBack: () {}),
      ),
    ),
  );
  await tester.pumpAndSettle();
  final entry = find.byKey(const Key('open-companion'));
  await tester.scrollUntilVisible(
    entry,
    350,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('offline Settings uses runtime own-AI snapshot without network', (
    tester,
  ) async {
    final runtime = _OfflineRuntime(const [
      ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
    ]);
    await _openCompanion(tester, runtime);
    expect(find.byType(CompanionHomeScreen), findsOneWidget);
    expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
    expect(find.textContaining('当前离线'), findsOneWidget);
    expect(find.byKey(const Key('companion-failed')), findsNothing);
    expect(runtime.host.requests, isEmpty);
  });

  testWidgets('lock removes the Settings companion root route and nested sticky board', (
    tester,
  ) async {
    final runtime = _OfflineRuntime(const [
      ShellOwnedAi(accountId: 'ai-1', displayName: '小鲸', disabled: false),
    ]);
    await runtime.seedStickyCache();
    await _openCompanion(tester, runtime);
    expect(find.byType(CompanionHomeScreen), findsOneWidget);
    await tester.ensureVisible(find.byKey(const Key('open-sticky-notes')));
    await tester.tap(find.byKey(const Key('open-sticky-notes')));
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsOneWidget);
    expect(find.text('周五交报告'), findsOneWidget);

    runtime.lockForTest();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byType(CompanionHomeScreen), findsNothing);
    expect(find.text('周五交报告'), findsNothing);
    expect(find.byKey(const Key('open-sticky-notes')), findsNothing);

    runtime.unlockForTest();
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsNothing);
    expect(find.byType(CompanionHomeScreen), findsNothing);
    expect(find.byKey(const Key('open-sticky-notes')), findsNothing);
  });

  testWidgets('offline Settings without cached AI shows an honest empty state', (
    tester,
  ) async {
    final runtime = _OfflineRuntime(const []);
    await _openCompanion(tester, runtime);
    expect(find.byKey(const Key('companion-no-ai')), findsOneWidget);
    expect(find.byKey(const Key('companion-failed')), findsNothing);
    expect(runtime.host.requests, isEmpty);
  });
}