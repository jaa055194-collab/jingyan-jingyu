import 'dart:convert';

import 'package:client_flutter/data/offline_sticky_repository.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/sticky_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';

const _owner = 'owner';
const _ai = 'ai-1';

Map<String, Object?> _noteJson({
  String id = 'sticky-1',
  String text = '周五交报告',
  int boardRevision = 3,
}) => {
  'id': id,
  'aiAccountId': _ai,
  'conversationId': 'owner-ai-direct',
  'kind': 'todo',
  'text': text,
  'quote': '周五要交报告',
  'sourceMessageIds': ['message-1'],
  'status': 'confirmed',
  'revision': 2,
  'boardRevision': boardRevision,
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
  Map<String, Object?>? value;
  @override
  Future<Map<String, Object?>?> read() async => value == null
      ? null
      : jsonDecode(jsonEncode(value)) as Map<String, Object?>;

  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    value = jsonDecode(jsonEncode(snapshot)) as Map<String, Object?>;
  }
}

class _FailingStore extends _MemoryStore {
  bool fail = false;
  @override
  Future<void> write(Map<String, Object?> snapshot) async {
    if (fail) throw StateError('disk full');
    await super.write(snapshot);
  }
}

class _FakeGateway implements StickyGateway {
  bool online = true;
  bool failConflict = false;
  bool failPermanent = false;
  bool failTransient = false;
  StickyBoardSnapshot board = StickyBoardSnapshot(
    items: [StickyNote.fromJson(_noteJson())],
    boardRevision: 3,
  );
  final List<(int, String)> clears = [];
  final List<int> listLimits = [];
  final Map<String, StickyClearResult> operations = {};
  var nextBoard = 4;

  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 50,
  }) async {
    listLimits.add(limit);
    if (!online) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    if (failPermanent) {
      throw const HostRequestException(
        Failure(FailureCode.forbidden, '无权限'),
      );
    }
    return board;
  }

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async {
    clears.add((expectedBoardRevision, clientOperationId));
    final existing = operations[clientOperationId];
    if (existing != null) return existing;
    if (!online || failTransient) {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
    if (failPermanent) {
      throw const HostRequestException(
        Failure(FailureCode.invalidArgument, '参数无效'),
      );
    }
    if (failConflict || expectedBoardRevision != board.boardRevision) {
      throw const HostRequestException(
        Failure(FailureCode.conflict, '冲突'),
      );
    }
    final result = StickyClearResult(
      clearedCount: board.items.length,
      boardRevision: nextBoard++,
      applied: true,
    );
    operations[clientOperationId] = result;
    board = StickyBoardSnapshot(items: const [], boardRevision: result.boardRevision);
    return result;
  }
}

OfflineStickyRepository _repository({
  _MemoryStore? store,
  _FakeGateway? gateway,
  String ai = _ai,
  bool Function()? isOnline,
  bool Function()? isAllowed,
  String Function()? operationId,
}) {
  final persistence = store ?? _MemoryStore();
  final api = gateway ?? _FakeGateway();
  return OfflineStickyRepository(
    storage: persistence,
    accountId: _owner,
    aiAccountId: ai,
    api: () => api,
    isOnline: isOnline ?? () => api.online,
    isAllowed: isAllowed,
    newOperationId: operationId,
  );
}

