/// R3/W5 交互物持久层抽象 + 内存实现（SQLite 实现在 `sqlite_interact_store.dart`）。
///
/// 服务层只通过本接口读写：对象动态行、独占 claim、命令幂等回执。事务内只做
/// DB 读写（不调用 PresenceService/布局存储，遵守 `SqliteDatabase` 事务约束）；
/// 内存实现与 SQLite 实现语义一致（事务回滚、active claim 唯一、回执 PK）。
library;

import 'dart:async';

/// `world_object_state` 行：对象当前动态状态（默认对象不落行）。
class InteractObjectRow {
  const InteractObjectRow({
    required this.spaceId,
    required this.objectId,
    required this.revision,
    required this.state,
    required this.roomId,
    required this.updatedAt,
    this.x,
    this.z,
    this.yaw,
    this.safeRoomId,
    this.safeX,
    this.safeZ,
    this.safeYaw,
  });

  final String spaceId;
  final String objectId;
  final int revision;
  final String state;
  final String roomId;
  final double? x;
  final double? z;
  final double? yaw;
  final String? safeRoomId;
  final double? safeX;
  final double? safeZ;
  final double? safeYaw;
  final DateTime updatedAt;

  InteractObjectRow copyWith({
    int? revision,
    String? state,
    String? roomId,
    double? x,
    double? z,
    double? yaw,
    String? safeRoomId,
    double? safeX,
    double? safeZ,
    double? safeYaw,
    DateTime? updatedAt,
    bool clearPosition = false,
  }) => InteractObjectRow(
    spaceId: spaceId,
    objectId: objectId,
    revision: revision ?? this.revision,
    state: state ?? this.state,
    roomId: roomId ?? this.roomId,
    x: clearPosition ? null : (x ?? this.x),
    z: clearPosition ? null : (z ?? this.z),
    yaw: clearPosition ? null : (yaw ?? this.yaw),
    safeRoomId: safeRoomId ?? this.safeRoomId,
    safeX: safeX ?? this.safeX,
    safeZ: safeZ ?? this.safeZ,
    safeYaw: safeYaw ?? this.safeYaw,
    updatedAt: updatedAt ?? this.updatedAt,
  );
}

/// `world_interaction_leases` 行：通用独占预约/租约账本。
class InteractClaim {
  const InteractClaim({
    required this.claimId,
    required this.spaceId,
    required this.resourceId,
    required this.resourceKind,
    this.slotId = InteractClaim.seatSlot,
    required this.holderKind,
    required this.holderId,
    required this.acquiredAt,
    this.deviceId,
    this.actionId,
    this.hostEpoch,
    this.controlGen = 0,
    this.leaseExpiresAt,
    this.releasedAt,
    this.releaseReason,
  });

  final String claimId;
  final String spaceId;

  /// 被占用的交互物 id（`light:...`/`furn:...`；W4 未来 `spot:*`）。
  final String resourceId;

  /// `seat` / `item`（未来 `activity_spot`）。
  final String resourceKind;

  /// 占用槽位：单椅 `'0'`，整件搬动保留槽 `'@carry'`。占用键 =
  /// `(spaceId, resourceId, slotId)`；整件搬动与任意座位槽互斥。
  final String slotId;

  /// `account`（人类） / `ai`。
  final String holderKind;
  final String holderId;
  final String? deviceId;
  final String? actionId;

  /// 获取时的宿主进程代次与连接代次（旧关闭/旧释放/迟到回包影响 0 行）。
  final String? hostEpoch;
  final int controlGen;
  final DateTime acquiredAt;
  final DateTime? leaseExpiresAt;
  final DateTime? releasedAt;
  final String? releaseReason;

  bool get isActive => releasedAt == null;

  static const String seatSlot = '0';
  static const String carrySlot = '@carry';
}

/// `world_command_receipts` 行：命令幂等回执。
class InteractReceipt {
  const InteractReceipt({
    required this.accountId,
    required this.deviceId,
    required this.commandId,
    required this.requestHash,
    required this.resultJson,
    required this.createdAt,
    required this.expiresAt,
  });

  final String accountId;
  final String deviceId;
  final String commandId;
  final String requestHash;
  final String resultJson;
  final DateTime createdAt;
  final DateTime expiresAt;
}

