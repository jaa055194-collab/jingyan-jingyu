/// R3/W5 启动恢复（安全点）+ 恢复快照读取。
///
/// 在 `WorldModule.start()` 的 `loadPersisted` 之后、`setOnline`/定时器之前执行。
/// 契约 §0 决策 7：
/// * 对存在活动状态（presence/claims/objects/visits/journeys）的空间
///   `recovery_generation += 1`、`recovered_at = now`、主人连接清零离线；
/// * active claims 全部释放（`host_restart`）；
/// * held 物件回 `safe` 位（无安全位回 manifest 默认位）；occupied 座位回
///   available；灯保留 on/off；仅真实变化的对象 revision +1；
/// * active visits：有效（未过期、未拉黑、接待允许/主人在场或 AI 接待）则保留并
///   让访客落到主人家的「最后合法点」（不合法则主人家安全点）；
///   否则 `timed_out` + `ended_reason='host_restart'`，访客回自家安全点；
/// * active journeys：`active=0`、`recovery_state='recovered_host_restart'`，
///   居民尽量落回「最后合法点」，否则回自家安全点；
/// * 所有 presence 统一落到合法位置：自家为 manifest-backed 布局（含 400㎡ 默认
///   布局）→ 入口锚点 `foyer (11.9, -7)`（location=indoor, cellId=foyer）；
///   已保存 legacy 布局 → 兜底 `(0,0,0.5)`（location/cellId 清空）；
/// * 清空 `world_command_receipts`（重启后不把旧回执当成功）；
/// * 写审计事件（`recovery.safe_point` / `visit.recovered` / `journey.recovered`
///   / 结束拜访的 `visit.ended`）。
///
/// SQLite 路径在单事务内用 `Tx` 直接 SQL 完成（事务内不调用 PresenceService /
/// 外层 Database）；纯内存装配（无 database）为 no-op。
library;

import 'dart:convert';
import 'dart:math' as math;

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/world_action_events.dart';
import '../storage/database.dart';
import 'database_visit_access_policy.dart';
import 'interact_actions.dart';
import 'interact_landing.dart';
import 'interactable_catalog.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';
import 'presence.dart';
import 'runtime_store.dart';

/// 一次启动恢复的结果（诊断/测试）。
class RecoveryOutcome {
  const RecoveryOutcome({
    required this.ran,
    required this.recoveredAt,
    required this.generations,
    required this.endedVisitIds,
    required this.keptVisitIds,
    required this.journeyIds,
    required this.movedResidents,
  });

  const RecoveryOutcome.none()
    : ran = false,
      recoveredAt = null,
      generations = const <String, int>{},
      endedVisitIds = const <String>[],
      keptVisitIds = const <String>[],
      journeyIds = const <String>[],
      movedResidents = 0;

  final bool ran;
  final DateTime? recoveredAt;
  final Map<String, int> generations;
  final List<String> endedVisitIds;
  final List<String> keptVisitIds;
  final List<String> journeyIds;
  final int movedResidents;
}

class _PresenceRow {
  _PresenceRow({
    required this.residentId,
    required this.spaceId,
    required this.homeSpaceId,
    required this.x,
    required this.y,
    required this.z,
    required this.location,
    required this.cellId,
    required this.yaw,
  });

  final String residentId;
  final String spaceId;
  final String homeSpaceId;
  final double x;
  final double y;
  final double z;
  final String? location;
  final String? cellId;
  final double? yaw;
}

class _ObjState {
  _ObjState({
    required this.raw,
    required this.object,
    required this.roomId,
    required this.x,
    required this.z,
    required this.yaw,
    required this.state,
    required this.revision,
    required this.safeRoomId,
    required this.safeX,
    required this.safeZ,
    required this.safeYaw,
  });

  final Map<String, Object?> raw;
  final InteractableObject object;
  final String roomId;
  final double x;
  final double z;
  final double yaw;
  final String state;
  final int revision;
  final String? safeRoomId;
  final double? safeX;
  final double? safeZ;
  final double? safeYaw;
}

class WorldRecoveryService {
  WorldRecoveryService({
    required this.database,
    required this.presence,
    required this.runtime,
    required this.clock,
    VisitAccessPolicy? policy,
    InteriorManifest? manifest,
    this.worldActionRecoveryRecorder,
  }) : policy = policy,
       manifest = manifest ?? InteriorManifest.canonical {
    catalog = InteractableCatalog(manifest: this.manifest);
    landing = InteractLanding(manifest: this.manifest);
  }