void main() {
  test('online read seeds an encrypted-account-partition snapshot', () async {
    final store = _MemoryStore();
    final gateway = _FakeGateway();
    final repo = _repository(store: store, gateway: gateway);
    final board = await repo.load();
    expect(board.items.single.text, '周五交报告');
    expect(board.boardRevision, 3);
    expect(board.offline, isFalse);
    expect(board.pendingClear, isFalse);
    expect(repo.cachedAt, isNotNull);
    expect(gateway.listLimits, [100]);
    final raw = jsonEncode(store.value);
    expect(raw, contains(OfflineStickyRepository.sectionFor(_owner, _ai)));
    expect(raw, contains('周五交报告'));
    expect(raw, isNot(contains('other-account')));
    expect(store.value!.keys, [
      OfflineStickyRepository.sectionFor(_owner, _ai),
    ]);
  });

  test('100-row host board is cached in full and stays bounded at 100', () async {
    final store = _MemoryStore();
    final gateway = _FakeGateway()
      ..board = StickyBoardSnapshot(
        items: [
          for (var i = 0; i < 100; i++)
            StickyNote.fromJson(
              _noteJson(id: 'sticky-$i', text: '第 $i 条'),
            ),
        ],
        boardRevision: 3,
      );
    final repo = _repository(store: store, gateway: gateway);
    final online = await repo.load();
    expect(online.items, hasLength(100));
    expect(online.items.last.text, '第 99 条');
    expect(gateway.listLimits.single, 100);

    final offlineGateway = _FakeGateway()..online = false;
    final offline = _repository(
      store: store,
      gateway: offlineGateway,
      isOnline: () => offlineGateway.online,
    );
    final cached = await offline.load();
    expect(cached.offline, isTrue);
    expect(cached.items, hasLength(100));
    expect(cached.items.last.id, 'sticky-99');
  });

  test('offline read uses only the same account+AI cache', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    final offline = _repository(store: store, gateway: gateway);
    final board = await offline.load();
    expect(board.offline, isTrue);
    expect(board.items.single.text, '周五交报告');
    expect(board.cachedAt, isNotNull);
    expect(offline.pendingClearCount, 0);

    final otherAi = _repository(store: store, gateway: gateway, ai: 'ai-2');
    await expectLater(
      otherAi.load(),
      throwsA(
        isA<HostRequestException>().having(
          (error) => error.failure.details['offlineCacheEmpty'],
          'offline empty',
          isTrue,
        ),
      ),
    );
  });

  test('host rows for another AI are rejected before entering the cache', () async {
    final store = _MemoryStore();
    final gateway = _FakeGateway()
      ..board = StickyBoardSnapshot(
        items: [
          StickyNote.fromJson({
            ..._noteJson(),
            'aiAccountId': 'ai-2',
          }),
        ],
        boardRevision: 3,
      );
    final repo = _repository(store: store, gateway: gateway);
    await expectLater(
      repo.load(),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('归属'),
        ),
      ),
    );
    expect(store.value, isNull);
  });

  test('account partition is part of every section key', () {
    expect(
      OfflineStickyRepository.sectionFor('alice', 'ai-1'),
      isNot(OfflineStickyRepository.sectionFor('bob', 'ai-1')),
    );
    expect(
      OfflineStickyRepository.sectionFor('alice', 'ai-1'),
      isNot(OfflineStickyRepository.sectionFor('alice', 'ai-2')),
    );
  });

  test('malformed snapshot fails closed and is never replaced by empty', () async {
    final store = _MemoryStore();
    store.value = {
      OfflineStickyRepository.sectionFor(_owner, _ai): {
        'version': 1,
        'accountId': _owner,
        'aiAccountId': _ai,
        'cachedAt': 'not-a-time',
        'boardRevision': 3,
        'items': [_noteJson()],
        'queue': <Object?>[],
      },
    };
    final repo = _repository(store: store, gateway: _FakeGateway()..online = false);
    await expectLater(repo.load(), throwsFormatException);
    expect(store.value!.keys, [
      OfflineStickyRepository.sectionFor(_owner, _ai),
    ]);
    expect(jsonEncode(store.value), contains('not-a-time'));
  });

  test('offline clear persists one bounded CAS operation and never fakes host success', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    var operation = 0;
    final repo = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-${++operation}',
    );
    final first = await repo.clearAll();
    expect(first.pendingClear, isTrue);
    expect(first.boardRevision, 3);
    expect(first.items.single.text, '周五交报告');
    expect(repo.pendingClearCount, 1);
    expect(gateway.clears, isEmpty);

    final raw = jsonEncode(store.value);
    expect(raw, contains('op-1'));
    expect(raw, contains('"expectedBoardRevision":3'));
    expect(raw, isNot(contains('"status":"cleared"')));

    final repeated = await repo.clearAll();
    expect(repeated.pendingClear, isTrue);
    expect(repo.pendingClearCount, 1, reason: 'repeat clear coalesces');
    expect(operation, 1);
  });

  test('queue is bounded and rejects the 21st item before writing', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    var operation = 0;
    final repo = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-${++operation}',
    );
    // Prime a corrupt-but-valid queue directly with twenty distinct operations;
    // the repository itself coalesces online-readable repeated clears.
    store.value![OfflineStickyRepository.sectionFor(_owner, _ai)] = {
      'version': 1,
      'accountId': _owner,
      'aiAccountId': _ai,
      'cachedAt': '2026-11-29T02:00:00.000Z',
      'boardRevision': 3,
      'items': [_noteJson()],
      'queue': [
        for (var i = 0; i < 20; i++)
          {
            'expectedBoardRevision': 3,
            'clientOperationId': 'queued-$i',
            'queuedAt': '2026-11-29T02:00:00.000Z',
            'attempts': 0,
          },
      ],
    };
    await expectLater(
      repo.clearAll(),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          contains('待同步'),
        ),
      ),
    );
    expect(repo.pendingClearCount, 20);
  });

  test('successful write receipts update the encrypted cache for offline restart', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();

    final updatedDue = StickyNote.fromJson({
      ..._noteJson(),
      'revision': 3,
      'boardRevision': 4,
      'dueAt': '2026-12-06T02:00:00.000Z',
    });
    await seed.applyNote(updatedDue, boardRevision: 4);

    final gateway = _FakeGateway()..online = false;
    var operation = 0;
    final offline = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-${++operation}',
    );
    final board = await offline.load();
    expect(board.offline, isTrue);
    expect(board.boardRevision, 4);
    expect(board.items.single.revision, 3);
    expect(board.items.single.dueAt, DateTime.utc(2026, 12, 6, 2));
    await offline.clearAll();
    expect(jsonEncode(store.value), contains('"expectedBoardRevision":4'));

    final upgraded = StickyNote.fromJson({
      ..._noteJson(),
      'status': 'upgraded',
      'revision': 4,
      'boardRevision': 5,
      'upgradedCommitmentId': 'commitment-1',
    });
    await offline.applyNote(upgraded, boardRevision: 5, removed: true);
    final restarted = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
    );
    final afterUpgrade = await restarted.load();
    expect(afterUpgrade.items, isEmpty);
    expect(afterUpgrade.boardRevision, 5);
  });

  test('a cache write failure does not fake a successful receipt', () async {
    final store = _FailingStore();
    final seed = _repository(store: store);
    await seed.load();
    store.fail = true;
    final updated = StickyNote.fromJson({
      ..._noteJson(),
      'revision': 3,
      'boardRevision': 4,
    });
    await expectLater(
      seed.applyNote(updated, boardRevision: 4),
      throwsA(isA<StateError>()),
    );
    store.fail = false;
    final offline = _repository(
      store: store,
      gateway: _FakeGateway()..online = false,
    );
    expect((await offline.load()).boardRevision, 3);
  });

  test('restart restores the queue and online flush replays exactly once', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    var operation = 0;
    final offlineGateway = _FakeGateway()..online = false;
    final offline = _repository(
      store: store,
      gateway: offlineGateway,
      isOnline: () => offlineGateway.online,
      operationId: () => 'op-${++operation}',
    );
    await offline.clearAll();
    expect(offline.pendingClearCount, 1);

    final onlineGateway = _FakeGateway();
    final restarted = _repository(
      store: store,
      gateway: onlineGateway,
      isOnline: () => onlineGateway.online,
    );
    await restarted.load();
    expect(restarted.pendingClearCount, 1);
    final flushed = await restarted.flush();
    expect(flushed, isNotNull);
    expect(onlineGateway.clears, [(3, 'op-1')]);
    expect(restarted.pendingClearCount, 0);
    expect(restarted.lastClear, isNotNull);
    expect(restarted.lastClear!.applied, isTrue);

    await restarted.flush();
    expect(onlineGateway.clears, hasLength(1), reason: 'queue replay is once');
    final restartedAgain = _repository(
      store: store,
      gateway: onlineGateway,
      isOnline: () => onlineGateway.online,
    );
    expect(restartedAgain.pendingClearCount, 0);
    await restartedAgain.flush();
    expect(onlineGateway.clears, hasLength(1));
  });

  test('clear operation replay after a crash accepts the first host result', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    final offline = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-crash',
    );
    await offline.clearAll();
    gateway.online = true;
    gateway.operations['op-crash'] = const StickyClearResult(
      clearedCount: 1,
      boardRevision: 4,
      applied: true,
    );
    gateway.board = const StickyBoardSnapshot(items: [], boardRevision: 4);
    final retry = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
    );
    await retry.flush();
    expect(gateway.clears, [(3, 'op-crash')]);
    expect(retry.pendingClearCount, 0);
    expect(retry.lastClear!.clearedCount, 1);
  });

  test('409 marks conflict, pulls host latest and does not force a retry', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    final offline = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-conflict',
    );
    await offline.clearAll();
    gateway.online = true;
    gateway.failConflict = true;
    gateway.board = StickyBoardSnapshot(
      items: [StickyNote.fromJson(_noteJson(id: 'other-device', text: '另一台设备新增'))],
      boardRevision: 9,
    );
    final repo = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
    );
    await repo.flush();
    expect(gateway.clears, [(3, 'op-conflict')]);
    expect(repo.conflict, isTrue);
    expect(repo.pendingClearCount, 0);
    expect(repo.syncNotice, contains('冲突'));
    final board = await repo.load();
    expect(board.boardRevision, 9);
    expect(board.items.single.text, '另一台设备新增');

    await repo.flush();
    expect(gateway.clears, hasLength(1), reason: 'conflict is not force-retried');
  });

  test('transient failure keeps the queue; permanent failure stays visible', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway()..online = false;
    final offline = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
      operationId: () => 'op-permanent',
    );
    await offline.clearAll();
    gateway.online = true;
    gateway.failTransient = true;
    final transient = _repository(
      store: store,
      gateway: gateway,
      isOnline: () => gateway.online,
    );
    await transient.flush();
    expect(transient.pendingClearCount, 1);
    expect(transient.syncNotice, isNull);

    gateway.failTransient = false;
    gateway.failPermanent = true;
    await transient.flush();
    expect(transient.pendingClearCount, 1);
    expect(transient.syncNotice, contains('清空同步失败'));
    expect(transient.lastPermanentFailure, isTrue);
    await transient.flush();
    expect(gateway.clears, hasLength(3));
  });

  test('locked or account-switched sessions refuse reads and writes', () async {
    final store = _MemoryStore();
    final seed = _repository(store: store);
    await seed.load();
    final gateway = _FakeGateway();
    final repo = _repository(
      store: store,
      gateway: gateway,
      isAllowed: () => false,
    );
    await expectLater(repo.load(), throwsFormatException);
    await expectLater(repo.clearAll(), throwsFormatException);
    expect(gateway.clears, isEmpty);
  });
}