/// 事务内操作面。
abstract interface class InteractTx {
  Future<InteractObjectRow?> readObject(String spaceId, String objectId);
  Future<List<InteractObjectRow>> readObjects(String spaceId);
  Future<void> writeObject(InteractObjectRow row);
  Future<InteractClaim?> readClaim(String claimId);
  Future<InteractClaim?> readActiveClaim(String spaceId, String resourceId);

  /// 某对象当前全部 active claim（全部槽位；槽位互斥/多槽判断用）。
  Future<List<InteractClaim>> readActiveClaimsForObject(
    String spaceId,
    String objectId,
  );
  Future<List<InteractClaim>> readActiveClaims(String spaceId);

  /// 某持有者（+ 设备，`anyDevice=true` 时忽略设备）的 active claim。
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String spaceId,
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  });
  Future<List<InteractClaim>> readActiveClaimsOfSpaceByHolder(
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  });

  /// 插入 claim；active 唯一索引冲突（同资源已有 active claim）返回 false。
  Future<bool> insertClaim(InteractClaim claim);
  Future<void> updateClaim(InteractClaim claim);
  Future<InteractReceipt?> readReceipt(
    String accountId,
    String deviceId,
    String commandId,
  );
  Future<void> writeReceipt(InteractReceipt receipt);
  Future<void> deleteReceipt(
    String accountId,
    String deviceId,
    String commandId,
  );

  /// 撤权清场：删除某账号的全部命令回执（解除后旧命令重放不得生效）。
  Future<void> deleteReceiptsForAccount(String accountId);
}

/// 交互物存储契约。
abstract interface class InteractStore {
  Future<T> transaction<T>(Future<T> Function(InteractTx tx) body);
  Future<List<InteractObjectRow>> readObjects(String spaceId);
  Future<List<InteractClaim>> readActiveClaims({String? spaceId});
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String holderId, {
    String? deviceId,
    String? spaceId,
    bool anyDevice = false,
  });

  /// 有界清理：过期回执 + 超过保留期的已释放 claim。
  Future<void> prune({
    required DateTime now,
    required DateTime releaseRetention,
  });
}

/// 进程内实现（默认装配/纯内存测试；语义与 SQLite 实现一致）。
class InMemoryInteractStore implements InteractStore {
  final Map<String, InteractObjectRow> _objects = <String, InteractObjectRow>{};
  final Map<String, InteractClaim> _claims = <String, InteractClaim>{};
  final Map<String, InteractReceipt> _receipts = <String, InteractReceipt>{};
  Future<void>? _tail;

  static String _objectKey(String spaceId, String objectId) =>
      '$spaceId/$objectId';
  static String _receiptKey(String account, String device, String command) =>
      '$account/$device/$command';

  @override
  Future<T> transaction<T>(Future<T> Function(InteractTx tx) body) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      if (previous != null) await previous;
      final objects = Map<String, InteractObjectRow>.of(_objects);
      final claims = Map<String, InteractClaim>.of(_claims);
      final receipts = Map<String, InteractReceipt>.of(_receipts);
      try {
        return await body(_MemoryTx(this));
      } catch (_) {
        _objects
          ..clear()
          ..addAll(objects);
        _claims
          ..clear()
          ..addAll(claims);
        _receipts
          ..clear()
          ..addAll(receipts);
        rethrow;
      } finally {
        done.complete();
        if (identical(_tail, done.future)) _tail = null;
      }
    }();
  }

  List<InteractObjectRow> _objectsOf(String spaceId) =>
      _objects.values.where((row) => row.spaceId == spaceId).toList()
        ..sort((a, b) => a.objectId.compareTo(b.objectId));

  List<InteractClaim> _activeClaimsFiltered({
    String? spaceId,
    String? holderId,
    String? deviceId,
    bool anyDevice = false,
  }) {
    final list =
        _claims.values
            .where(
              (claim) =>
                  claim.isActive &&
                  (spaceId == null || claim.spaceId == spaceId) &&
                  (holderId == null || claim.holderId == holderId) &&
                  (anyDevice ||
                      deviceId == null ||
                      claim.deviceId == deviceId),
            )
            .toList()
          ..sort((a, b) => a.claimId.compareTo(b.claimId));
    return list;
  }

  @override
  Future<List<InteractObjectRow>> readObjects(String spaceId) async =>
      _objectsOf(spaceId);

  @override
  Future<List<InteractClaim>> readActiveClaims({String? spaceId}) async =>
      _activeClaimsFiltered(spaceId: spaceId);

  @override
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String holderId, {
    String? deviceId,
    String? spaceId,
    bool anyDevice = false,
  }) async => _activeClaimsFiltered(
    spaceId: spaceId,
    holderId: holderId,
    deviceId: deviceId,
    anyDevice: anyDevice,
  );

  @override
  Future<void> prune({
    required DateTime now,
    required DateTime releaseRetention,
  }) async {
    _receipts.removeWhere(
      (_, receipt) => !receipt.expiresAt.isAfter(now),
    );
    _claims.removeWhere(
      (_, claim) =>
          claim.releasedAt != null && !claim.releasedAt!.isAfter(releaseRetention),
    );
  }
}

