/// R3/W5 交互物状态机权威：固定动作（灯/坐/起/拿/放）+ 独占 claim + 命令幂等。
///
/// 设计要点（契约 §0/§4）：
/// * **单一写入口**：只有本服务写 `world_object_state` /
///   `world_interaction_leases` / `world_command_receipts`；所有命令经服务内
///   async 串行队列（与 `DoorControlService` 同模式）并在同一 DB 事务内完成
///   「回执查重 → 占用/落点/版本校验 → claim/对象/回执写入」；SQLite 的
///   active claim 唯一局部索引作为抢座/抢物最终兜底。
/// * **事务边界**：认证/权限、actor presence、布局版本在事务外预检；事务内
///   不调用 `PresenceService`/外层 `Database`；落座/起身的 presence 写在提交后
///   执行，失败时用补偿事务回滚状态并删除回执。
/// * **不信任客户端落点**：`seat.sit`/`seat.stand` 由宿主按 manifest 几何推导
///   坐点/站点；`item.place` 的 `target` 经 `InteractLanding` 复验（稳定原因码）。
/// * **租约**：人类 claim 6s，客户端约每 2s `heartbeat` 续租；当前连接代次的
///   显式断线立即释放该账号+设备 claim；新 controlGen 连接先撤旧代次租约，旧代次
///   迟到的 close/release 不影响任何行；tick（250ms）清扫过期 claim 并恢复对象；
///   AI claim 无租约（显式释放/拜访结束/重启恢复释放）。
/// * **幂等**：`(accountId, deviceId, commandId)` 持久回执；重放返回首次结果 +
///   `duplicate:true`；同 id 异 body → 409 `command_reused`；回执 TTL 10 分钟由
///   tick 清理，启动恢复清空。
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/world_action_events.dart';
import 'default_layout.dart';
import 'interact_actions.dart';
import 'interact_landing.dart';
import 'interact_store.dart';
import 'interactable_catalog.dart';
import 'interior_manifest.dart';
import 'layout_store.dart';
import 'presence.dart';

/// 交互动作发起者：人类账号（带设备）或 AI 账号（无设备）。
class InteractActor {
  const InteractActor({required this.kind, required this.id, this.deviceId});

  /// `account`（人类）或 `ai`。
  final String kind;
  final String id;
  final String? deviceId;

  bool get isAi => kind == 'ai';

  /// 回执/claim 的设备键（AI 无设备用空串；SQLite device_id 可空）。
  String get deviceKey => deviceId ?? '';
}

/// 客户端提交的落点（仅 `item.place` 接受；必须经宿主复验）。
class InteractTarget {
  const InteractTarget({required this.x, required this.z, this.yaw});

  final double x;
  final double z;
  final double? yaw;
}

/// 交互命令/心跳结果（路由直接映射为 HTTP 状态 + JSON）。
class InteractCommandOutcome {
  const InteractCommandOutcome(this.status, this.json);

  final int status;
  final Map<String, Object?> json;

  bool get isOk => status == 200;
}

/// 对象事件回调（`WorldModule` 接到 `WorldSyncService` 发 `world.event`）。
typedef InteractEventSink =
    void Function({
      required String spaceId,
      required String kind,
      required String objectId,
      required int objectRevision,
      String? claimId,
      String? reason,
    });

class _CmdError implements Exception {
  _CmdError(this.outcome);
  final InteractCommandOutcome outcome;
}

class _PresencePlan {
  const _PresencePlan({
    required this.x,
    required this.y,
    required this.z,
    required this.motion,
    required this.roomId,
    this.yaw,
  });

  final double x;
  final double y;
  final double z;
  final PresenceMotion motion;
  final String roomId;
  final double? yaw;
}

class _CommandCommit {
  _CommandCommit({
    required this.spaceId,
    required this.actor,
    required this.commandId,
    required this.action,
    required this.requestHash,
    required this.result,
    required this.objectId,
    required this.objectRevision,
    required this.state,
    required this.eventKind,
    required this.eventReason,
    this.presence,
    this.previousObject,
    this.insertedClaim,
    this.releasedClaim,
  });

  final String spaceId;
  final InteractActor actor;
  final String commandId;
  final String action;
  final String requestHash;
  final Map<String, Object?> result;
  final String objectId;
  final int objectRevision;
  final String state;
  final String eventKind;
  final String eventReason;
  final _PresencePlan? presence;
  final InteractObjectRow? previousObject;
  final InteractClaim? insertedClaim;
  final InteractClaim? releasedClaim;
}

class _Released {
  const _Released({
    required this.spaceId,
    required this.actorId,
    required this.action,
    required this.objectId,
    required this.objectRevision,
    required this.state,
    this.claimId,
    this.eventKind,
    this.reason,
    this.seatRelease = false,
  });

  final String spaceId;
  final String actorId;
  final String action;
  final String objectId;
  final int objectRevision;
  final String state;
  final String? claimId;
  final String? eventKind;
  final String? reason;

  /// 释放的是座位槽：若是当前占用者且仍在座位附近，把其 presence 回正到站点。
  final bool seatRelease;
}

class WorldInteractService {
  WorldInteractService({
    required this.presence,
    required this.layouts,
    required this.store,
    required this.clock,
    VisitAccessPolicy? policy,
    InteractableCatalog? catalog,
    InteriorManifest? manifest,
    this.claimLeaseTtl = WorldInteractDefaults.claimLeaseTtl,
    this.receiptTtl = WorldInteractDefaults.receiptTtl,
    this.releasedClaimRetention = WorldInteractDefaults.releasedClaimRetention,
    this.minCommandInterval = Duration.zero,
    this.worldActionEventRecorder,
    this.worldActionEventRecorderInTx,
  }) : policy = policy ?? const DefaultVisitAccessPolicy(),
       manifest = manifest ?? InteriorManifest.canonical,
       catalog = catalog ?? WorldInteractCatalog.canonical {
    landing = InteractLanding(manifest: this.manifest);
  }

  final PresenceService presence;
  final SpaceLayoutStore layouts;
  final InteractStore store;
  final Clock clock;
  final VisitAccessPolicy policy;
  final InteriorManifest manifest;
  final InteractableCatalog catalog;
  late final InteractLanding landing;

  final Duration claimLeaseTtl;
  final Duration receiptTtl;
  final Duration releasedClaimRetention;
  final Duration minCommandInterval;

  /// PR-2C-2 中立世界回执出口；SQLite 事务内/事务外分别注入。
  final WorldActionEventHook? worldActionEventRecorder;
  final WorldActionEventInTxHook? worldActionEventRecorderInTx;

  /// 事件出口（模块装配时设置）；为 null 时只落审计。
  InteractEventSink? onEvent;

  Future<void>? _tail;
  int _sequence = 0;
  final Map<String, DateTime> _lastCommandAt = <String, DateTime>{};

  /// 连接代次（controlGen）：`account/device` → 当前代次。连接打开时 +1；
  /// 旧代次的关闭/释放/放下/迟到回包影响 0 行（GPT A2）。
  final Map<String, int> _controlGen = <String, int>{};

  static String _connKey(String accountId, String deviceId) =>
      '$accountId/$deviceId';

  /// 当前连接代次（HTTP 命令绑定的控制代次；无连接时为 0）。
  int currentControlGen(String accountId, String deviceId) =>
      _controlGen[_connKey(accountId, deviceId)] ?? 0;

  /// 连接就绪：分配/接收新代次；新控制会话先撤旧租约（旧代次 claim 立即释放）。
  Future<void> onControlOpened({
    required String accountId,
    required String deviceId,
    required int controlGen,
  }) => _run(() async {
    final key = _connKey(accountId, deviceId);
    _controlGen[key] = controlGen;
    final now = clock.now().toUtc();
    final claims = await store.readActiveClaimsByHolder(
      accountId,
      deviceId: deviceId,
    );
    for (final claim in claims) {
      if (claim.holderKind != 'account') continue;
      if (claim.controlGen == controlGen) continue;
      await _releaseClaim(
        claimId: claim.claimId,
        reason: 'superseded',
        now: now,
      );
    }
  });

  Future<T> _run<T>(Future<T> Function() action) {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    return () async {
      if (previous != null) await previous;
      try {
        return await action();
      } finally {
        done.complete();
        if (identical(_tail, done.future)) _tail = null;
      }
    }();
  }

  static String _iso(DateTime time) => time.toUtc().toIso8601String();

