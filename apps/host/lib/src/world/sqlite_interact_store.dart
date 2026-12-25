/// R3/W5 交互物存储的 SQLite 实现（迁移 913–915）。
///
/// * `world_object_state`：对象动态状态（PK space_id,object_id）。
/// * `world_interaction_leases`：独占 claim 账本；active 唯一索引
///   `(space_id, resource_id) WHERE released_at IS NULL` 作为抢座/抢物的最终兜底。
/// * `world_command_receipts`：命令幂等回执（PK account_id,device_id,command_id）。
library;

import '../ai/context/world_action_events.dart';
import '../storage/database.dart';
import 'interact_store.dart';

class SqliteInteractStore implements InteractStore {
  SqliteInteractStore({required this.database});

  final Database database;

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static DateTime? _time(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    final parsed = DateTime.tryParse(raw);
    return parsed?.toUtc();
  }

  static double? _double(Object? raw) =>
      raw is num && raw.isFinite ? raw.toDouble() : null;

  static InteractObjectRow? _parseObject(Map<String, Object?> row) {
    final spaceId = row['space_id'];
    final objectId = row['object_id'];
    final revision = row['revision'];
    final state = row['state'];
    final roomId = row['room_id'];
    final updatedAt = _time(row['updated_at']);
    if (spaceId is! String ||
        objectId is! String ||
        revision is! int ||
        revision < 1 ||
        state is! String ||
        roomId is! String ||
        updatedAt == null) {
      return null;
    }
    final rawX = row['x'];
    final rawZ = row['z'];
    final rawYaw = row['yaw'];
    final x = _double(rawX);
    final z = _double(rawZ);
    final yaw = _double(rawYaw);
    return InteractObjectRow(
      spaceId: spaceId,
      objectId: objectId,
      revision: revision,
      state: state,
      roomId: roomId,
      x: rawX == null ? null : (x ?? 0),
      z: rawZ == null ? null : (z ?? 0),
      yaw: rawYaw == null ? null : (yaw ?? 0),
      safeRoomId: row['safe_room_id'] as String?,
      safeX: _double(row['safe_x']),
      safeZ: _double(row['safe_z']),
      safeYaw: _double(row['safe_yaw']),
      updatedAt: updatedAt,
    );
  }

  static InteractClaim? _parseClaim(Map<String, Object?> row) {
    final spaceId = row['space_id'];
    final resourceId = row['object_id'];
    final resourceKind = row['resource_kind'];
    final holderKind = row['holder_kind'];
    final acquiredAt = _time(row['acquired_at']);
    if (row['lease_id'] is! String ||
        spaceId is! String ||
        resourceId is! String ||
        resourceKind is! String ||
        holderKind is! String ||
        row['resident_id'] is! String ||
        acquiredAt == null) {
      return null;
    }
    return InteractClaim(
      claimId: row['lease_id'] as String,
      spaceId: spaceId,
      resourceId: resourceId,
      resourceKind: resourceKind,
      slotId: row['slot_id'] as String? ?? InteractClaim.seatSlot,
      holderKind: holderKind,
      holderId: row['resident_id'] as String,
      deviceId: row['device_id'] as String?,
      actionId: row['action_id'] as String?,
      hostEpoch: row['host_epoch'] as String?,
      controlGen: row['control_gen'] as int? ?? 0,
      acquiredAt: acquiredAt,
      leaseExpiresAt: row['expires_ms'] is int
          ? DateTime.fromMillisecondsSinceEpoch(
              row['expires_ms']! as int,
              isUtc: true,
            )
          : null,
      releasedAt: _time(row['released_at']),
      releaseReason: row['release_reason'] as String?,
    );
  }

  static InteractReceipt? _parseReceipt(Map<String, Object?> row) {
    final accountId = row['account_id'];
    final deviceId = row['device_id'];
    final commandId = row['command_id'];
    final requestHash = row['request_hash'];
    final resultJson = row['result_json'];
    final createdAt = _time(row['created_at']);
    final expiresAt = _time(row['expires_at']);
    if (accountId is! String ||
        deviceId is! String ||
        commandId is! String ||
        requestHash is! String ||
        resultJson is! String ||
        createdAt == null ||
        expiresAt == null) {
      return null;
    }
    return InteractReceipt(
      accountId: accountId,
      deviceId: deviceId,
      commandId: commandId,
      requestHash: requestHash,
      resultJson: resultJson,
      createdAt: createdAt,
      expiresAt: expiresAt,
    );
  }

  @override
  Future<T> transaction<T>(Future<T> Function(InteractTx tx) body) =>
      database.transaction((tx) => body(_SqliteInteractTx(tx)));

  @override
  Future<List<InteractObjectRow>> readObjects(String spaceId) async {
    final rows = await database.query(
      'SELECT * FROM world_object_state WHERE space_id = ? ORDER BY object_id',
      [spaceId],
    );
    return _objectsFromRows(rows);
  }