class _MemoryTx implements InteractTx {
  _MemoryTx(this.store);
  final InMemoryInteractStore store;

  @override
  Future<InteractObjectRow?> readObject(String spaceId, String objectId) async =>
      store._objects[InMemoryInteractStore._objectKey(spaceId, objectId)];

  @override
  Future<List<InteractObjectRow>> readObjects(String spaceId) async =>
      store._objectsOf(spaceId);

  @override
  Future<void> writeObject(InteractObjectRow row) async {
    store._objects[InMemoryInteractStore._objectKey(row.spaceId, row.objectId)] =
        row;
  }

  @override
  Future<InteractClaim?> readClaim(String claimId) async {
    final claim = store._claims[claimId];
    if (claim == null || !claim.isActive) return null;
    return claim;
  }

  @override
  Future<InteractClaim?> readActiveClaim(
    String spaceId,
    String resourceId,
  ) async {
    for (final claim in store._claims.values) {
      if (claim.spaceId == spaceId &&
          claim.resourceId == resourceId &&
          claim.isActive) {
        return claim;
      }
    }
    return null;
  }

  @override
  Future<List<InteractClaim>> readActiveClaimsForObject(
    String spaceId,
    String objectId,
  ) async {
    final list =
        store._claims.values
            .where(
              (c) =>
                  c.spaceId == spaceId &&
                  c.resourceId == objectId &&
                  c.isActive,
            )
            .toList()
          ..sort((a, b) => a.claimId.compareTo(b.claimId));
    return list;
  }

  @override
  Future<List<InteractClaim>> readActiveClaims(String spaceId) async =>
      store._activeClaimsFiltered(spaceId: spaceId);

  @override
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String spaceId,
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  }) async => store._activeClaimsFiltered(
    spaceId: spaceId,
    holderId: holderId,
    deviceId: deviceId,
    anyDevice: anyDevice,
  );

  @override
  Future<List<InteractClaim>> readActiveClaimsOfSpaceByHolder(
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  }) async => store._activeClaimsFiltered(
    holderId: holderId,
    deviceId: deviceId,
    anyDevice: anyDevice,
  );

  @override
  Future<bool> insertClaim(InteractClaim claim) async {
    if (store._claims.containsKey(claim.claimId)) {
      throw StateError('duplicate claim id');
    }
    for (final existing in store._claims.values) {
      if (existing.isActive &&
          existing.spaceId == claim.spaceId &&
          existing.resourceId == claim.resourceId &&
          existing.slotId == claim.slotId) {
        return false;
      }
    }
    store._claims[claim.claimId] = claim;
    return true;
  }

  @override
  Future<void> updateClaim(InteractClaim claim) async {
    if (!store._claims.containsKey(claim.claimId)) {
      throw StateError('claim not found');
    }
    store._claims[claim.claimId] = claim;
  }

  @override
  Future<InteractReceipt?> readReceipt(
    String accountId,
    String deviceId,
    String commandId,
  ) async => store._receipts[
    InMemoryInteractStore._receiptKey(accountId, deviceId, commandId)
  ];

  @override
  Future<void> writeReceipt(InteractReceipt receipt) async {
    store._receipts[
      InMemoryInteractStore._receiptKey(
        receipt.accountId,
        receipt.deviceId,
        receipt.commandId,
      )
    ] = receipt;
  }

  @override
  Future<void> deleteReceipt(
    String accountId,
    String deviceId,
    String commandId,
  ) async {
    store._receipts.remove(
      InMemoryInteractStore._receiptKey(accountId, deviceId, commandId),
    );
  }

  @override
  Future<void> deleteReceiptsForAccount(String accountId) async {
    store._receipts.removeWhere((_, receipt) => receipt.accountId == accountId);
  }
}