  InteractCommandOutcome _error(
    int status,
    String error,
    String? reason, {
    int? objectRevision,
    int? layoutVersion,
  }) {
    final json = <String, Object?>{'error': error};
    if (reason != null) json['reason'] = reason;
    if (objectRevision != null) json['objectRevision'] = objectRevision;
    if (layoutVersion != null) json['layoutVersion'] = layoutVersion;
    return InteractCommandOutcome(status, json);
  }

  bool _validCommandId(String value) =>
      value.isNotEmpty &&
      value.length <= 64 &&
      !value.codeUnits.any((u) => u < 0x20 || u == 0x7f);

  bool _validTargetValue(InteractTarget target) =>
      target.x.isFinite &&
      target.z.isFinite &&
      (target.yaw == null || target.yaw!.isFinite);

  Future<bool> _isBlockedPair(String accountId, String spaceId) async {
    try {
      return await policy.isBlocked(accountId, spaceId) ||
          await policy.isBlocked(spaceId, accountId);
    } catch (_) {
      return true; // fail-closed
    }
  }

  Future<({bool owner, String? denialReason})> _authorize(
    String spaceId,
    InteractActor actor,
  ) async {
    final home = await presence.homeSpaceOf(actor.id);
    if (spaceId == actor.id || home == spaceId) {
      return (owner: true, denialReason: null);
    }
    final visit = await presence.activeVisitInSpace(
      visitorId: actor.id,
      spaceId: spaceId,
    );
    if (visit == null || visit.location != VisitLocation.indoor) {
      return (owner: false, denialReason: WorldInteractReason.indoorRequiresInvitation);
    }
    if (await _isBlockedPair(actor.id, spaceId)) {
      return (owner: false, denialReason: WorldInteractReason.blocked);
    }
    // 与入室同一接待判定：主人不在且接待关闭时，既有访客也不可操作。
    final hostPresent = await policy.isHostPresent(spaceId);
    if (!hostPresent && !await policy.aiReceivesWhileAbsent(spaceId)) {
      return (owner: false, denialReason: WorldInteractReason.hostAbsent);
    }
    return (owner: false, denialReason: null);
  }

  Future<int> _layoutVersionOf(String spaceId) async {
    final result = await layouts.get(spaceId);
    if (result.isOk) return result.value.version;
    if (result.failureOrNull?.code == FailureCode.notFound) {
      return DefaultHomeLayout.version;
    }
    return 0;
  }

  String? _actorRoom(PresenceRecord record) {
    if (record.location != VisitLocation.indoor) return null;
    final byCell = record.cellId == null ? null : manifest.rooms[record.cellId];
    if (byCell != null && byCell.contains(record.position.x, record.position.z)) {
      return byCell.id;
    }
    return manifest.roomContaining(record.position.x, record.position.z)?.id;
  }

  InteractPose _poseOf(InteractableObject object, InteractObjectRow? row) {
    final state = row?.state ?? object.defaultState;
    return InteractPose(
      objectId: object.objectId,
      kind: object.kind,
      roomId: row?.roomId ?? object.roomId,
      state: state,
      x: row?.x ?? object.x,
      z: row?.z ?? object.z,
      yaw: row?.yaw ?? 0,
      halfW: object.halfW,
      halfD: object.halfD,
      isMovable: object.isMovable,
      isSeat: object.isSeat,
    );
  }

  List<InteractPose> _posesOf(Map<String, InteractObjectRow> rows) => <InteractPose>[
    for (final object in catalog.objects)
      if (!object.isLight) _poseOf(object, rows[object.objectId]),
  ];

  String _requestHash({
    required String action,
    required String objectId,
    int? expectedObjectRevision,
    int? layoutVersion,
    InteractTarget? target,
  }) {
    final json = <String, Object?>{
      'action': action,
      'objectId': objectId,
      'expectedObjectRevision': expectedObjectRevision,
      'layoutVersion': layoutVersion,
    };
    if (target != null) {
      json['target'] = <String, Object?>{
        'x': target.x,
        'z': target.z,
        'yaw': target.yaw,
      };
    }
    return jsonEncode(json);
  }

  static Map<String, Object?> _landingJson(
    String roomId,
    double x,
    double z,
    double? yaw,
  ) {
    final json = <String, Object?>{'roomId': roomId, 'x': x, 'z': z};
    if (yaw != null) json['yaw'] = yaw;
    return json;
  }

  String _nextClaimId() =>
      'claim_${clock.now().toUtc().microsecondsSinceEpoch}_${++_sequence}';

  InteractClaim _newClaim({
    required String spaceId,
    required String objectId,
    required String resourceKind,
    required String slotId,
    required InteractActor actor,
    required DateTime now,
    String? hostEpoch,
    int controlGen = 0,
    String? actionId,
  }) => InteractClaim(
    claimId: _nextClaimId(),
    spaceId: spaceId,
    resourceId: objectId,
    resourceKind: resourceKind,
    slotId: slotId,
    holderKind: actor.kind == 'ai' ? 'ai' : 'account',
    holderId: actor.id,
    deviceId: actor.isAi ? null : actor.deviceId,
    actionId: actionId,
    hostEpoch: hostEpoch,
    controlGen: actor.isAi ? 0 : controlGen,
    acquiredAt: now,
    leaseExpiresAt: actor.isAi ? null : now.add(claimLeaseTtl),
  );

  // ---------------------------------------------------------------------------
  // 命令入口
  // ---------------------------------------------------------------------------

  /// 固定动作命令（`POST /world/spaces/{spaceId}/interactions`）。
  Future<InteractCommandOutcome> handleCommand({
    required String spaceId,
    required InteractActor actor,
    required String commandId,
    required String action,
    required String objectId,
    int? expectedObjectRevision,
    int? layoutVersion,
    InteractTarget? target,
    String? hostEpoch,
    int controlGen = 0,
    String? actionId,
  }) => _run(() => _handleCommand(
    spaceId: spaceId,
    actor: actor,
    commandId: commandId,
    action: action,
    objectId: objectId,
    expectedObjectRevision: expectedObjectRevision,
    layoutVersion: layoutVersion,
    target: target,
    hostEpoch: hostEpoch,
    controlGen: controlGen,
    actionId: actionId,
  ));

  Future<InteractCommandOutcome> _handleCommand({
    required String spaceId,
    required InteractActor actor,
    required String commandId,
    required String action,
    required String objectId,
    int? expectedObjectRevision,
    int? layoutVersion,
    InteractTarget? target,
    String? hostEpoch,
    int controlGen = 0,
    String? actionId,
  }) async {
    // ---- 纯参数校验（400 invalidArgument）-----------------------------------
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return _error(400, 'invalid_argument', null);
    }
    if (!_validCommandId(commandId) ||
        !WorldInteractAction.all.contains(action) ||
        !InteractableCatalog.isValidObjectId(objectId) ||
        (expectedObjectRevision != null &&
            (expectedObjectRevision < 0 || expectedObjectRevision > 1 << 31)) ||
        (layoutVersion != null && (layoutVersion < 0 || layoutVersion > 1 << 31))) {
      return _error(400, 'invalid_argument', null);
    }
    if (target != null && !_validTargetValue(target)) {
      return _error(400, 'invalid_argument', null);
    }
    if (action == WorldInteractAction.itemPlace && target == null) {
      return _error(400, 'invalid_argument', null);
    }
    if (action != WorldInteractAction.itemPlace && target != null) {
      // 除 item.place 外不接受客户端落点（不信任客户端坐标）。
      return _error(400, 'invalid_argument', null);
    }

    // ---- 权限预检（事务外；不读 presence 于事务内）---------------------------
    final auth = await _authorize(spaceId, actor);
    if (auth.denialReason != null) {
      return _error(
        403,
        'forbidden',
        auth.denialReason,
      );
    }
    if (!auth.owner && !WorldInteractAction.visitorAllowed.contains(action)) {
      return _error(403, 'forbidden', WorldInteractReason.forbidden);
    }

    // 目录/动作能力（先看目录，再在事务里看状态）。
    final object = catalog.lookup(objectId);
    final currentLayoutVersion = await _layoutVersionOf(spaceId);
    if (currentLayoutVersion <= 0) {
      return _error(503, 'unavailable', null);
    }
    if (object == null) {
      return _error(
        404,
        'not_found',
        WorldInteractReason.objectNotFound,
        layoutVersion: currentLayoutVersion,
      );
    }
    final capabilityError = switch (action) {
      WorldInteractAction.lightToggle =>
        object.isLight ? null : 'action not supported for object',
      WorldInteractAction.seatSit || WorldInteractAction.seatStand =>
        object.isSeat ? null : 'action not supported for object',
      WorldInteractAction.itemPick || WorldInteractAction.itemPlace =>
        object.isMovable ? null : 'action not supported for object',
      _ => 'unknown action',
    };
    if (capabilityError != null) {
      return _error(400, 'invalid_argument', WorldInteractReason.actionNotSupported);
    }
    if (layoutVersion != null && layoutVersion != currentLayoutVersion) {
      return _error(
        409,
        'conflict',
        WorldInteractReason.staleLayout,
        layoutVersion: currentLayoutVersion,
      );
    }