  static List<InteractObjectRow> _objectsFromRows(
    List<Map<String, Object?>> rows,
  ) {
    final out = <InteractObjectRow>[];
    for (final row in rows) {
      final parsed = _parseObject(row);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  static List<InteractClaim> _claimsFromRows(
    List<Map<String, Object?>> rows,
  ) {
    final out = <InteractClaim>[];
    for (final row in rows) {
      final parsed = _parseClaim(row);
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  @override
  Future<List<InteractClaim>> readActiveClaims({String? spaceId}) async {
    final rows = spaceId == null
        ? await database.query(
            'SELECT * FROM world_interaction_leases WHERE released_at IS NULL '
            'ORDER BY lease_id',
          )
        : await database.query(
            'SELECT * FROM world_interaction_leases '
            "WHERE space_id = ? AND released_at IS NULL ORDER BY lease_id",
            [spaceId],
          );
    return _claimsFromRows(rows);
  }

  @override
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String holderId, {
    String? deviceId,
    String? spaceId,
    bool anyDevice = false,
  }) async {
    final where = <String>['resident_id = ?', 'released_at IS NULL'];
    final args = <Object?>[holderId];
    if (spaceId != null) {
      where.add('space_id = ?');
      args.add(spaceId);
    }
    if (!anyDevice && deviceId != null) {
      where.add('device_id = ?');
      args.add(deviceId);
    } else if (!anyDevice) {
      where.add('device_id IS NULL');
    }
    final rows = await database.query(
      'SELECT * FROM world_interaction_leases WHERE ${where.join(' AND ')} '
      'ORDER BY lease_id',
      args,
    );
    return _claimsFromRows(rows);
  }

  @override
  Future<void> prune({
    required DateTime now,
    required DateTime releaseRetention,
  }) async {
    await database.execute(
      'DELETE FROM world_command_receipts WHERE expires_at <= ?',
      [_iso(now)],
    );
    await database.execute(
      'DELETE FROM world_interaction_leases '
      'WHERE released_at IS NOT NULL AND released_at <= ?',
      [_iso(releaseRetention)],
    );
  }
}

class _SqliteInteractTx implements InteractTx, WorldActionEventTx {
  _SqliteInteractTx(this.tx);
  final Tx tx;

  @override
  Future<List<Map<String, Object?>>> query(
    String sql, [
    List<Object?> args = const <Object?>[],
  ]) => tx.query(sql, args);

  @override
  Future<int> execute(String sql, [List<Object?> args = const <Object?>[]]) =>
      tx.execute(sql, args);

  static String _iso(DateTime time) => SqliteInteractStore._iso(time);

  static List<Object?> _objectArgs(InteractObjectRow row) => [
    row.spaceId,
    row.objectId,
    row.revision,
    row.state,
    row.roomId,
    row.x,
    row.z,
    row.yaw,
    row.safeRoomId,
    row.safeX,
    row.safeZ,
    row.safeYaw,
    _iso(row.updatedAt),
  ];

  @override
  Future<InteractObjectRow?> readObject(
    String spaceId,
    String objectId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM world_object_state WHERE space_id = ? AND object_id = ?',
      [spaceId, objectId],
    );
    if (rows.isEmpty) return null;
    return SqliteInteractStore._parseObject(rows.single);
  }

  @override
  Future<List<InteractObjectRow>> readObjects(String spaceId) async {
    final rows = await tx.query(
      'SELECT * FROM world_object_state WHERE space_id = ? ORDER BY object_id',
      [spaceId],
    );
    return SqliteInteractStore._objectsFromRows(rows);
  }

  @override
  Future<void> writeObject(InteractObjectRow row) async {
    await tx.execute(
      'INSERT INTO world_object_state('
      'space_id, object_id, revision, state, room_id, x, z, yaw, '
      'safe_room_id, safe_x, safe_z, safe_yaw, updated_at'
      ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?) '
      'ON CONFLICT(space_id, object_id) DO UPDATE SET '
      'revision=excluded.revision, state=excluded.state, '
      'room_id=excluded.room_id, x=excluded.x, z=excluded.z, yaw=excluded.yaw, '
      'safe_room_id=excluded.safe_room_id, safe_x=excluded.safe_x, '
      'safe_z=excluded.safe_z, safe_yaw=excluded.safe_yaw, '
      'updated_at=excluded.updated_at',
      _objectArgs(row),
    );
  }

  @override
  Future<InteractClaim?> readClaim(String claimId) async {
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases WHERE lease_id = ? AND released_at IS NULL',
      [claimId],
    );
    if (rows.isEmpty) return null;
    return SqliteInteractStore._parseClaim(rows.single);
  }