  final Database? database;
  final PresenceService presence;
  final SpaceRuntimeStore runtime;
  final Clock clock;

  /// 注入的访问策略（模块共享；null 时回退 DB 策略）。
  final VisitAccessPolicy? policy;
  final InteriorManifest manifest;
  final WorldActionRecoveryHook? worldActionRecoveryRecorder;
  late final InteractableCatalog catalog;
  late final InteractLanding landing;

  /// 最近一次本进程启动恢复的结果（`GET /recovery` 的 `restarted` 参考）。
  RecoveryOutcome? lastOutcome;

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  static DateTime? _utcTime(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;

  static double? _double(Object? raw) =>
      raw is num && raw.isFinite ? raw.toDouble() : null;

  static String? _string(Object? raw) =>
      raw is String && raw.isNotEmpty ? raw : null;

  // ---------------------------------------------------------------------------
  // 启动恢复
  // ---------------------------------------------------------------------------

  Future<RecoveryOutcome> recoverOnStart() async {
    final db = database;
    if (db == null) {
      lastOutcome = const RecoveryOutcome.none();
      return lastOutcome!;
    }
    final now = clock.now().toUtc();
    final nowIso = _iso(now);

    // ---- 事务外只读：presence / 活动拜访 / 活动行程 / 对象 / 布局 / 邀请 ------
    final presenceRows = <_PresenceRow>[];
    for (final row in await db.query(
      'SELECT * FROM world_presence ORDER BY resident_id',
    )) {
      final residentId = row['resident_id'];
      final spaceId = row['space_id'];
      final homeSpaceId = row['home_space_id'];
      final x = _double(row['x']);
      final y = _double(row['y']);
      final z = _double(row['z']);
      if (residentId is! String ||
          spaceId is! String ||
          homeSpaceId is! String ||
          x == null ||
          y == null ||
          z == null) {
        continue;
      }
      presenceRows.add(
        _PresenceRow(
          residentId: residentId,
          spaceId: spaceId,
          homeSpaceId: homeSpaceId,
          x: x,
          y: y,
          z: z,
          location: _string(row['location']),
          cellId: _string(row['cell_id']),
          yaw: _double(row['yaw']),
        ),
      );
    }
    final homeOf = <String, String>{
      for (final row in presenceRows) row.residentId: row.homeSpaceId,
    };
    final activeVisitRows = await db.query(
      "SELECT * FROM world_visits WHERE status = 'active' ORDER BY started_at",
    );
    final activeJourneyRows = await db.query(
      'SELECT * FROM world_journeys WHERE active = 1 ORDER BY created_at',
    );
    final objectRows = await db.query('SELECT * FROM world_object_state');
    final layoutRows = await db.query(
      'SELECT space_id, layout_format, manifest_version, manifest_sha256 '
      'FROM world_space_layouts',
    );
    final layoutBySpace = <String, Map<String, Object?>>{
      for (final row in layoutRows)
        if (row['space_id'] is String) row['space_id']! as String: row,
    };
    var claimSpaces = <String>{};
    for (final row in await db.query(
      'SELECT DISTINCT space_id FROM world_interaction_leases WHERE released_at IS NULL',
    )) {
      if (row['space_id'] is String) claimSpaces.add(row['space_id']! as String);
    }

    bool usesManifestLayout(String spaceId) {
      final row = layoutBySpace[spaceId];
      if (row == null) return true; // 无保存行 = 400㎡ canonical 默认布局
      return SpaceLayoutFormat.tryParse(row['layout_format']) ==
              SpaceLayoutFormat.manifest &&
          row['manifest_version'] == manifest.version &&
          row['manifest_sha256'] == manifest.sha256Hex;
    }

    // GPT 意见 A5：自宅安全点首选 foyer 房间锚点 (10.5, -6.0)（距入户门线 2m，
    // 不在 0.75m 门洞占用区内）；entry 锚点 (11.9,-7) 落在延迟关门区内，不用。
    final foyerAnchor =
        manifest.anchors.rooms['foyer'] ?? manifest.entryAnchor;
    final safeX = foyerAnchor.x;
    final safeZ = foyerAnchor.z;
    final safeRoom = manifest.rooms.containsKey('foyer')
        ? 'foyer'
        : manifest.anchors.entryRoomId;

    // 对象当前/恢复后的姿态（held 物件按安全位/默认位参与合法性检查）。
    final objectStates = <_ObjState>[];
    for (final row in objectRows) {
      final objectId = row['object_id'];
      final spaceId = row['space_id'];
      final revision = row['revision'];
      final state = row['state'];
      final roomId = row['room_id'];
      if (objectId is! String ||
          spaceId is! String ||
          revision is! int ||
          state is! String ||
          roomId is! String) {
        continue;
      }
      final object = catalog.lookup(objectId);
      if (object == null) continue;
      final rawX = _double(row['x']);
      final rawZ = _double(row['z']);
      final safeXRow = _double(row['safe_x']);
      final safeZRow = _double(row['safe_z']);
      final safeRoomRow = _string(row['safe_room_id']);
      final held = state == WorldObjectState.held;
      objectStates.add(
        _ObjState(
          raw: row,
          object: object,
          roomId: held ? (safeRoomRow ?? object.roomId) : roomId,
          x: held ? (safeXRow ?? object.x) : (rawX ?? object.x),
          z: held ? (safeZRow ?? object.z) : (rawZ ?? object.z),
          yaw: held
              ? (_double(row['safe_yaw']) ?? 0)
              : (_double(row['yaw']) ?? 0),
          state: held
              ? (object.isSeat
                    ? WorldObjectState.available
                    : WorldObjectState.placed)
              : state,
          revision: revision,
          safeRoomId: safeRoomRow,
          safeX: safeXRow,
          safeZ: safeZRow,
          safeYaw: _double(row['safe_yaw']),
        ),
      );
    }
    final dynamicPoses = <InteractPose>[
      for (final object in catalog.objects)
        if (!object.isLight)
          () {
            _ObjState? existing;
            for (final state in objectStates) {
              if (state.object.objectId == object.objectId) {
                existing = state;
                break;
              }
            }
            final roomId = existing?.roomId ?? object.roomId;
            final x = existing?.x ?? object.x;
            final z = existing?.z ?? object.z;
            final poseState =
                existing?.state ??
                (object.isSeat
                    ? WorldObjectState.available
                    : WorldObjectState.placed);
            return InteractPose(
              objectId: object.objectId,
              kind: object.kind,
              roomId: roomId,
              state: poseState,
              x: x,
              z: z,
              yaw: existing?.yaw ?? 0,
              halfW: object.halfW,
              halfD: object.halfD,
              isMovable: object.isMovable,
              isSeat: object.isSeat,
            );
          }(),
    ];

    bool legalInSpace(String spaceId, double x, double z) {
      if (!usesManifestLayout(spaceId)) return false;
      final room = manifest.roomContaining(x, z);
      if (room == null) return false;
      return landing.isLegalPoint(
        roomId: room.id,
        x: x,
        z: z,
        dynamicPoses: dynamicPoses,
      );
    }

    // 落位前仍校验占用与动线（GPT A5）：foyer 锚点被动态物件/家具挡住时在 foyer
    // 房间内按确定性环搜索合法站位；全部不可用回退锚点本身（不越出房间）。
    ({double x, double z}) pickSafePoint(String spaceId) {
      final room = manifest.rooms[safeRoom];
      if (room == null) return (x: safeX, z: safeZ);
      bool ok(double x, double z) =>
          room.contains(x, z) &&
          landing.isLegalPoint(
            roomId: safeRoom,
            x: x,
            z: z,
            dynamicPoses: dynamicPoses,
          );
      if (ok(safeX, safeZ)) return (x: safeX, z: safeZ);
      for (final radius in <double>[0.4, 0.8, 1.2, 1.6]) {
        for (var i = 0; i < 16; i++) {
          final angle = i * math.pi / 8;
          final x = safeX + radius * math.cos(angle);
          final z = safeZ + radius * math.sin(angle);
          if (ok(x, z)) return (x: x, z: z);
        }
      }
      return (x: safeX, z: safeZ);
    }

    // ---- 活动拜访有效性（策略在事务外查询）-----------------------------------
    final policy =
        this.policy ?? DatabaseVisitAccessPolicy(database: db, clock: clock);
    final keptVisits = <Map<String, Object?>>[];
    final endedVisits = <Map<String, Object?>>[];
    for (final row in activeVisitRows) {
      final visitId = row['visit_id'];
      final visitorId = row['visitor_id'];
      final hostOwnerId = row['host_owner_id'];
      if (visitId is! String || visitorId is! String || hostOwnerId is! String) {
        continue;
      }
      final expiresAt = _utcTime(row['expires_at']);
      final expired = expiresAt != null && !expiresAt.isAfter(now);
      var blocked = false;
      var receptionAllowed = true;
      try {
        blocked = await policy.isBlocked(visitorId, hostOwnerId);
        if (!blocked) {
          final present = await policy.isHostPresent(hostOwnerId);
          if (!present) {
            receptionAllowed = await policy.aiReceivesWhileAbsent(hostOwnerId);
          }
        }
      } catch (_) {
        blocked = true;
      }
      if (!expired && !blocked && receptionAllowed) {
        keptVisits.add(row);
      } else {
        endedVisits.add(row);
      }
    }
    final keptVisitByVisitor = <String, Map<String, Object?>>{
      for (final row in keptVisits) row['visitor_id']! as String: row,
    };

    // ---- 活动行程：检查邀请（未消费/未撤销/未过期）与拉黑/接待 ----------------
    final journeyIds = <String>[];
    final journeyResidentIds = <String>{};
    for (final row in activeJourneyRows) {
      final journeyId = row['journey_id'];
      final residentId = row['resident_id'];
      final hostOwnerId = row['host_owner_id'];
      final kind = row['kind'];
      if (journeyId is String) journeyIds.add(journeyId);
      if (residentId is! String || hostOwnerId is! String || kind is! String) {
        continue;
      }
      journeyResidentIds.add(residentId);
    }

    // ---- 逐居民决定恢复后的 presence 位置 -------------------------------------
    final presencePlans = <Map<String, Object?>>[];
    final candidateSpaces = <String>{};
    for (final row in presenceRows) {
      final residentId = row.residentId;
      final homeSpace = row.homeSpaceId;
      final keptVisit = keptVisitByVisitor[residentId];
      String newSpace;
      double x;
      double y;
      double z;
      String? location;
      String? cellId;
      double? yaw;
      String? keptVisitId;
      if (keptVisit != null) {
        final hostOwnerId = keptVisit['host_owner_id'] as String;
        final hostSpace = homeOf[hostOwnerId] ?? hostOwnerId;
        newSpace = hostSpace;
        keptVisitId = keptVisit['visit_id'] as String?;
        final hostManifest = usesManifestLayout(hostSpace);
        final here = row.spaceId == hostSpace;
        if (here && hostManifest && legalInSpace(hostSpace, row.x, row.z)) {
          final room = manifest.roomContaining(row.x, row.z);
          x = row.x;
          y = row.y;
          z = row.z;
          location = VisitLocation.indoor.wire;
          cellId = room?.id;
        } else if (hostManifest) {
          final safePoint = pickSafePoint(hostSpace);
          x = safePoint.x;
          y = 0;
          z = safePoint.z;
          location = VisitLocation.indoor.wire;
          cellId = safeRoom;
        } else {
          x = 0;
          y = 0;
          z = 0.5;
          location = VisitLocation.indoor.wire;
          cellId = null;
        }
        yaw = null;
      } else {
        final hasActiveJourney = journeyResidentIds.contains(residentId);
        if (hasActiveJourney &&
            row.spaceId == homeSpace &&
            usesManifestLayout(homeSpace) &&
            legalInSpace(homeSpace, row.x, row.z)) {
          // 行程恢复到最后合法点（不续走）。
          newSpace = homeSpace;
          x = row.x;
          y = row.y;
          z = row.z;
          final room = manifest.roomContaining(row.x, row.z);
          if (row.location == VisitLocation.indoor.wire) {
            location = VisitLocation.indoor.wire;
            cellId = room?.id ?? row.cellId;
          } else {
            location = row.location;
            cellId = row.cellId;
          }
          yaw = row.yaw;
        } else {
          // 统一回自家安全点：manifest-backed → foyer 入口锚点；legacy → 兜底。
          newSpace = homeSpace;
          if (usesManifestLayout(homeSpace)) {
            final safePoint = pickSafePoint(homeSpace);
            x = safePoint.x;
            y = 0;
            z = safePoint.z;
            location = VisitLocation.indoor.wire;
            cellId = safeRoom;
          } else {
            x = 0;
            y = 0;
            z = 0.5;
            location = null;
            cellId = null;
          }
          yaw = null;
        }
      }
      presencePlans.add(<String, Object?>{
        'residentId': residentId,
        'oldSpace': row.spaceId,
        'homeSpace': homeSpace,
        'spaceId': newSpace,
        'x': x,
        'y': y,
        'z': z,
        'location': location,
        'cellId': cellId,
        'yaw': yaw,
        'keptVisitId': keptVisitId,
        'hadActiveJourney': journeyResidentIds.contains(residentId),
      });
      candidateSpaces.add(newSpace);
      candidateSpaces.add(homeSpace);
      if (row.spaceId != 'street') candidateSpaces.add(row.spaceId);
    }
    // 活动拜访的主人空间、行程空间、claim/对象空间也计入恢复代次。
    for (final row in activeVisitRows) {
      final hostOwnerId = row['host_owner_id'];
      if (hostOwnerId is String) {
        candidateSpaces.add(homeOf[hostOwnerId] ?? hostOwnerId);
      }
    }
    for (final row in activeJourneyRows) {
      final home = row['home_space_id'];
      if (home is String) candidateSpaces.add(home);
    }
    candidateSpaces.addAll(claimSpaces);
    for (final state in objectStates) {
      final spaceId = state.raw['space_id'];
      if (spaceId is String) candidateSpaces.add(spaceId);
    }
    candidateSpaces.remove('street');
    candidateSpaces.removeWhere((space) => space.isEmpty);
    final hadAnyState =
        presenceRows.isNotEmpty ||
        activeVisitRows.isNotEmpty ||
        activeJourneyRows.isNotEmpty ||
        objectRows.isNotEmpty ||
        claimSpaces.isNotEmpty ||
        activeJourneyRows.isNotEmpty;
    if (!hadAnyState &&
        candidateSpaces.isEmpty &&
        worldActionRecoveryRecorder == null) {
      lastOutcome = const RecoveryOutcome.none();
      return lastOutcome!;
    }

    // ---- 单事务落库 -----------------------------------------------------------
    final generations = <String, int>{};
    final result = await db.transaction((tx) async {
      // 1) 对象恢复：held → safe 位；occupied 座位 → available；灯保留。
      for (final state in objectStates) {
        final object = state.object;
        if (object.isLight) continue;
        if (state.state == WorldObjectState.occupied &&
            object.isSeat) {
          final nextRevision = state.revision + 1;
          await tx.execute(
            'UPDATE world_object_state SET state=?, revision=?, updated_at=? '
            'WHERE space_id=? AND object_id=?',
            [
              WorldObjectState.available,
              nextRevision,
              nowIso,
              state.raw['space_id'],
              state.raw['object_id'],
            ],
          );
        } else if (state.raw['state'] == WorldObjectState.held) {
          final nextRevision = state.revision + 1;
          await tx.execute(
            'UPDATE world_object_state SET state=?, revision=?, room_id=?, '
            'x=?, z=?, yaw=?, safe_room_id=?, safe_x=?, safe_z=?, safe_yaw=?, '
            'updated_at=? WHERE space_id=? AND object_id=?',
            [
              state.state,
              nextRevision,
              state.roomId,
              object.isMovable ? state.x : state.raw['x'],
              object.isMovable ? state.z : state.raw['z'],
              object.isMovable ? state.yaw : state.raw['yaw'],
              state.roomId,
              state.x,
              state.z,
              state.yaw,
              nowIso,
              state.raw['space_id'],
              state.raw['object_id'],
            ],
          );
        }
      }
      // 2) claims 全释放（host_restart）。
      await tx.execute(
        'UPDATE world_interaction_leases SET released_at=?, release_reason=? '
        'WHERE released_at IS NULL',
        [nowIso, 'host_restart'],
      );
      // 3) 行程：active=0 + recovery_state（不续走）。
      await tx.execute(
        'UPDATE world_journeys SET active=0, recovery_state=?, ended_at=?, '
        'updated_at=? WHERE active=1',
        ['recovered_host_restart', nowIso, nowIso],
      );
      // 4) 拜访：无效/过期 → timed_out + host_restart；保留的刷新 last_seen。
      for (final row in endedVisits) {
        await tx.execute(
          'UPDATE world_visits SET status=?, ended_at=?, ended_reason=?, '
          'last_seen_at=? WHERE visit_id=?',
          ['timed_out', nowIso, 'host_restart', nowIso, row['visit_id']],
        );
      }
      for (final row in keptVisits) {
        await tx.execute(
          'UPDATE world_visits SET last_seen_at=? WHERE visit_id=?',
          [nowIso, row['visit_id']],
        );
      }
      // 5) 命令回执清空（旧结果不可在重启后重放）。
      await tx.execute('DELETE FROM world_command_receipts');
      // PR-2C-2：W4 纯内存动作及 W3/W5 在途证据统一核对为 unknown；
      // 已 failed/completed 的操作由 recorder 跳过，绝不倒退。
      await worldActionRecoveryRecorder?.call(
        WorldActionEventTxAdapter(tx),
        now,
      );
      // 6) presence 统一落安全点/最后合法点。
      for (final plan in presencePlans) {
        await tx.execute(
          'UPDATE world_presence SET space_id=?, x=?, y=?, z=?, motion=?, '
          'location=?, cell_id=?, yaw=?, updated_at=? WHERE resident_id=?',
          [
            plan['spaceId'],
            plan['x'],
            plan['y'],
            plan['z'],
            PresenceMotion.idle.wire,
            plan['location'],
            plan['cellId'],
            plan['yaw'],
            nowIso,
            plan['residentId'],
          ],
        );
      }
      // 7) runtime：每空间代次 +1、recovered_at=now、连接清零离线。
      for (final space in candidateSpaces) {
        await tx.execute(
          'INSERT INTO world_space_runtime('
          'space_id, recovery_generation, recovered_at, owner_online, '
          'owner_connections, owner_last_seen_at'
          ') VALUES(?,1,?,0,0,NULL) '
          'ON CONFLICT(space_id) DO UPDATE SET '
          'recovery_generation = world_space_runtime.recovery_generation + 1, '
          'recovered_at = excluded.recovered_at, owner_online = 0, '
          'owner_connections = 0, owner_last_seen_at = NULL',
          [space, nowIso],
        );
        final rows = await tx.query(
          'SELECT recovery_generation FROM world_space_runtime WHERE space_id = ?',
          [space],
        );
        if (rows.isNotEmpty) {
          generations[space] = rows.single['recovery_generation'] as int? ?? 1;
        }
      }
      // 8) 审计事件（固定字段，无自由文本）。
      Future<void> audit(
        String action,
        String? visitorId,
        String? hostOwnerId,
        String? visitId,
        Map<String, Object?> details,
      ) async {
        await tx.execute(
          'INSERT INTO world_presence_events('
          'action, visitor_id, host_owner_id, visit_id, at, details'
          ') VALUES(?,?,?,?,?,?)',
          [
            action,
            visitorId,
            hostOwnerId,
            visitId,
            nowIso,
            jsonEncode(details),
          ],
        );
      }

      for (final plan in presencePlans) {
        await audit(
          PresenceEventAction.recoverySafePoint,
          plan['residentId'] as String?,
          plan['spaceId'] as String?,
          plan['keptVisitId'] as String?,
          <String, Object?>{
            'spaceId': plan['spaceId'],
            'x': plan['x'],
            'y': plan['y'],
            'z': plan['z'],
            if (plan['location'] != null) 'location': plan['location'],
            if (plan['cellId'] != null) 'cellId': plan['cellId'],
            'reason': 'host_restart',
          },
        );
      }
      for (final row in keptVisits) {
        await audit(
          PresenceEventAction.visitRecovered,
          row['visitor_id'] as String?,
          row['host_owner_id'] as String?,
          row['visit_id'] as String?,
          <String, Object?>{
            'visitId': row['visit_id'],
            'location': row['location'],
          },
        );
      }
      for (final row in endedVisits) {
        await audit(
          PresenceEventAction.visitEnded,
          row['visitor_id'] as String?,
          row['host_owner_id'] as String?,
          row['visit_id'] as String?,
          <String, Object?>{
            'visitId': row['visit_id'],
            'reason': 'host_restart',
          },
        );
      }
      for (final row in activeJourneyRows) {
        await audit(
          PresenceEventAction.journeyRecovered,
          row['resident_id'] as String?,
          row['host_owner_id'] as String?,
          null,
          <String, Object?>{
            'journeyId': row['journey_id'],
            'status': row['status'],
            'kind': row['kind'],
            'destinationRoomId': row['destination_room_id'],
            'reason': 'host_restart',
          },
        );
      }
      return true;
    });
    if (!result) {
      lastOutcome = const RecoveryOutcome.none();
      return lastOutcome!;
    }
    final endedIds = <String>[
      for (final row in endedVisits)
        if (row['visit_id'] is String) row['visit_id']! as String,
    ];
    final keptIds = <String>[
      for (final row in keptVisits)
        if (row['visit_id'] is String) row['visit_id']! as String,
    ];
    lastOutcome = RecoveryOutcome(
      ran: true,
      recoveredAt: now,
      generations: Map<String, int>.unmodifiable(generations),
      endedVisitIds: List<String>.unmodifiable(endedIds),
      keptVisitIds: List<String>.unmodifiable(keptIds),
      journeyIds: List<String>.unmodifiable(journeyIds),
      movedResidents: presencePlans.length,
    );
    return lastOutcome!;
  }

  // ---------------------------------------------------------------------------
  // 恢复快照（GET /world/spaces/{spaceId}/recovery；只返回调用者本人信息）
  // ---------------------------------------------------------------------------

  Future<Map<String, Object?>?> readRecovery({
    required String spaceId,
    required String viewerId,
    required int layoutVersion,
    required String epoch,
  }) async {
    final recordResult = await presence.record(viewerId);
    if (recordResult.isErr) return null;
    final record = recordResult.value;
    final runtimeRow = await runtime.read(spaceId);
    final generation = runtimeRow?.generation ?? 0;
    final recoveredAt = runtimeRow?.recoveredAt;
    final restarted =
        generation > 0 &&
        recoveredAt != null &&
        (lastOutcome?.ran ?? true);
    final endedVisitIds = <String>[];
    final journeys = <Map<String, Object?>>[];
    final db = database;
    if (db != null) {
      try {
        final endedRows = await db.query(
          'SELECT v.visit_id FROM world_visits v '
          'LEFT JOIN world_presence hp ON hp.resident_id = v.host_owner_id '
          "WHERE v.ended_reason = 'host_restart' "
          'AND v.ended_at = COALESCE('
          '  (SELECT recovered_at FROM world_space_runtime WHERE space_id = ?), '
          '  v.ended_at) '
          'AND (v.visitor_id = ? OR v.host_owner_id = ?) '
          'AND COALESCE(hp.home_space_id, v.host_owner_id) = ? '
          'ORDER BY v.visit_id LIMIT 32',
          [spaceId, viewerId, viewerId, spaceId],
        );
        for (final row in endedRows) {
          final id = row['visit_id'];
          if (id is String) endedVisitIds.add(id);
        }
        final journeyRows = await db.query(
          'SELECT journey_id, status, destination_room_id FROM world_journeys '
          "WHERE resident_id = ? AND recovery_state = 'recovered_host_restart' "
          'AND updated_at = COALESCE('
          '  (SELECT recovered_at FROM world_space_runtime WHERE space_id = ?), '
          '  updated_at) '
          'AND (home_space_id = ? OR host_owner_id = ? OR host_owner_id IN ('
          '  SELECT resident_id FROM world_presence WHERE home_space_id = ?)) '
          'ORDER BY updated_at DESC, journey_id LIMIT 16',
          [viewerId, spaceId, spaceId, spaceId, spaceId],
        );
        for (final row in journeyRows) {
          final id = row['journey_id'];
          if (id is! String) continue;
          journeys.add(<String, Object?>{
            'journeyId': id,
            'status': row['status'],
            if (row['destination_room_id'] != null)
              'destinationRoomId': row['destination_room_id'],
          });
        }
      } catch (_) {
        // 读取失败按空列表返回（不伪造数据）。
      }
    }
    final roomFromCell = record.cellId == null
        ? null
        : manifest.rooms[record.cellId];
    final room = (roomFromCell != null &&
            roomFromCell.contains(record.position.x, record.position.z))
        ? roomFromCell
        : manifest.roomContaining(record.position.x, record.position.z);
    return <String, Object?>{
      'spaceId': spaceId,
      'epoch': epoch,
      'generation': generation,
      'recoveredAt': recoveredAt?.toUtc().toIso8601String(),
      'restarted': restarted,
      'self': <String, Object?>{
        'residentId': record.residentId,
        'spaceId': record.spaceId,
        'x': record.position.x,
        'y': record.position.y,
        'z': record.position.z,
        if (room != null) 'roomId': room.id,
        if (record.cellId != null) 'cellId': record.cellId,
        if (record.location != null) 'location': record.location!.wire,
        'motion': record.motion.wire,
      },
      'endedVisitIds': endedVisitIds,
      'journeys': journeys,
      'layoutVersion': layoutVersion,
    };
  }
}