    // actor 当前 presence（事务外）。不在线/无记录 → wrong_room（owner 也需在房间）。
    final recordResult = await presence.record(actor.id);
    final record = recordResult.isOk ? recordResult.value : null;
    final actorRoomId = record == null ? null : _actorRoom(record);

    final now = clock.now().toUtc();
    WorldActionEvidenceEvent worldEvent(String state, {String? reason}) =>
        WorldActionEvidenceEvent.interact(
          actorId: actor.id,
          deviceKey: actor.deviceKey,
          commandId: commandId,
          state: state,
          occurredAt: now,
          causeId: actionId == null ? null : WorldActionStableId.action(actionId),
          payload: <String, Object?>{
            'interaction': action,
            'objectId': objectId,
            'reason': ?reason,
          },
        );
    Future<void> recordWorldEventInTx(InteractTx tx, String state) async {
      final recorder = worldActionEventRecorderInTx;
      if (recorder == null || tx is! WorldActionEventTx) return;
      await recorder(tx as WorldActionEventTx, worldEvent(state));
    }

    Future<void> recordWorldEvent(String state, {String? reason}) async {
      final recorder = worldActionEventRecorder;
      if (recorder == null) return;
      await recorder(worldEvent(state, reason: reason));
    }

    // 限频（默认关闭；可配置）。
    if (minCommandInterval > Duration.zero) {
      final last = _lastCommandAt[actor.id];
      if (last != null && now.difference(last) < minCommandInterval) {
        return _error(429, 'rate_limited', null);
      }
    }

