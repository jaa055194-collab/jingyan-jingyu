import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/features/companion/companion_home_screen.dart';
import 'package:client_flutter/features/sticky/sticky_notes_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/own_ai_api.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

Map<String, Object?> _noteJson() => {
  'id': 'sticky-1',
  'aiAccountId': 'ai-1',
  'conversationId': 'owner-ai-direct',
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

class _MemoryStore implements ClientPersistence {
  @override
  Future<Map<String, Object?>?> read() async => null;
  @override
  Future<void> write(Map<String, Object?> snapshot) async {}
}

class _Gateway implements StickyGateway {
  bool online = true;
  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 50,
  }) async {
    if (!online) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    return StickyBoardSnapshot(
      items: [StickyNote.fromJson(_noteJson())],
      boardRevision: 3,
    );
  }

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async => throw const HostRequestException(
    Failure(FailureCode.unavailable, '离线'),
  );
}

void main() {
  testWidgets('offline companion uses runtime cached own-AI rows and opens the sticky cache', (
    tester,
  ) async {
    final store = _MemoryStore();
    final gateway = _Gateway();
    final repository = OfflineStickyRepository(
      storage: store,
      accountId: 'owner',
      aiAccountId: 'ai-1',
      api: () => gateway,
      isOnline: () => gateway.online,
    );
    // Seed the encrypted cache online before the shell goes offline.
    expect((await repository.load()).items, hasLength(1));
    gateway.online = false;

    var enumerations = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: CompanionHomeScreen(
          loadOwnedAi: () async {
            enumerations++;
            return const [
              OwnedAiAccount(
                accountId: 'ai-1',
                displayName: '小鲸',
                disabled: false,
              ),
            ];
          },
          stickyRepositoryFor: (_) => repository,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('companion-ai-selector')), findsOneWidget);
    expect(find.byKey(const Key('open-sticky-notes')), findsOneWidget);
    expect(find.byKey(const Key('open-about-me')), findsNothing);
    expect(find.textContaining('当前离线'), findsOneWidget);
    expect(enumerations, greaterThanOrEqualTo(1));

    await tester.tap(find.byKey(const Key('open-sticky-notes')));
    await tester.pumpAndSettle();
    expect(find.byType(StickyNotesScreen), findsOneWidget);
    expect(find.byKey(const Key('companion-offline-banner')), findsOneWidget);
    expect(find.byKey(const Key('sticky-note-sticky-1')), findsOneWidget);
    expect(gateway.online, isFalse);
  });
}