  @override
  Future<InteractClaim?> readActiveClaim(
    String spaceId,
    String resourceId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases '
      'WHERE space_id = ? AND object_id = ? AND released_at IS NULL LIMIT 1',
      [spaceId, resourceId],
    );
    if (rows.isEmpty) return null;
    return SqliteInteractStore._parseClaim(rows.single);
  }

  @override
  Future<List<InteractClaim>> readActiveClaimsForObject(
    String spaceId,
    String objectId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases '
      "WHERE space_id = ? AND object_id = ? AND released_at IS NULL "
      'ORDER BY lease_id',
      [spaceId, objectId],
    );
    return SqliteInteractStore._claimsFromRows(rows);
  }

  @override
  Future<List<InteractClaim>> readActiveClaims(String spaceId) async {
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases '
      'WHERE space_id = ? AND released_at IS NULL ORDER BY lease_id',
      [spaceId],
    );
    return SqliteInteractStore._claimsFromRows(rows);
  }

  @override
  Future<List<InteractClaim>> readActiveClaimsByHolder(
    String spaceId,
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  }) async {
    final where = <String>[
      'space_id = ?',
      'resident_id = ?',
      'released_at IS NULL',
    ];
    final args = <Object?>[spaceId, holderId];
    if (!anyDevice && deviceId != null) {
      where.add('device_id = ?');
      args.add(deviceId);
    } else if (!anyDevice) {
      where.add('device_id IS NULL');
    }
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases WHERE ${where.join(' AND ')} '
      'ORDER BY lease_id',
      args,
    );
    return SqliteInteractStore._claimsFromRows(rows);
  }

  @override
  Future<List<InteractClaim>> readActiveClaimsOfSpaceByHolder(
    String holderId, {
    String? deviceId,
    bool anyDevice = false,
  }) async {
    final where = <String>['resident_id = ?', 'released_at IS NULL'];
    final args = <Object?>[holderId];
    if (!anyDevice && deviceId != null) {
      where.add('device_id = ?');
      args.add(deviceId);
    } else if (!anyDevice) {
      where.add('device_id IS NULL');
    }
    final rows = await tx.query(
      'SELECT * FROM world_interaction_leases WHERE ${where.join(' AND ')} '
      'ORDER BY lease_id',
      args,
    );
    return SqliteInteractStore._claimsFromRows(rows);
  }

  @override
  Future<bool> insertClaim(InteractClaim claim) async {
    final updated = await tx.execute(
      'INSERT INTO world_interaction_leases('
      'lease_id, space_id, resource_kind, object_id, slot_id, holder_kind, '
      'resident_id, device_id, action_id, host_epoch, control_gen, acquired_at, '
      'expires_ms, released_at, release_reason'
      ') VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO NOTHING',
      [
        claim.claimId,
        claim.spaceId,
        claim.resourceKind,
        claim.resourceId,
        claim.slotId,
        claim.holderKind,
        claim.holderId,
        claim.deviceId,
        claim.actionId,
        claim.hostEpoch,
        claim.controlGen,
        _iso(claim.acquiredAt),
        claim.leaseExpiresAt?.millisecondsSinceEpoch,
        claim.releasedAt == null ? null : _iso(claim.releasedAt!),
        claim.releaseReason,
      ],
    );
    return updated > 0;
  }

  @override
  Future<void> updateClaim(InteractClaim claim) async {
    await tx.execute(
      'UPDATE world_interaction_leases SET device_id=?, action_id=?, '
      'host_epoch=?, control_gen=?, expires_ms=?, released_at=?, '
      'release_reason=? WHERE lease_id=?',
      [
        claim.deviceId,
        claim.actionId,
        claim.hostEpoch,
        claim.controlGen,
        claim.leaseExpiresAt?.millisecondsSinceEpoch,
        claim.releasedAt == null ? null : _iso(claim.releasedAt!),
        claim.releaseReason,
        claim.claimId,
      ],
    );
  }

  @override
  Future<InteractReceipt?> readReceipt(
    String accountId,
    String deviceId,
    String commandId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM world_command_receipts '
      'WHERE account_id = ? AND device_id = ? AND command_id = ?',
      [accountId, deviceId, commandId],
    );
    if (rows.isEmpty) return null;
    return SqliteInteractStore._parseReceipt(rows.single);
  }

  @override
  Future<void> writeReceipt(InteractReceipt receipt) async {
    await tx.execute(
      'INSERT INTO world_command_receipts('
      'account_id, device_id, command_id, request_hash, result_json, '
      'created_at, expires_at'
      ') VALUES(?,?,?,?,?,?,?) '
      'ON CONFLICT(account_id, device_id, command_id) DO UPDATE SET '
      'request_hash=excluded.request_hash, result_json=excluded.result_json, '
      'created_at=excluded.created_at, expires_at=excluded.expires_at',
      [
        receipt.accountId,
        receipt.deviceId,
        receipt.commandId,
        receipt.requestHash,
        receipt.resultJson,
        _iso(receipt.createdAt),
        _iso(receipt.expiresAt),
      ],
    );
  }

  @override
  Future<void> deleteReceipt(
    String accountId,
    String deviceId,
    String commandId,
  ) async {
    await tx.execute(
      'DELETE FROM world_command_receipts '
      'WHERE account_id = ? AND device_id = ? AND command_id = ?',
      [accountId, deviceId, commandId],
    );
  }

  @override
  Future<void> deleteReceiptsForAccount(String accountId) async {
    await tx.execute(
      'DELETE FROM world_command_receipts WHERE account_id = ?',
      [accountId],
    );
  }
}