    _CommandCommit? commit;
    try {
      commit = await store.transaction((tx) async {
        final deviceKey = actor.deviceKey;
        final requestHash = _requestHash(
          action: action,
          objectId: objectId,
          expectedObjectRevision: expectedObjectRevision,
          layoutVersion: layoutVersion,
          target: target,
        );
        // 1) 命令回执（幂等重放优先于一切状态检查）。
        final receipt = await tx.readReceipt(actor.id, deviceKey, commandId);
        if (receipt != null) {
          final rows = await tx.readObjects(spaceId);
          final row = rows.where((r) => r.objectId == objectId).firstOrNull;
          if (receipt.requestHash == requestHash) {
            if (!_utcExpired(receipt.expiresAt, now)) {
              final decoded = jsonDecode(receipt.resultJson);
              final json = decoded is Map<String, Object?>
                  ? Map<String, Object?>.of(decoded)
                  : <String, Object?>{};
              json['duplicate'] = true;
              throw _CmdError(InteractCommandOutcome(200, json));
            }
          } else {
            throw _CmdError(
              _error(
                409,
                'conflict',
                WorldInteractReason.commandReused,
                objectRevision: row?.revision ?? 0,
                layoutVersion: currentLayoutVersion,
              ),
            );
          }
        }

        // PR-2C-2：重复回执在上方已返回；新命令先持久登记计划证据。
        await recordWorldEventInTx(tx, WorldActionEvidenceState.planned);

        // 1.5) 争抢前先清过期租约（GPT A3）：同事务内释放并把对象恢复回空闲/安全位，
        // 避免过期占用者挡住新请求（租约 6s 失效；tick 也会清扫）。
        await _expireClaimsForObjectInTx(tx, spaceId, objectId, now);
        // 2) 当前对象行 + 全部对象（用于落点/碰撞）。
        final rows = await tx.readObjects(spaceId);
        final rowById = <String, InteractObjectRow>{
          for (final r in rows) r.objectId: r,
        };
        final currentRow = rowById[objectId];
        final currentPose = _poseOf(object, currentRow);
        var currentState = currentRow?.state ?? object.defaultState;
        var currentRevision = currentRow?.revision ?? 0;
        final objectRoomId = currentRow?.roomId ?? object.roomId;

        if (expectedObjectRevision != null &&
            expectedObjectRevision != currentRevision) {
          throw _CmdError(
            _error(
              409,
              'conflict',
              WorldInteractReason.staleObjectRevision,
              objectRevision: currentRevision,
              layoutVersion: currentLayoutVersion,
            ),
          );
        }

        final objectClaims = await tx.readActiveClaimsForObject(
          spaceId,
          objectId,
        );
        final carryClaim = objectClaims
            .where((c) => c.slotId == InteractClaim.carrySlot)
            .firstOrNull;
        final seatClaims = objectClaims
            .where((c) => c.slotId == InteractClaim.seatSlot)
            .toList(growable: false);
        final sameSlotClaim = seatClaims.isEmpty ? null : seatClaims.first;
        final poses = _posesOf(rowById);

        InteractObjectRow nextRow({
          required String state,
          required String roomId,
          required double? x,
          required double? z,
          required double? yaw,
          required String? safeRoomId,
          required double? safeX,
          required double? safeZ,
          required double? safeYaw,
          required int revision,
        }) => InteractObjectRow(
          spaceId: spaceId,
          objectId: objectId,
          revision: revision,
          state: state,
          roomId: roomId,
          x: x,
          z: z,
          yaw: yaw,
          safeRoomId: safeRoomId,
          safeX: safeX,
          safeZ: safeZ,
          safeYaw: safeYaw,
          updatedAt: now,
        );

        _CmdError fail(int status, String reason, {bool withRevision = true}) =>
            _CmdError(
              _error(
                status,
                status == 404 ? 'not_found' : 'conflict',
                reason,
                objectRevision: withRevision ? currentRevision : null,
                layoutVersion: currentLayoutVersion,
              ),
            );

        Future<void> writeReceipt(Map<String, Object?> result) async {
          await tx.writeReceipt(
            InteractReceipt(
              accountId: actor.id,
              deviceId: deviceKey,
              commandId: commandId,
              requestHash: requestHash,
              resultJson: jsonEncode(result),
              createdAt: now,
              expiresAt: now.add(receiptTtl),
            ),
          );
          // 坐/起还需提交后的 presence.move；此时只能证明命令已开始。
          // 灯光、拿放等无后置依赖的操作可在同一业务事务内权威完成。
          final requiresPresence =
              action == WorldInteractAction.seatSit ||
              action == WorldInteractAction.seatStand;
          await recordWorldEventInTx(
            tx,
            requiresPresence
                ? WorldActionEvidenceState.inProgress
                : WorldActionEvidenceState.completed,
          );
        }

        switch (action) {
          case WorldInteractAction.lightToggle:
            if (actorRoomId == null || actorRoomId != objectRoomId) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            final nextState = currentState == WorldObjectState.on
                ? WorldObjectState.off
                : WorldObjectState.on;
            final nextRevision = currentRevision + 1;
            await tx.writeObject(
              nextRow(
                state: nextState,
                roomId: objectRoomId,
                x: currentRow?.x,
                z: currentRow?.z,
                yaw: currentRow?.yaw,
                safeRoomId: currentRow?.safeRoomId,
                safeX: currentRow?.safeX,
                safeZ: currentRow?.safeZ,
                safeYaw: currentRow?.safeYaw,
                revision: nextRevision,
              ),
            );
            final result = <String, Object?>{
              'commandId': commandId,
              'action': action,
              'objectId': objectId,
              'objectRevision': nextRevision,
              'state': nextState,
              'phase': 'completed',
              'layoutVersion': currentLayoutVersion,
            };
            await writeReceipt(result);
            return _CommandCommit(
              spaceId: spaceId,
              actor: actor,
              commandId: commandId,
              action: action,
              requestHash: requestHash,
              result: result,
              objectId: objectId,
              objectRevision: nextRevision,
              state: nextState,
              eventKind: InteractEventWire.objectChanged,
              eventReason: action,
              previousObject: currentRow,
            );

          case WorldInteractAction.seatSit:
            if (actorRoomId == null || actorRoomId != objectRoomId) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            // 槽位互斥（GPT A1）：整件被持有 → 任何座位不可坐；同槽只能一人。
            if (carryClaim != null) {
              throw fail(409, WorldInteractReason.objectInUse);
            }
            if (sameSlotClaim != null) {
              if (sameSlotClaim.holderId == actor.id) {
                throw fail(409, WorldInteractReason.alreadySeated);
              }
              throw fail(409, WorldInteractReason.seatOccupied);
            }
            if (currentState == WorldObjectState.occupied) {
              throw fail(409, WorldInteractReason.seatOccupied);
            }
            if (currentState == WorldObjectState.held) {
              throw fail(409, WorldInteractReason.objectInUse);
            }
            // 同一 actor 已坐在别处 → already_seated。
            final ownSeatClaims = await tx.readActiveClaimsByHolder(
              spaceId,
              actor.id,
              anyDevice: true,
            );
            if (ownSeatClaims.any((c) => c.resourceKind == 'seat')) {
              throw fail(409, WorldInteractReason.alreadySeated);
            }
            final actorRecord = record;
            if (actorRecord == null) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            final distance = distanceToFootprint(
              actorRecord.position.x,
              actorRecord.position.z,
              centerX: currentPose.x,
              centerZ: currentPose.z,
              halfW: currentPose.halfW,
              halfD: currentPose.halfD,
            );
            if (distance > maxInteractDistance) {
              throw fail(409, WorldInteractReason.tooFar);
            }
            final standPoint = landing.deriveStandPoint(
              object: object,
              pose: currentPose,
              roomId: objectRoomId,
              dynamicPoses: poses,
            );
            if (standPoint == null) {
              throw fail(409, WorldInteractReason.noLanding);
            }
            final claim = _newClaim(
              spaceId: spaceId,
              objectId: objectId,
              resourceKind: 'seat',
              slotId: InteractClaim.seatSlot,
              actor: actor,
              now: now,
              hostEpoch: hostEpoch,
              controlGen: controlGen,
              actionId: actionId,
            );
            final inserted = await tx.insertClaim(claim);
            if (!inserted) {
              throw fail(409, WorldInteractReason.seatOccupied);
            }
            final nextRevision = currentRevision + 1;
            await tx.writeObject(
              nextRow(
                state: WorldObjectState.occupied,
                roomId: objectRoomId,
                x: object.isMovable ? currentPose.x : null,
                z: object.isMovable ? currentPose.z : null,
                yaw: object.isMovable ? currentPose.yaw : null,
                safeRoomId: object.isMovable ? objectRoomId : currentRow?.safeRoomId,
                safeX: object.isMovable ? currentPose.x : currentRow?.safeX,
                safeZ: object.isMovable ? currentPose.z : currentRow?.safeZ,
                safeYaw: object.isMovable ? currentPose.yaw : currentRow?.safeYaw,
                revision: nextRevision,
              ),
            );
            final landingJson = _landingJson(
              objectRoomId,
              currentPose.x,
              currentPose.z,
              currentPose.yaw,
            );
            final result = <String, Object?>{
              'commandId': commandId,
              'action': action,
              'objectId': objectId,
              'objectRevision': nextRevision,
              'state': WorldObjectState.occupied,
              'phase': 'completed',
              'claimId': claim.claimId,
              'landing': landingJson,
              'layoutVersion': currentLayoutVersion,
            };
            await writeReceipt(result);
            return _CommandCommit(
              spaceId: spaceId,
              actor: actor,
              commandId: commandId,
              action: action,
              requestHash: requestHash,
              result: result,
              objectId: objectId,
              objectRevision: nextRevision,
              state: WorldObjectState.occupied,
              eventKind: InteractEventWire.seatOccupied,
              eventReason: action,
              presence: _PresencePlan(
                x: currentPose.x,
                y: actorRecord.position.y,
                z: currentPose.z,
                motion: PresenceMotion.sit,
                roomId: objectRoomId,
                yaw: currentPose.yaw,
              ),
              previousObject: currentRow,
              insertedClaim: claim,
            );

          case WorldInteractAction.seatStand:
            final actorRecord = record;
            if (actorRoomId == null || actorRoomId != objectRoomId) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            final claim = sameSlotClaim;
            if (claim == null ||
                claim.holderId != actor.id ||
                claim.holderKind != (actor.isAi ? 'ai' : 'account') ||
                claim.resourceKind != 'seat') {
              throw fail(409, WorldInteractReason.notSeated);
            }
            if (currentState != WorldObjectState.occupied) {
              // 对象状态与 claim 不一致（异常窗口）：仍按 no_landing/not_seated 拒绝。
              throw fail(409, WorldInteractReason.notSeated);
            }
            final standPoint = landing.deriveStandPoint(
              object: object,
              pose: currentPose,
              roomId: objectRoomId,
              dynamicPoses: poses,
            );
            if (standPoint == null) {
              throw fail(409, WorldInteractReason.noLanding);
            }
            final released = InteractClaim(
              claimId: claim.claimId,
              spaceId: claim.spaceId,
              resourceId: claim.resourceId,
              resourceKind: claim.resourceKind,
              slotId: claim.slotId,
              holderKind: claim.holderKind,
              holderId: claim.holderId,
              deviceId: claim.deviceId,
              actionId: claim.actionId,
              hostEpoch: claim.hostEpoch,
              controlGen: claim.controlGen,
              acquiredAt: claim.acquiredAt,
              leaseExpiresAt: claim.leaseExpiresAt,
              releasedAt: now,
              releaseReason: 'stand',
            );
            await tx.updateClaim(released);
            final nextRevision = currentRevision + 1;
            await tx.writeObject(
              nextRow(
                state: WorldObjectState.available,
                roomId: objectRoomId,
                x: currentRow?.x,
                z: currentRow?.z,
                yaw: currentRow?.yaw,
                safeRoomId: currentRow?.safeRoomId,
                safeX: currentRow?.safeX,
                safeZ: currentRow?.safeZ,
                safeYaw: currentRow?.safeYaw,
                revision: nextRevision,
              ),
            );
            final landingJson = _landingJson(
              objectRoomId,
              standPoint.x,
              standPoint.z,
              null,
            );
            final result = <String, Object?>{
              'commandId': commandId,
              'action': action,
              'objectId': objectId,
              'objectRevision': nextRevision,
              'state': WorldObjectState.available,
              'phase': 'completed',
              'landing': landingJson,
              'layoutVersion': currentLayoutVersion,
            };
            await writeReceipt(result);
            return _CommandCommit(
              spaceId: spaceId,
              actor: actor,
              commandId: commandId,
              action: action,
              requestHash: requestHash,
              result: result,
              objectId: objectId,
              objectRevision: nextRevision,
              state: WorldObjectState.available,
              eventKind: InteractEventWire.seatReleased,
              eventReason: action,
              presence: _PresencePlan(
                x: standPoint.x,
                y: actorRecord?.position.y ?? 0,
                z: standPoint.z,
                motion: PresenceMotion.idle,
                roomId: objectRoomId,
              ),
              previousObject: currentRow,
              releasedClaim: claim,
            );

          case WorldInteractAction.itemPick:
            if (actorRoomId == null || actorRoomId != objectRoomId) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            if (carryClaim != null) {
              throw fail(409, WorldInteractReason.itemHeld);
            }
            if (objectClaims.isNotEmpty) {
              // 任一座位槽被占 → 禁止整件搬动。
              throw fail(409, WorldInteractReason.objectInUse);
            }
            if (currentState == WorldObjectState.held) {
              throw fail(409, WorldInteractReason.itemHeld);
            }
            if (currentState == WorldObjectState.occupied) {
              throw fail(409, WorldInteractReason.objectInUse);
            }
            final actorRecord = record;
            if (actorRecord == null) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            final distance = distanceToFootprint(
              actorRecord.position.x,
              actorRecord.position.z,
              centerX: currentPose.x,
              centerZ: currentPose.z,
              halfW: currentPose.halfW,
              halfD: currentPose.halfD,
            );
            if (distance > maxInteractDistance) {
              throw fail(409, WorldInteractReason.tooFar);
            }
            final claim = _newClaim(
              spaceId: spaceId,
              objectId: objectId,
              resourceKind: 'item',
              slotId: InteractClaim.carrySlot,
              actor: actor,
              now: now,
              hostEpoch: hostEpoch,
              controlGen: controlGen,
              actionId: actionId,
            );
            final inserted = await tx.insertClaim(claim);
            if (!inserted) {
              throw fail(409, WorldInteractReason.itemHeld);
            }
            final nextRevision = currentRevision + 1;
            await tx.writeObject(
              nextRow(
                state: WorldObjectState.held,
                roomId: objectRoomId,
                x: object.isMovable ? currentPose.x : currentRow?.x,
                z: object.isMovable ? currentPose.z : currentRow?.z,
                yaw: object.isMovable ? currentPose.yaw : currentRow?.yaw,
                safeRoomId: objectRoomId,
                safeX: object.isMovable ? currentPose.x : currentRow?.safeX,
                safeZ: object.isMovable ? currentPose.z : currentRow?.safeZ,
                safeYaw: object.isMovable ? currentPose.yaw : currentRow?.safeYaw,
                revision: nextRevision,
              ),
            );
            final result = <String, Object?>{
              'commandId': commandId,
              'action': action,
              'objectId': objectId,
              'objectRevision': nextRevision,
              'state': WorldObjectState.held,
              'phase': 'completed',
              'claimId': claim.claimId,
              'layoutVersion': currentLayoutVersion,
            };
            await writeReceipt(result);
            return _CommandCommit(
              spaceId: spaceId,
              actor: actor,
              commandId: commandId,
              action: action,
              requestHash: requestHash,
              result: result,
              objectId: objectId,
              objectRevision: nextRevision,
              state: WorldObjectState.held,
              eventKind: InteractEventWire.objectChanged,
              eventReason: action,
              previousObject: currentRow,
              insertedClaim: claim,
            );

          case WorldInteractAction.itemPlace:
            final placedTarget = target!;
            final actorRecord = record;
            final targetRoomId = actorRoomId;
            if (actorRecord == null || targetRoomId == null) {
              throw fail(409, WorldInteractReason.wrongRoom);
            }
            final claim = carryClaim;
            if (claim == null ||
                claim.holderId != actor.id ||
                claim.holderKind != (actor.isAi ? 'ai' : 'account') ||
                claim.resourceKind != 'item') {
              throw fail(409, WorldInteractReason.notHolding);
            }
            final actorDistance = _distance2d(
              actorRecord.position.x,
              actorRecord.position.z,
              placedTarget.x,
              placedTarget.z,
            );
            if (actorDistance > maxInteractDistance) {
              throw fail(409, WorldInteractReason.tooFar);
            }
            final landingReason = landing.validatePlacement(
              roomId: targetRoomId,
              x: placedTarget.x,
              z: placedTarget.z,
              halfW: object.halfW,
              halfD: object.halfD,
              objectId: objectId,
              dynamicPoses: poses,
            );
            if (landingReason != null) {
              throw fail(409, landingReason);
            }
            final nextYaw = placedTarget.yaw ?? currentPose.yaw;
            final released = InteractClaim(
              claimId: claim.claimId,
              spaceId: claim.spaceId,
              resourceId: claim.resourceId,
              resourceKind: claim.resourceKind,
              slotId: claim.slotId,
              holderKind: claim.holderKind,
              holderId: claim.holderId,
              deviceId: claim.deviceId,
              actionId: claim.actionId,
              hostEpoch: claim.hostEpoch,
              controlGen: claim.controlGen,
              acquiredAt: claim.acquiredAt,
              leaseExpiresAt: claim.leaseExpiresAt,
              releasedAt: now,
              releaseReason: 'place',
            );
            await tx.updateClaim(released);
            final nextRevision = currentRevision + 1;
            final nextState = object.isSeat
                ? WorldObjectState.available
                : WorldObjectState.placed;
            await tx.writeObject(
              nextRow(
                state: nextState,
                roomId: targetRoomId,
                x: placedTarget.x,
                z: placedTarget.z,
                yaw: nextYaw,
                safeRoomId: targetRoomId,
                safeX: placedTarget.x,
                safeZ: placedTarget.z,
                safeYaw: nextYaw,
                revision: nextRevision,
              ),
            );
            final landingJson = _landingJson(
              targetRoomId,
              placedTarget.x,
              placedTarget.z,
              nextYaw,
            );
            final result = <String, Object?>{
              'commandId': commandId,
              'action': action,
              'objectId': objectId,
              'objectRevision': nextRevision,
              'state': nextState,
              'phase': 'completed',
              'landing': landingJson,
              'layoutVersion': currentLayoutVersion,
            };
            await writeReceipt(result);
            return _CommandCommit(
              spaceId: spaceId,
              actor: actor,
              commandId: commandId,
              action: action,
              requestHash: requestHash,
              result: result,
              objectId: objectId,
              objectRevision: nextRevision,
              state: nextState,
              eventKind: InteractEventWire.objectChanged,
              eventReason: action,
              previousObject: currentRow,
              releasedClaim: claim,
            );

          default:
            throw _CmdError(_error(400, 'invalid_argument', null));
        }
      });
    } on _CmdError catch (error) {
      if (!error.outcome.isOk) {
        final reason = error.outcome.json['reason'];
        await recordWorldEvent(
          WorldActionEvidenceState.failed,
          reason: reason is String ? reason : 'command_rejected',
        );
      }
      return error.outcome;
    }

    // ---- 提交后：presence 写入 + 失败补偿 -------------------------------------
    final committed = commit!;
    final presencePlan = committed.presence;
    if (presencePlan != null) {
      final moved = await presence.move(
        residentId: actor.id,
        spaceId: spaceId,
        position: Position(presencePlan.x, presencePlan.y, presencePlan.z),
        motion: presencePlan.motion,
        location: VisitLocation.indoor,
        cellId: presencePlan.roomId,
        yaw: presencePlan.yaw,
      );
      if (moved.isErr) {
        final compensated = await _compensate(committed);
        await recordWorldEvent(
          compensated
              ? WorldActionEvidenceState.failed
              : WorldActionEvidenceState.resultUnknown,
          reason: compensated ? 'presence_failed' : 'compensation_unknown',
        );
        return _error(503, 'unavailable', null);
      }
      // 只有必要的后置 presence 步骤成功，回执覆盖的具体事实才权威完成。
      await recordWorldEvent(WorldActionEvidenceState.completed);
    }

    if (minCommandInterval > Duration.zero) {
      _lastCommandAt[actor.id] = now;
    }
    // 事件 + 审计（审计失败不影响已提交结果）。
    _emit(
      spaceId: spaceId,
      kind: committed.eventKind,
      objectId: committed.objectId,
      objectRevision: committed.objectRevision,
      claimId: committed.insertedClaim?.claimId ?? committed.releasedClaim?.claimId,
      reason: committed.eventReason,
    );
    await _audit(
      spaceId: spaceId,
      actorId: actor.id,
      action: committed.action,
      objectId: committed.objectId,
      objectRevision: committed.objectRevision,
      state: committed.state,
      claimId: committed.insertedClaim?.claimId ?? committed.releasedClaim?.claimId,
    );
    return InteractCommandOutcome(200, committed.result);
  }

  static bool _utcExpired(DateTime expiresAt, DateTime now) =>
      !expiresAt.toUtc().isAfter(now.toUtc());

  static double _distance2d(double ax, double az, double bx, double bz) {
    final dx = ax - bx;
    final dz = az - bz;
    return _sqrt(dx * dx + dz * dz);
  }

  static double _sqrt(double value) {
    // 避免依赖 dart:math 只为一次开方；Newton 迭代足够（非负有限数）。
    if (value <= 0) return 0;
    var x = value;
    for (var i = 0; i < 24; i++) {
      x = 0.5 * (x + value / x);
    }
    return x;
  }

  /// presence 写失败后的补偿事务：撤销本次对象/claim 状态并删除回执。
  ///
  /// 尽力而为：补偿本身失败时由 tick 对账/租约到期兜底释放，仍向调用方返回失败。
  Future<bool> _compensate(_CommandCommit commit) async {
    final now = clock.now().toUtc();
    try {
      await store.transaction((tx) async {
        await tx.deleteReceipt(
          commit.actor.id,
          commit.actor.deviceKey,
          commit.commandId,
        );
        final object = catalog.lookup(commit.objectId);
        final rows = await tx.readObjects(commit.spaceId);
        InteractObjectRow? current;
        for (final r in rows) {
          if (r.objectId == commit.objectId) {
            current = r;
            break;
          }
        }
        final previous = commit.previousObject;
        if (object != null && current != null) {
          final restoredRevision = current.revision + 1;
          await tx.writeObject(
            InteractObjectRow(
              spaceId: commit.spaceId,
              objectId: commit.objectId,
              revision: restoredRevision,
              state: previous?.state ?? object.defaultState,
              roomId: previous?.roomId ?? object.roomId,
              x: previous?.x ?? (object.isMovable ? object.x : null),
              z: previous?.z ?? (object.isMovable ? object.z : null),
              yaw: previous?.yaw ?? (object.isMovable ? 0 : null),
              safeRoomId: previous?.safeRoomId,
              safeX: previous?.safeX,
              safeZ: previous?.safeZ,
              safeYaw: previous?.safeYaw,
              updatedAt: now,
            ),
          );
        }
        if (commit.insertedClaim != null) {
          final active = await tx.readActiveClaims(commit.spaceId);
          for (final claim in active) {
            if (claim.claimId != commit.insertedClaim!.claimId) continue;
            await tx.updateClaim(
              InteractClaim(
                claimId: claim.claimId,
                spaceId: claim.spaceId,
                resourceId: claim.resourceId,
                resourceKind: claim.resourceKind,
                slotId: claim.slotId,
                holderKind: claim.holderKind,
                holderId: claim.holderId,
                deviceId: claim.deviceId,
                actionId: claim.actionId,
                hostEpoch: claim.hostEpoch,
                controlGen: claim.controlGen,
                acquiredAt: claim.acquiredAt,
                leaseExpiresAt: claim.leaseExpiresAt,
                releasedAt: now,
                releaseReason: 'presence_failed',
              ),
            );
          }
        }
        if (commit.releasedClaim != null) {
          final claim = commit.releasedClaim!;
          await tx.updateClaim(
            InteractClaim(
              claimId: claim.claimId,
              spaceId: claim.spaceId,
              resourceId: claim.resourceId,
              resourceKind: claim.resourceKind,
              slotId: claim.slotId,
              holderKind: claim.holderKind,
              holderId: claim.holderId,
              deviceId: claim.deviceId,
              actionId: claim.actionId,
              hostEpoch: claim.hostEpoch,
              controlGen: claim.controlGen,
              acquiredAt: claim.acquiredAt,
              leaseExpiresAt: claim.holderKind == 'ai'
                  ? null
                  : now.add(claimLeaseTtl),
              releasedAt: null,
              releaseReason: null,
            ),
          );
        }
      });
      return true;
    } catch (_) {
      // 补偿失败：tick 对账/租约到期会兜底释放，绝不吞掉原错误。
      return false;
    }
  }

  /// 生活活动/AI 动作的显式座位释放（不依赖 actor 当前房间；终态/取消时调用）。
  Future<void> releaseSeat({
    required String spaceId,
    required String residentId,
    required String objectId,
    String? actionId,
    String reason = 'activity_done',
  }) => _run(() async {
    final now = clock.now().toUtc();
    final claims = await store.readActiveClaimsByHolder(
      residentId,
      spaceId: spaceId,
      anyDevice: true,
    );
    for (final claim in claims) {
      if (claim.resourceId != objectId || claim.resourceKind != 'seat') {
        continue;
      }
      if (actionId != null && claim.actionId != actionId) continue;
      await _releaseClaim(claimId: claim.claimId, reason: reason, now: now);
    }
  });

  /// R3/W5：enter 响应的宿主安全点（本人自宅 foyer；访客用最后合法点，非法时回
  /// foyer）。无保存行空间按默认 manifest 布局处理；legacy 布局回 (0,0,0.5)。
  Future<Map<String, Object?>> safePointFor({
    required String spaceId,
    required String residentId,
    required bool owner,
  }) async {
    final layout = await layouts.get(spaceId);
    final manifestBacked = layout.isErr ||
        (layout.value.format == SpaceLayoutFormat.manifest &&
            layout.value.manifestSha256 == InteriorManifest.canonical.sha256Hex);
    if (!manifestBacked) {
      return const <String, Object?>{'x': 0.0, 'z': 0.5, 'roomId': null};
    }
    final rows = await store.readObjects(spaceId);
    final dynamicPoses = _posesOf(<String, InteractObjectRow>{
      for (final r in rows) r.objectId: r,
    });
    const foyerX = 10.5;
    const foyerZ = -6.0;
    if (!owner) {
      final record = await presence.record(residentId);
      if (record.isOk &&
          record.value.spaceId == spaceId &&
          record.value.location == VisitLocation.indoor) {
        final roomId = manifest
            .roomContaining(record.value.position.x, record.value.position.z)
            ?.id;
        if (roomId != null &&
            landing.validateStandPoint(
                  roomId: roomId,
                  x: record.value.position.x,
                  z: record.value.position.z,
                  dynamicPoses: dynamicPoses,
                ) ==
                null) {
          return <String, Object?>{
            'x': record.value.position.x,
            'z': record.value.position.z,
            'roomId': roomId,
          };
        }
      }
    }
    return const <String, Object?>{'x': foyerX, 'z': foyerZ, 'roomId': 'foyer'};
  }

  // ---------------------------------------------------------------------------
  // 心跳 / 断线 / tick / 拜访结束
  // ---------------------------------------------------------------------------

  /// 续租（`POST /world/spaces/{spaceId}/interactions/heartbeat`）。
  Future<InteractCommandOutcome> heartbeat({
    required String spaceId,
    required InteractActor actor,
    List<String>? claimIds,
  }) => _run(() async {
    try {
      validateId(spaceId, kind: 'space');
    } on FormatException {
      return _error(400, 'invalid_argument', null);
    }
    if (claimIds != null) {
      if (claimIds.isEmpty ||
          claimIds.length > WorldInteractDefaults.maxHeartbeatClaims ||
          claimIds.any((id) => id.isEmpty || id.length > 64)) {
        return _error(400, 'invalid_argument', null);
      }
    }
    final layoutVersion = await _layoutVersionOf(spaceId);
    if (layoutVersion <= 0) return _error(503, 'unavailable', null);
    final now = clock.now().toUtc();
    try {
      final claims = await store.transaction((tx) async {
        final active = await tx.readActiveClaims(spaceId);
        final owned = <String, InteractClaim>{};
        for (final claim in active) {
          if (claim.holderId != actor.id) continue;
          if (claim.holderKind != (actor.isAi ? 'ai' : 'account')) continue;
          if (actor.isAi) {
            if (claim.deviceId != null) continue;
          } else if (claim.deviceId != actor.deviceId) {
            continue;
          }
          owned[claim.claimId] = claim;
        }
        final selected = <InteractClaim>[];
        if (claimIds != null) {
          for (final id in claimIds) {
            final claim = owned[id];
            if (claim == null) {
              throw _CmdError(
                _error(
                  409,
                  'conflict',
                  WorldInteractReason.claimExpired,
                  layoutVersion: layoutVersion,
                ),
              );
            }
            selected.add(claim);
          }
        } else {
          selected.addAll(owned.values);
        }
        // 去重保持稳定顺序。
        final seen = <String>{};
        final unique = <InteractClaim>[];
        for (final claim in selected) {
          if (seen.add(claim.claimId)) unique.add(claim);
        }
        final objects = await tx.readObjects(spaceId);
        final revisionById = <String, int>{
          for (final row in objects) row.objectId: row.revision,
        };
        final out = <Map<String, Object?>>[];
        for (final claim in unique) {
          var updated = claim;
          if (!actor.isAi) {
            updated = InteractClaim(
              claimId: claim.claimId,
              spaceId: claim.spaceId,
              resourceId: claim.resourceId,
              resourceKind: claim.resourceKind,
              slotId: claim.slotId,
              holderKind: claim.holderKind,
              holderId: claim.holderId,
              deviceId: claim.deviceId,
              actionId: claim.actionId,
              hostEpoch: claim.hostEpoch,
              controlGen: claim.controlGen,
              acquiredAt: claim.acquiredAt,
              leaseExpiresAt: now.add(claimLeaseTtl),
            );
            await tx.updateClaim(updated);
          }
          out.add(<String, Object?>{
            'claimId': updated.claimId,
            'objectId': updated.resourceId,
            'leaseExpiresAt': updated.leaseExpiresAt == null
                ? null
                : _iso(updated.leaseExpiresAt!),
            'objectRevision': revisionById[updated.resourceId] ?? 0,
          });
        }
        return out;
      });
      return InteractCommandOutcome(200, <String, Object?>{
        'claims': claims,
        'layoutVersion': layoutVersion,
      });
    } on _CmdError catch (error) {
      return error.outcome;
    }
  });

  /// 连接关闭（GPT A2/A3）：先比控制代次，只有当前代次才立即释放该账号+设备的
  /// 座位与手持 claim（显式关闭立即释放，替代旧 30s/5s grace 口径）；旧代次的
  /// 关闭/迟到回调影响 0 行。`controlGen == null` 表示旧调用方/测试按当前代次处理。
  Future<void> onConnectionClosed({
    required String accountId,
    required String deviceId,
    int? controlGen,
  }) => _run(() async {
    final key = _connKey(accountId, deviceId);
    final current = _controlGen[key] ?? 0;
    if (controlGen != null && controlGen != current) {
      return; // 旧连接关闭：不得清掉新会话的占用。
    }
    final now = clock.now().toUtc();
    final claims = await store.readActiveClaimsByHolder(
      accountId,
      deviceId: deviceId,
    );
    for (final claim in claims) {
      if (claim.holderKind != 'account') continue;
      if (claim.controlGen != current) continue;
      await _releaseClaim(
        claimId: claim.claimId,
        reason: 'disconnected',
        now: now,
      );
    }
  });

  /// tick：租约清扫 + 对账（访客权失效/离房/座位异常）+ 有界清理。
  Future<void> tick() => _run(() async {
    final now = clock.now().toUtc();
    try {
      await store.prune(
        now: now,
        releaseRetention: now.subtract(releasedClaimRetention),
      );
    } catch (_) {
      // 清理失败不影响对账。
    }
    final active = await store.readActiveClaims();
    var processed = 0;
    for (final claim in active) {
      if (processed >= 64) break;
      final checkNow = clock.now().toUtc();
      String? reason;
      if (claim.leaseExpiresAt != null &&
          !claim.leaseExpiresAt!.toUtc().isAfter(checkNow)) {
        reason = 'lease_expired';
      } else {
        reason = await _reconcileReason(claim, checkNow);
      }
      if (reason == null) continue;
      processed += 1;
      await _releaseClaim(claimId: claim.claimId, reason: reason, now: checkNow);
    }
  });

  Future<String?> _reconcileReason(InteractClaim claim, DateTime now) async {
    final object = catalog.lookup(claim.resourceId);
    if (object == null) return 'object_replaced';
    final isOwner =
        claim.spaceId == claim.holderId ||
        await presence.homeSpaceOf(claim.holderId) == claim.spaceId;
    if (!isOwner) {
      final visit = await presence.activeVisitInSpace(
        visitorId: claim.holderId,
        spaceId: claim.spaceId,
      );
      if (visit == null || visit.location != VisitLocation.indoor) {
        return 'visit_ended';
      }
      if (await _isBlockedPair(claim.holderId, claim.spaceId)) {
        return 'blocked';
      }
    }
    if (object.isSeat && claim.resourceKind == 'seat') {
      // 座位占用对账：holder 必须仍在同空间室内且坐在座位附近。
      final rows = await store.readObjects(claim.spaceId);
      InteractObjectRow? row;
      for (final r in rows) {
        if (r.objectId == claim.resourceId) {
          row = r;
          break;
        }
      }
      if (row == null || row.state != WorldObjectState.occupied) {
        return 'object_replaced';
      }
      final recordResult = await presence.record(claim.holderId);
      if (recordResult.isErr) return 'holder_left';
      final record = recordResult.value;
      if (record.spaceId != claim.spaceId ||
          record.location != VisitLocation.indoor) {
        return 'holder_left';
      }
      final pose = _poseOf(object, row);
      if (_distance2d(
            record.position.x,
            record.position.z,
            pose.x,
            pose.z,
          ) >
          1.25) {
        return 'holder_left';
      }
    } else {
      // 持有物对账：对象必须仍是 held（否则 claim 是孤儿）。
      final rows = await store.readObjects(claim.spaceId);
      InteractObjectRow? row;
      for (final r in rows) {
        if (r.objectId == claim.resourceId) {
          row = r;
          break;
        }
      }
      if (row == null || row.state != WorldObjectState.held) {
        return 'object_replaced';
      }
    }
    return null;
  }

  /// 拾取/放下后按持有者释放全部 claim（拜访结束/拒绝/拉黑）。
  Future<void> onVisitEnded({
    required String spaceId,
    required String visitorId,
    String? reason,
  }) => _run(() async {
    final now = clock.now().toUtc();
    final releaseReason = reason ?? 'visit_ended';
    final claims = await store.readActiveClaimsByHolder(
      visitorId,
      spaceId: spaceId,
      anyDevice: true,
    );
    for (final claim in claims) {
      await _releaseClaim(
        claimId: claim.claimId,
        reason: releaseReason,
        now: now,
      );
    }
    // 撤权清场：删除该账号全部命令回执（解除后旧命令重放不得生效）。
    try {
      await store.transaction((tx) async {
        await tx.deleteReceiptsForAccount(visitorId);
      });
    } catch (_) {
      // 回执清理失败不阻塞撤权；下一次撤权/重启恢复会清空。
    }
  });

  /// 同一事务内：过期 claim 释放并恢复对象（争抢前清理；租约 6s 失效）。
  Future<void> _expireClaimsForObjectInTx(
    InteractTx tx,
    String spaceId,
    String objectId,
    DateTime now,
  ) async {
    final claims = await tx.readActiveClaimsForObject(spaceId, objectId);
    for (final claim in claims) {
      final expires = claim.leaseExpiresAt;
      if (expires == null || expires.toUtc().isAfter(now)) continue;
      await _applyReleaseInTx(tx, claim, 'lease_expired', now);
    }
  }

  /// 同一事务内释放一条 active claim 并恢复对象（多槽：释放某个座位槽后若其它
  /// 座位槽仍占用，对象保持 occupied；整件搬运槽释放则 held 物件回 safe 位）。
  Future<_Released?> _applyReleaseInTx(
    InteractTx tx,
    InteractClaim claim,
    String reason,
    DateTime now,
  ) async {
    await tx.updateClaim(
      InteractClaim(
        claimId: claim.claimId,
        spaceId: claim.spaceId,
        resourceId: claim.resourceId,
        resourceKind: claim.resourceKind,
        slotId: claim.slotId,
        holderKind: claim.holderKind,
        holderId: claim.holderId,
        deviceId: claim.deviceId,
        actionId: claim.actionId,
        hostEpoch: claim.hostEpoch,
        controlGen: claim.controlGen,
        acquiredAt: claim.acquiredAt,
        leaseExpiresAt: claim.leaseExpiresAt,
        releasedAt: now,
        releaseReason: reason,
      ),
    );
    final object = catalog.lookup(claim.resourceId);
    if (object == null) return null;
    final rows = await tx.readObjects(claim.spaceId);
    InteractObjectRow? row;
    for (final r in rows) {
      if (r.objectId == claim.resourceId) {
        row = r;
        break;
      }
    }
    if (row == null) {
      return _Released(
        spaceId: claim.spaceId,
        actorId: claim.holderId,
        action: reason,
        objectId: claim.resourceId,
        objectRevision: 0,
        state: object.defaultState,
        claimId: claim.claimId,
        reason: reason,
      );
    }
    final remaining = (await tx.readActiveClaimsForObject(
      claim.spaceId,
      claim.resourceId,
    )).where((c) => c.claimId != claim.claimId).toList(growable: false);
    final isSeat = object.isSeat;
    if (claim.slotId == InteractClaim.carrySlot) {
      // 整件搬运槽：held 物件回 safe 位（无安全位回 manifest 默认位）。
      if (row.state == WorldObjectState.held &&
          remaining.every((c) => c.slotId != InteractClaim.carrySlot)) {
        final safeRoom = row.safeRoomId ?? object.roomId;
        final x = row.safeX ?? object.x;
        final z = row.safeZ ?? object.z;
        final yaw = row.safeYaw ?? 0.0;
        final nextState = isSeat
            ? WorldObjectState.available
            : WorldObjectState.placed;
        final nextRevision = row.revision + 1;
        await tx.writeObject(
          InteractObjectRow(
            spaceId: row.spaceId,
            objectId: row.objectId,
            revision: nextRevision,
            state: nextState,
            roomId: safeRoom,
            x: object.isMovable ? x : row.x,
            z: object.isMovable ? z : row.z,
            yaw: object.isMovable ? yaw : row.yaw,
            safeRoomId: row.safeRoomId ?? safeRoom,
            safeX: row.safeX ?? x,
            safeZ: row.safeZ ?? z,
            safeYaw: row.safeYaw ?? yaw,
            updatedAt: now,
          ),
        );
        return _Released(
          spaceId: claim.spaceId,
          actorId: claim.holderId,
          action: reason,
          objectId: claim.resourceId,
          objectRevision: nextRevision,
          state: nextState,
          claimId: claim.claimId,
          eventKind: InteractEventWire.objectChanged,
          reason: reason,
        );
      }
    } else if (claim.resourceKind == 'seat' &&
        row.state == WorldObjectState.occupied) {
      if (remaining.any((c) => c.resourceKind == 'seat')) {
        // 其它座位槽仍占用：对象保持 occupied，不产生对象版本变化。
        return _Released(
          spaceId: claim.spaceId,
          actorId: claim.holderId,
          action: reason,
          objectId: claim.resourceId,
          objectRevision: row.revision,
          state: WorldObjectState.occupied,
          claimId: claim.claimId,
          reason: reason,
          seatRelease: true,
        );
      }
      final nextRevision = row.revision + 1;
      await tx.writeObject(
        row.copyWith(
          state: WorldObjectState.available,
          revision: nextRevision,
          updatedAt: now,
        ),
      );
      return _Released(
        spaceId: claim.spaceId,
        actorId: claim.holderId,
        action: reason,
        objectId: claim.resourceId,
        objectRevision: nextRevision,
        state: WorldObjectState.available,
        claimId: claim.claimId,
        eventKind: InteractEventWire.seatReleased,
        reason: reason,
        seatRelease: true,
      );
    } else if (row.state == WorldObjectState.held) {
      final safeRoom = row.safeRoomId ?? object.roomId;
      final x = row.safeX ?? object.x;
      final z = row.safeZ ?? object.z;
      final yaw = row.safeYaw ?? 0.0;
      final nextState = isSeat
          ? WorldObjectState.available
          : WorldObjectState.placed;
      final nextRevision = row.revision + 1;
      await tx.writeObject(
        InteractObjectRow(
          spaceId: row.spaceId,
          objectId: row.objectId,
          revision: nextRevision,
          state: nextState,
          roomId: safeRoom,
          x: object.isMovable ? x : row.x,
          z: object.isMovable ? z : row.z,
          yaw: object.isMovable ? yaw : row.yaw,
          safeRoomId: row.safeRoomId ?? safeRoom,
          safeX: row.safeX ?? x,
          safeZ: row.safeZ ?? z,
          safeYaw: row.safeYaw ?? yaw,
          updatedAt: now,
        ),
      );
      return _Released(
        spaceId: claim.spaceId,
        actorId: claim.holderId,
        action: reason,
        objectId: claim.resourceId,
        objectRevision: nextRevision,
        state: nextState,
        claimId: claim.claimId,
        eventKind: InteractEventWire.objectChanged,
        reason: reason,
      );
    }
    return _Released(
      spaceId: claim.spaceId,
      actorId: claim.holderId,
      action: reason,
      objectId: claim.resourceId,
      objectRevision: row.revision,
      state: row.state,
      claimId: claim.claimId,
      reason: reason,
    );
  }

  /// 释放一条 active claim 并恢复对象（空闲/回 safe 位/rev+1）；幂等。
  Future<_Released?> _releaseClaim({
    required String claimId,
    required String reason,
    required DateTime now,
  }) async {
    _Released? released;
    try {
      released = await store.transaction((tx) async {
        final claim = await tx.readClaim(claimId);
        if (claim == null || !claim.isActive) return null;
        return _applyReleaseInTx(tx, claim, reason, now);
      });
    } catch (_) {
      return null;
    }
    if (released != null) {
      if (released.eventKind != null) {
        _emit(
          spaceId: released.spaceId,
          kind: released.eventKind!,
          objectId: released.objectId,
          objectRevision: released.objectRevision,
          claimId: released.claimId,
          reason: released.reason,
        );
      }
      await _audit(
        spaceId: released.spaceId,
        actorId: released.actorId,
        action: released.action,
        objectId: released.objectId,
        objectRevision: released.objectRevision,
        state: released.state,
        claimId: released.claimId,
        reason: released.reason,
      );
      if (released.seatRelease) {
        await _resetSeatPresence(released);
      }
    }
    return released;
  }

  /// 座位释放后回正：若占用者仍在座位附近（静坐/掉线/租约到期），把其 presence
  /// 移到宿主推导的站点并置 idle（访客结束拜访时 presence 已先回自家，跳过）。
  Future<void> _resetSeatPresence(_Released released) async {
    try {
      final recordResult = await presence.record(released.actorId);
      if (recordResult.isErr) return;
      final record = recordResult.value;
      if (record.spaceId != released.spaceId ||
          record.location != VisitLocation.indoor) {
        return;
      }
      final object = catalog.lookup(released.objectId);
      if (object == null || !object.isSeat) return;
      final rows = await store.readObjects(released.spaceId);
      InteractObjectRow? row;
      for (final r in rows) {
        if (r.objectId == released.objectId) {
          row = r;
          break;
        }
      }
      final pose = _poseOf(object, row);
      if (_distance2d(
            record.position.x,
            record.position.z,
            pose.x,
            pose.z,
          ) >
          1.0) {
        return;
      }
      final rowById = <String, InteractObjectRow>{
        for (final r in rows) r.objectId: r,
      };
      final stand = landing.deriveStandPoint(
        object: object,
        pose: pose,
        roomId: pose.roomId,
        dynamicPoses: _posesOf(rowById),
      );
      if (stand == null) return;
      await presence.move(
        residentId: released.actorId,
        spaceId: released.spaceId,
        position: Position(stand.x, record.position.y, stand.z),
        motion: PresenceMotion.idle,
        location: VisitLocation.indoor,
        cellId: pose.roomId,
        yaw: record.yaw,
      );
    } catch (_) {
      // presence 回正失败不阻塞释放/撤权；下一 tick 对账兜底。
    }
  }

  // ---------------------------------------------------------------------------
  // 快照投影（`world.snapshot.objects` / `enterHome.objects`）
  // ---------------------------------------------------------------------------

  /// 某观看者视角的对象全量（≤96；不含占用者身份，仅 `occupiedBySelf`/
  /// `heldBySelf` 布尔标记）。顺序稳定 = 目录顺序。
  Future<List<Map<String, Object?>>> snapshotObjects({
    required String spaceId,
    required String viewerId,
  }) async {
    final rows = await store.readObjects(spaceId);
    final claims = await store.readActiveClaims(spaceId: spaceId);
    final rowById = <String, InteractObjectRow>{
      for (final row in rows) row.objectId: row,
    };
    final claimByResource = <String, InteractClaim>{
      for (final claim in claims) claim.resourceId: claim,
    };
    final out = <Map<String, Object?>>[];
    for (final object in catalog.objects) {
      if (out.length >= 96) break;
      final row = rowById[object.objectId];
      final state = row?.state ?? object.defaultState;
      final revision = row?.revision ?? 0;
      final claim = claimByResource[object.objectId];
      final self = claim != null && claim.holderId == viewerId;
      final json = <String, Object?>{
        'objectId': object.objectId,
        'kind': object.kind,
        'roomId': row?.roomId ?? object.roomId,
        'revision': revision,
        'state': state,
        if (self && state == WorldObjectState.occupied) 'occupiedBySelf': true,
        if (self && state == WorldObjectState.held) 'heldBySelf': true,
      };
      if (object.isMovable) {
        json['x'] = row?.x ?? object.x;
        json['z'] = row?.z ?? object.z;
        json['yaw'] = row?.yaw ?? 0.0;
      }
      out.add(json);
    }
    return out;
  }

  /// 对象/claim 签名：用于 `WorldSyncService` 脏空间判定（lease 续租不改变签名）。
  Future<String> signatureFor(String spaceId) async {
    final rows = await store.readObjects(spaceId);
    final claims = await store.readActiveClaims(spaceId: spaceId);
    rows.sort((a, b) => a.objectId.compareTo(b.objectId));
    claims.sort((a, b) => a.claimId.compareTo(b.claimId));
    final buffer = StringBuffer();
    for (final row in rows) {
      buffer
        ..write('O')
        ..write(row.objectId)
        ..write(':')
        ..write(row.revision)
        ..write(':')
        ..write(row.state)
        ..write(':')
        ..write(row.roomId)
        ..write(':')
        ..write(row.x)
        ..write(',')
        ..write(row.z)
        ..write(',')
        ..write(row.yaw)
        ..write(';');
    }
    for (final claim in claims) {
      buffer
        ..write('C')
        ..write(claim.claimId)
        ..write(':')
        ..write(claim.resourceId)
        ..write(':')
        ..write(claim.holderId)
        ..write(';');
    }
    return buffer.toString();
  }

  void _emit({
    required String spaceId,
    required String kind,
    required String objectId,
    required int objectRevision,
    String? claimId,
    String? reason,
  }) {
    onEvent?.call(
      spaceId: spaceId,
      kind: kind,
      objectId: objectId,
      objectRevision: objectRevision,
      claimId: claimId,
      reason: reason,
    );
  }

  Future<void> _audit({
    required String spaceId,
    required String actorId,
    required String action,
    required String objectId,
    required int objectRevision,
    String? state,
    String? claimId,
    String? reason,
  }) async {
    try {
      await presence.recordInteract(
        spaceId: spaceId,
        actorId: actorId,
        action: action,
        objectId: objectId,
        objectRevision: objectRevision,
        state: state,
        claimId: claimId,
        reason: reason,
      );
    } catch (_) {
      // 审计失败不影响命令结果。
    }
  }
}
