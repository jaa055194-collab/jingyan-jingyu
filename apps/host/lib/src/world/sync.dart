/// v2.1 §5.6 多人实时动作同步：world 推送帧的脏空间扇出 + 幂等动作权威。
///
/// 设计（详见 `research/v2-multiplayer-sync.md` §4/§6）：
/// * **状态流为主、事件为辅**：每空间单调 `seq` 的全量快照（latest-wins）收敛
///   渲染状态；离散事件（动作/门/拜访）只做即时表现提示，丢失由下一帧快照纠正。
/// * **宿主权威**：动作（招手/坐/立/开关门/进房）经 commandId 去重 + 速率闸 +
///   权限校验后落 motion/门状态/室内层级；客户端永不提交权威坐标。
/// * **隐私门禁复用**：快照居民走 `PresenceService.visiblePositions`（indoor 仅
///   主人与有效室内访客）；订阅/事件按 `_canWatch`（街区/自己家/有效拜访）收敛，
///   拜访失效即在下一 tick 剪掉订阅，不泄露存在性（fail-closed）。
/// * **有界**：脏空间才发、每帧居民 ≤32、订阅 ≤13 空间、commandId 去重 LRU、
///   门状态由持久化权威仓库提供（SQLite 时跨重启保留，见 `doors.dart` /
///   `sqlite_doors.dart`；`epoch` 仍随进程变化，客户端整场景重置）。
/// * **R3/W3 门对象版本与延迟关门**：快照 `doors[]` 每项带 `revision`（持久单调
///   对象版本）与可选 `pendingClose`；门路由与 `/world/actions` 共用
///   `DoorControlService`，占用延迟关门并在 tick 自动结算（`door.changed` +
///   新快照）；`door.changed` 只在门对象真实变化时发出，越权留 `door.denied`。
/// * **R3/W2 室内帧**：`subscribeHome`/`enterHome` 先登记订阅、再重放初始全量
///   快照，随后随 250ms tick 以 2–5Hz 扇出室内帧（居民同屏 ≤8、主人与有效室内
///   访客同 seq 同视图）；`frozen`/`frozenSince` 标记宿主离线冻结；切号时清掉
///   同设备其它账号的订阅。
/// * 与 journey/walk 共用 `WorldModule` 的唯一 250ms tick；离线时 presence 冻结，
///   本服务不补造位移。
library;

import 'dart:collection';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../world_frame_sink.dart';
import 'door_control.dart';
import 'doors.dart' show DoorRegistry;
import 'home_sync.dart';
import 'indoor_rules.dart';
import 'interact_actions.dart';
import 'interact_service.dart';
import 'interior_manifest.dart';
import 'presence.dart';
import 'runtime_store.dart';

/// 门状态（内存态权威，首期不建表）。
abstract final class DoorState {
  static const String open = 'open';
  static const String closed = 'closed';
  static const String locked = 'locked';
}

/// 动作类型（固定枚举；未知 kind 一律拒绝）。
abstract final class WorldActionKind {
  static const String wave = 'wave';
  static const String sit = 'sit';
  static const String stand = 'stand';
  static const String doorOpen = 'door.open';
  static const String doorClose = 'door.close';
  static const String knock = 'knock';
  static const String enter = 'enter';
  static const String room = 'room';

  static const Set<String> all = {
    wave, sit, stand, doorOpen, doorClose, knock, enter, room,
  };
}

/// 世界事件类型（固定原因码/动作，绝不带正文）。
abstract final class WorldEventKind {
  static const String action = 'action';
  static const String doorChanged = 'door.changed';
  static const String doorDenied = 'door.denied';
  static const String visitStarted = 'visit.started';
  static const String visitEnded = 'visit.ended';

  /// R3/W5 交互物事件（`actorId` 脱敏为 spaceId，不泄露占用者身份）。
  static const String seatOccupied = InteractEventWire.seatOccupied;
  static const String seatReleased = InteractEventWire.seatReleased;
  static const String objectChanged = InteractEventWire.objectChanged;
}

/// R3/W3 事件原因码（固定枚举；与门状态 wire 值区分：延迟关门时门仍为 open，
/// 但事件 reason 用 [closeDeferred] 让客户端提示「门洞有人，稍后自动关」）。
abstract final class WorldEventReason {
  /// 关门请求因门洞占用被延迟（门保持 open + pendingClose）。
  static const String closeDeferred = 'close_deferred';
}

/// 同步上限（与桥接 presence/批量路由口径一致）。
abstract final class WorldSyncLimits {
  static const int maxWatchSpaces = 13;
  static const int maxCommandIdLength = 64;
  static const int maxDoorIdLength = 64;
  static const int maxCellIdLength = 64;
  static const int maxDedupEntries = 256;
  static const int maxResidentsPerSnapshot = maxWorldResidentsPerSnapshot;

  /// R3/W2 可靠事件重放：每空间保留最近事件条数、最多保留日志的空间数。
  static const int maxEventLogEntries = 64;
  static const int maxEventLogSpaces = 128;

  /// 动作速率闸：相邻两次受理 ≥250ms（≤4Hz），超限 rateLimited。
  static const Duration minActionInterval = Duration(milliseconds: 250);
}

/// 一次动作的受理结果（回给发起客户端做本地确认）。
final class WorldActionResult {
  const WorldActionResult({
    required this.kind,
    required this.spaceId,
    this.motion,
    this.doorId,
    this.doorState,
    this.doorRevision,
    this.pendingClose,
    this.deferred,
    this.cellId,
    this.location,
    this.duplicate = false,
  });

  final String kind;
  final String spaceId;
  final String? motion;
  final String? doorId;
  final String? doorState;

  /// R3/W3：门对象版本（与快照 `doors[].revision` 一致；非门动作缺省）。
  final int? doorRevision;

  /// R3/W3：门处于待关闭（占用延迟关门）状态；门仍为 open。
  final bool? pendingClose;

  /// R3/W3：本次关门请求因门洞占用被延迟（`doorState=open` + `pendingClose=true`）。
  final bool? deferred;
  final String? cellId;
  final String? location;

  /// 命中 commandId 去重时为 true（幂等重放，不产生新副作用）。
  final bool duplicate;

  Map<String, Object?> toJson() => {
        'kind': kind,
        'spaceId': spaceId,
        if (motion != null) 'motion': motion,
        if (doorId != null) 'doorId': doorId,
        if (doorState != null) 'doorState': doorState,
        if (doorRevision != null) 'doorRevision': doorRevision,
        if (pendingClose != null) 'pendingClose': pendingClose,
        if (deferred != null && deferred!) 'deferred': true,
        if (cellId != null) 'cellId': cellId,
        if (location != null) 'location': location,
        'duplicate': duplicate,
      };
}

final class _Watch {
  _Watch(this.accountId, this.deviceId, this.spaceIds);
  final String accountId;
  final String deviceId;
  final Set<String> spaceIds;
}

/// R3/W2 室内帧订阅：一台设备同一时刻只订阅一处室内（进入/切房/切号替换）。
final class _HomeSub {
  String? lastProjection;
  _HomeSub(this.accountId, this.deviceId, this.spaceId);
  final String accountId;
  final String deviceId;
  final String spaceId;
}

/// 多人实时动作同步服务。由 `WorldModule` 持有并接入唯一 250ms tick。
final class WorldSyncService implements WorldSyncPort {
  WorldSyncService({
    required this.presence,
    DoorRegistry? doors,
    DoorControlService? doorControl,
    this.clock = const SystemClock(),
    String? epoch,
    VisitAccessPolicy? policy,
    SpaceRuntimeStore? runtime,
    WorldInteractService? interact,
    this.reconnectWindow = WorldInteractDefaults.visitReconnectWindow,
  }) : _doors = doors ?? DoorRegistry(clock: clock),
       _policy = policy ?? const DefaultVisitAccessPolicy(),
       _runtime = runtime,
       _interact = interact,
       epoch = epoch ?? 'w${clock.now().microsecondsSinceEpoch}' {
    _doorControl =
        doorControl ?? DoorControlService(doors: _doors, presence: presence);
  }

  final PresenceService presence;
  Future<Map<String, Object>?> Function(String viewer, String resident)? roomModel;
  final DoorRegistry _doors;
  late final DoorControlService _doorControl;
  final Clock clock;
  final VisitAccessPolicy _policy;
  final SpaceRuntimeStore? _runtime;
  final WorldInteractService? _interact;

  /// R3/W5 拜访断线重连窗（默认 30s；测试可注入 FakeClock/常量）。
  final Duration reconnectWindow;

  /// R3/W5 撤权联动回调（取消待入室行程等；由 WorldModule 注入）。
  Future<void> Function(String residentId, String hostOwnerId, String reason)?
  onVisitRevoked;

  /// R3/W5 连接代次：`account/device` → 当前代次；账号 → 当前打开的 device 集合。
  final Map<String, int> _controlGen = <String, int>{};
  final Map<String, Set<String>> _openDevices = <String, Set<String>>{};

  /// 宿主进程标识；重启即变化，客户端据此整场景重置（不补造中间轨迹）。
  final String epoch;

  /// 连接开/关触发的异步任务链（runtime 在线计数 + 交互 claim grace）。
  /// 生产 fire-and-forget；测试可 `await sync.pendingConnectionTasks` 收敛。
  Future<void> _connectionTasks = Future<void>.value();
  Future<void> get pendingConnectionTasks => _connectionTasks;
  DateTime? _lastVisitScanAt;

  WorldFrameSink? _sink;
  final Map<String, _Watch> _watch = <String, _Watch>{};
  final Map<String, _HomeSub> _home = <String, _HomeSub>{};
  final Map<String, int> _seq = <String, int>{};
  final Map<String, String> _lastSig = <String, String>{};

  /// R3/W2 可靠事件有界日志（LRU 空间序；每空间按 seq 升序）。
  final LinkedHashMap<String, ListQueue<({int seq, String encoded})>> _eventLog =
      LinkedHashMap<String, ListQueue<({int seq, String encoded})>>();

  /// 每空间已被有界日志淘汰的最早事件 seq（`gap` 判定用；0 表示未淘汰）。
  final Map<String, int> _evictedSeq = <String, int>{};
  final Map<String, DateTime> _lastAction = <String, DateTime>{};
  final LinkedHashMap<String, WorldActionResult> _dedup =
      LinkedHashMap<String, WorldActionResult>();
  int _eventSequence = 0;

  int get watchCount => _watch.length;

  /// 当前室内帧订阅数（诊断/测试用）。
  int get homeSubscriberCount => _home.length;

  @override
  void attachSink(WorldFrameSink sink) => _sink = sink;

  String _key(String accountId, String deviceId) => '$accountId/$deviceId';

  /// 订阅空间/cell（HTTP `POST /world/watch`）。空数组取消订阅。
  ///
  /// 只保留有权看到的空间（街区/自己家/有效拜访）；新订阅立即补一帧全量快照。
  Future<Result<void>> setWatch({
    required String accountId,
    required String deviceId,
    required List<String> spaceIds,
  }) async {
    final String account;
    final String device;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (spaceIds.length > WorldSyncLimits.maxWatchSpaces) {
      return err(FailureCode.invalidArgument, 'too many watched spaces');
    }
    final key = _key(account, device);
    // 切号：同一设备换账号后，清掉旧账号在该设备上的全部订阅，不残留、不跨号投递。
    _dropOtherAccountsOnDevice(account, device);
    if (spaceIds.isEmpty) {
      _watch.remove(key);
      return const Ok<void>(null);
    }
    final allowed = <String>{};
    for (final raw in spaceIds) {
      final String space;
      try {
        space = validateId(raw, kind: 'space');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'bad space id');
      }
      if (await _canWatch(account, space)) allowed.add(space);
    }
    if (allowed.isEmpty) {
      _watch.remove(key);
      return const Ok<void>(null);
    }
    _watch[key] = _Watch(account, device, allowed);
    // 新订阅立即补全量快照（断线重连/首次进入都走这里）。
    for (final space in allowed) {
      _lastSig.remove(space);
    }
    await _fanoutSpaces(allowed, force: true);
    return const Ok<void>(null);
  }

  void clearWatch({required String accountId, required String deviceId}) {
    final key = _key(accountId, deviceId);
    _watch.remove(key);
    _home.remove(key);
  }

  static String _connKey(String accountId, String deviceId) =>
      '$accountId/$deviceId';

  /// R3/W5 当前连接代次（HTTP 交互命令绑定的 controlGen；未连接为 0）。
  int currentControlGen(String accountId, String deviceId) =>
      _controlGen[_connKey(accountId, deviceId)] ?? 0;

  /// R3/W5：该账号当前是否还有打开的（已就绪）连接；重连窗恢复的前置条件。
  bool hasOpenConnection(String accountId) =>
      _openDevices[accountId]?.isNotEmpty ?? false;

  /// 连接建立时由 StreamHub 调用：分配/递增连接代次并绑定订阅/控制动作；
  /// 刷新主人运行态在线计数；通知交互服务撤旧租约（新控制会话先撤旧租约）。
  @override
  int onConnectionOpened({
    required String accountId,
    required String deviceId,
  }) {
    final key = _connKey(accountId, deviceId);
    final gen = (_controlGen[key] ?? 0) + 1;
    _controlGen[key] = gen;
    _openDevices.putIfAbsent(accountId, () => <String>{}).add(deviceId);
    final runtime = _runtime;
    final interact = _interact;
    if (runtime != null || interact != null) {
      _connectionTasks = _connectionTasks.then((_) async {
        try {
          if (runtime != null) {
            final now = clock.now().toUtc();
            final spaceId = await presence.homeSpaceOf(accountId) ?? accountId;
            await runtime.ownerConnectionOpened(spaceId: spaceId, now: now);
          }
        } catch (_) {
          // 在线计数失败不阻塞连接。
        }
        try {
          await interact?.onControlOpened(
            accountId: accountId,
            deviceId: deviceId,
            controlGen: gen,
          );
        } catch (_) {
          // 旧租约撤销失败：租约 TTL 兜底。
        }
      });
    }
    return gen;
  }

  /// 连接关闭时由 StreamHub 调用（带该连接的控制代次）：
  /// * 先比代次：仅当前代次才清订阅/输入/释放/回正（旧关闭不得清新会话）；
  /// * 交互服务立即释放该账号+设备当前代次的座位与手持（无 grace）；
  /// * 最后一条有效访客连接断开 → 拜访暂停 30s（保留 visitId 与容量名额、隐藏
  ///   离线人、撤订阅；暂停期间不授予访问，重连恢复原会话）。
  @override
  void onConnectionClosed({
    required String accountId,
    required String deviceId,
    int? controlGen,
  }) {
    final key = _connKey(accountId, deviceId);
    final current = _controlGen[key] ?? 0;
    if (controlGen != null && controlGen != current) {
      return; // 旧连接关闭/迟到回调：影响 0 行、不清新订阅。
    }
    clearWatch(accountId: accountId, deviceId: deviceId);
    final devices = _openDevices[accountId];
    devices?.remove(deviceId);
    final lastDevice = devices == null || devices.isEmpty;
    if (devices != null && devices.isEmpty) _openDevices.remove(accountId);
    final runtime = _runtime;
    final interact = _interact;
    _connectionTasks = _connectionTasks.then((_) async {
      try {
        if (runtime != null) {
          final now = clock.now().toUtc();
          final spaceId = await presence.homeSpaceOf(accountId) ?? accountId;
          await runtime.ownerConnectionClosed(spaceId: spaceId, now: now);
        }
      } catch (_) {
        // 在线计数失败不影响断线处理。
      }
      try {
        await interact?.onConnectionClosed(
          accountId: accountId,
          deviceId: deviceId,
          controlGen: current,
        );
      } catch (_) {
        // 交互释放失败：由租约 TTL/tick 兜底。
      }
      if (!lastDevice) return;
      try {
        final paused = await presence.pauseVisitsForDisconnect(
          visitorId: accountId,
          now: clock.now().toUtc(),
          pauseWindow: reconnectWindow,
        );
        for (final visit in paused) {
          final hostSpace =
              await presence.homeSpaceOf(visit.hostOwnerId) ??
              visit.hostOwnerId;
          await _fanoutSpaces(<String>{hostSpace}, force: true);
        }
      } catch (_) {
        // 暂停失败：tick 过期扫描兜底。
      }
    });
  }

  /// R3/W5：拜访超时/拉黑撤权扫描（tick 节流 ≤1s）。
  ///
  /// * 过期拜访：`timed_out` + `ended_reason='visit_expired'`，访客回家，释放
  ///   claims，发 `visit.ended`（reason `visit_timed_out`）+ 撤权终止帧；
  /// * 拉黑拜访：`ended` + `ended_reason='blocked'`，释放 claims，发终止帧
  ///   reason `blocked`。
  Future<void> _scanVisits() async {
    final now = clock.now().toUtc();
    final last = _lastVisitScanAt;
    if (last != null &&
        now.difference(last) < const Duration(milliseconds: 500)) {
      return;
    }
    _lastVisitScanAt = now;
    List<VisitSession> expired;
    List<VisitSession> blocked;
    try {
      expired = await presence.expiredActiveVisits(now: now);
      blocked = await presence.blockedActiveVisits();
    } catch (_) {
      return;
    }
    for (final visit in expired) {
      try {
        final pausedExpired =
            visit.pausedUntil != null &&
            !visit.pausedUntil!.isAfter(clock.now().toUtc());
        final ended = await presence.timeoutVisit(
          visit.visitId,
          endedReason: pausedExpired ? 'disconnect_timeout' : 'visit_expired',
        );
        if (ended.isErr) continue;
        await _finishRevokedVisit(
          visit: visit,
          reason: WorldRevokeReason.visitTimedOut,
        );
      } catch (_) {
        // 单条失败下一 tick 继续（仍 active 且已过期）。
      }
    }
    for (final visit in blocked) {
      try {
        final ended = await presence.endVisit(
          visit.visitId,
          endedReason: 'blocked',
        );
        if (ended.isErr) continue;
        await _finishRevokedVisit(
          visit: visit,
          reason: WorldRevokeReason.blocked,
        );
      } catch (_) {
        // 同上。
      }
    }
  }

  Future<void> _finishRevokedVisit({
    required VisitSession visit,
    required String reason,
  }) async {
    final hostSpace =
        await presence.homeSpaceOf(visit.hostOwnerId) ?? visit.hostOwnerId;
    // 先取消待入室行程（撤权立即阻断），再释放访客在该空间的 claim（对象事件
    // 随后），最后发 visit.ended + 撤权终止帧。
    try {
      await onVisitRevoked?.call(
        visit.visitorId,
        visit.hostOwnerId,
        reason,
      );
    } catch (_) {
      // 行程取消失败不阻塞撤权。
    }
    try {
      await _interact?.onVisitEnded(
        spaceId: hostSpace,
        visitorId: visit.visitorId,
        reason: reason,
      );
    } catch (_) {
      // 释放失败由交互 tick 对账兜底；撤权仍继续。
    }
    await onVisitEnded(
      spaceId: hostSpace,
      visitorId: visit.visitorId,
      visitId: visit.visitId,
      hostOwnerId: visit.hostOwnerId,
      reason: reason,
    );
  }

  /// 由 WorldModule 的 250ms tick 调用（单飞守卫在调用方）。
  Future<void> tick() async {
    // R3/W5：先做拜访超时/拉黑扫描（节流），撤权立即剪订阅/发终止帧。
    await _scanVisits();
    // R3/W3：先结算延迟关门（即使当前没有任何订阅者，宿主权威也要落库/发事件；
    // 有订阅者时随后由本 tick 的扇出带新快照收敛）。
    await _settlePendingDoors();
    if (_sink == null || (_watch.isEmpty && _home.isEmpty)) return;
    final revokedBySpace =
        <String, List<({bool home, String accountId, String deviceId})>>{};
    void revoke(String space, bool home, String account, String device) {
      revokedBySpace
          .putIfAbsent(
            space,
            () => <({bool home, String accountId, String deviceId})>[],
          )
          .add((home: home, accountId: account, deviceId: device));
    }

    // 拜访失效剪订阅：非街区/非自己家的空间必须仍持有效拜访（拉黑 fail-closed）。
    for (final watch in _watch.values.toList(growable: false)) {
      for (final space in watch.spaceIds.toList(growable: false)) {
        if (space == 'street' || space == watch.accountId) continue;
        if (await _canWatch(watch.accountId, space)) continue;
        watch.spaceIds.remove(space);
        revoke(space, false, watch.accountId, watch.deviceId);
      }
      if (watch.spaceIds.isEmpty) {
        _watch.remove(_key(watch.accountId, watch.deviceId));
      }
    }
    // 室内订阅安全网：失去主人/有效 indoor 拜访即剪掉并通知终止（显式撤权的
    // 即时通知由 onVisitEnded 负责；这里兜底停帧清内景，不向无权连接继续扇出）。
    final homeRevoked = <String>{};
    for (final entry in _home.entries.toList(growable: false)) {
      final sub = entry.value;
      if (await _canAccessHome(sub.accountId, sub.spaceId)) continue;
      _home.remove(entry.key);
      homeRevoked.add('${sub.spaceId}/${sub.accountId}/${sub.deviceId}');
      revoke(sub.spaceId, true, sub.accountId, sub.deviceId);
    }
    if (revokedBySpace.isNotEmpty) {
      final now = clock.now().toUtc();
      for (final entry in revokedBySpace.entries) {
        final seq = _nextSeq(entry.key);
        for (final sub in entry.value) {
          if (!sub.home &&
              homeRevoked.contains(
                '${entry.key}/${sub.accountId}/${sub.deviceId}',
              )) {
            continue;
          }
          _sink?.deliverWorldFrame(
            accountId: sub.accountId,
            deviceId: sub.deviceId,
            encoded: encodeFrame(
              _revokedFrame(
                spaceId: entry.key,
                seq: seq,
                now: now,
                home: sub.home,
                reason: WorldRevokeReason.accessRevoked,
              ),
            ),
          );
        }
      }
    }
    final spaces = <String>{};
    for (final watch in _watch.values) {
      spaces.addAll(watch.spaceIds);
    }
    for (final sub in _home.values) {
      spaces.add(sub.spaceId);
    }
    await _fanoutSpaces(spaces, force: false);
  }

  /// R3/W2 室内帧订阅：**先登记订阅，再重放初始全量快照**，随后随 250ms tick
  /// 以 2–5Hz 扇出增量帧；返回回执（seq/epoch/frozen/游标续传状态）。
  ///
  /// * 只有主人或持有效 **indoor** 拜访的访客可订阅（fail-closed，不泄露存在性）；
  /// * `afterSeq`/`epoch` 用于晚入/重连续传：仅同 epoch 下按 seq 升序重放游标
  ///   之后的事件；epoch 不符或游标超前时 `reset=true`，以本次全量快照重建；
  /// * 同一设备切号时清掉其它账号的订阅（不跨账号投递/残留）。
  Future<Result<HomeSubscriptionReceipt>> subscribeHome({
    required String accountId,
    required String deviceId,
    required String spaceId,
    int? afterSeq,
    String? epoch,
  }) async {
    final String account;
    final String device;
    final String space;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (afterSeq != null && afterSeq < 0) {
      return err(FailureCode.invalidArgument, 'bad afterSeq');
    }
    if (epoch != null && (epoch.isEmpty || epoch.length > 64)) {
      return err(FailureCode.invalidArgument, 'bad epoch');
    }
    if (!await _canAccessHome(account, space)) {
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    final key = _key(account, device);
    _dropOtherAccountsOnDevice(account, device);
    // 该空间是否已有其它订阅者（它们可能还在等一个脏帧；新订阅者不应吞掉它）。
    final othersListening = _watch.values.any(
          (watch) => watch.spaceIds.contains(space) && watch.deviceId != device,
        ) ||
        _home.values.any(
          (sub) => sub.spaceId == space && _key(sub.accountId, sub.deviceId) != key,
        );
    // 先订阅：此后该空间的任何变化都会进入本设备的扇出集合（不会漏掉
    // 快照重放与后续增量帧之间的事件）。
    final sub = _HomeSub(account, device, space);
    _home[key] = sub;
    final now = clock.now().toUtc();
    final seq = _nextSeq(space);
    final online = presence.isOnline;
    final frozenSince = online
        ? null
        : (presence.frozenSince ?? now).millisecondsSinceEpoch;
    final doorsMap = _doorSignature(space);
    final doorsJson = _doorsJson(space);
    // 构建前后各取一次原始状态签名：仅当快照构建期间状态未变（且没有其它
    // seq 被分配）时，才把本快照记为「已发布」，避免并发变化被签名缓存吞掉。
    final rawBefore = await presence.positions(space);
    final objectsSigBefore = await _objectSig(space);
    final sigBefore = rawBefore.isOk
        ? _signature(
            rawBefore.value,
            doorsMap,
            frozen: !online,
            frozenSince: frozenSince,
            objects: objectsSigBefore,
          )
        : null;
    final frame = await _buildFrame(
      viewerId: account,
      spaceId: space,
      seq: seq,
      now: now,
      home: true,
      doorsJson: doorsJson,
      frozen: !online,
      frozenSince: frozenSince,
    );
    if (frame == null) {
      _home.remove(key);
      return err(FailureCode.internal, 'home snapshot unavailable');
    }
    // 构建期间可能已被撤权（结束拜访/撤销邀请/切号）：订阅身份不再当前则
    // 丢弃在途快照、不重放、不再发帧（避免撤权后仍收到内景快照的竞态）。
    if (!identical(_home[key], sub)) {
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    // 订阅已登记 → 重放初始全量快照（内部状态已含此前所有变化）。
    _sink?.deliverWorldFrame(
      accountId: account,
      deviceId: device,
      encoded: encodeFrame(frame),
    );
    sub.lastProjection = jsonEncode(frame.residents);
    // 本次快照已反映当前状态，且构建期间状态未变、无其它 seq 插入、此前无人
    // 等待脏帧（或旧签名即为当前状态）：记为已发布，避免下一 tick 无变化重复
    // 发帧；否则保留脏标记让其它订阅者/本订阅者在下一 tick 收到更新。
    final rawAfter = await presence.positions(space);
    if (!identical(_home[key], sub)) {
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    if (sigBefore != null && rawAfter.isOk && (_seq[space] ?? 0) == seq) {
      final sigAfter = _signature(
        rawAfter.value,
        doorsMap,
        frozen: !online,
        frozenSince: frozenSince,
        objects: await _objectSig(space),
      );
      if (sigBefore == sigAfter &&
          (!othersListening || _lastSig[space] == sigAfter)) {
        _lastSig[space] = sigAfter;
      }
    }
    // 先订阅后快照重放完成：全量快照(S) 已先于增量事件下发；此处按游标补发
    // `afterSeq < seq <= S` 的可靠事件（按 seq 升序，与实时帧不重复）。
    final mismatchEpoch = epoch != null && epoch != this.epoch;
    final ahead = afterSeq != null && afterSeq > seq;
    final reset = mismatchEpoch || ahead;
    var replayed = 0;
    var gap = false;
    if (!reset && afterSeq != null) {
      final evictedThrough = _evictedSeq[space] ?? 0;
      if (afterSeq < evictedThrough) gap = true;
      final log = _eventLog[space];
      final sink = _sink;
      if (log != null && sink != null) {
        for (final entry in log) {
          if (entry.seq <= afterSeq || entry.seq > seq) continue;
          sink.deliverWorldFrame(
            accountId: account,
            deviceId: device,
            encoded: entry.encoded,
          );
          replayed += 1;
        }
      }
    }
    return Ok(HomeSubscriptionReceipt(
      spaceId: space,
      epoch: this.epoch,
      seq: seq,
      tServer: now.millisecondsSinceEpoch,
      reset: reset,
      replayed: replayed,
      gap: gap,
      frozen: !online,
      frozenSince: frozenSince,
    ));
  }

  /// R3/W2 撤权即时生效：拜访结束/超时/邀请撤销后由 `WorldModule` 调用。
  ///
  /// 同一空间单调 seq 上的顺序：
  /// 1. `visit.ended` 事件（含 epoch/visitId/原因码）→ 当前全部订阅者（含被撤访客）；
  /// 2. 立即移出被撤访客的室内订阅与该空间的 watch 关注（此后不再有帧）；
  /// 3. 立即向其余订阅者发布最新全量快照（主人马上看到访客离开，不等 tick）；
  /// 4. 向被撤访客投递终止帧（`full=true`、空内景、`revoked=true`、原因码）。
  ///
  /// 即使非法调用（空/超长 reason）也不静默放行：直接拒绝（不产生任何帧）。
  Future<void> onVisitEnded({
    required String spaceId,
    required String visitorId,
    required String visitId,
    String? hostOwnerId,
    required String reason,
  }) async {
    if (reason.isEmpty || reason.length > maxWorldSnapshotReasonLength) return;
    final now = clock.now().toUtc();
    // 1) 事件：仍投递给被撤访客（收尾提示）；随后终止帧清内景。
    _emitEvent(
      spaceId: spaceId,
      kind: WorldEventKind.visitEnded,
      actorId: visitorId,
      targetId: hostOwnerId,
      visitId: visitId,
      reason: reason,
    );
    // 2) 移出被撤访客的订阅（室内 + watch 该空间）。
    final revoked = <({bool home, String accountId, String deviceId})>[];
    final homeKeys = <String>{};
    for (final entry in _home.entries.toList(growable: false)) {
      final sub = entry.value;
      if (sub.accountId != visitorId || sub.spaceId != spaceId) continue;
      _home.remove(entry.key);
      homeKeys.add('${sub.accountId}/${sub.deviceId}');
      revoked.add(
        (home: true, accountId: sub.accountId, deviceId: sub.deviceId),
      );
    }
    for (final entry in _watch.entries.toList(growable: false)) {
      final watch = entry.value;
      if (watch.accountId != visitorId || !watch.spaceIds.contains(spaceId)) {
        continue;
      }
      watch.spaceIds.remove(spaceId);
      if (watch.spaceIds.isEmpty) _watch.remove(entry.key);
      if (homeKeys.contains('${watch.accountId}/${watch.deviceId}')) continue;
      revoked.add(
        (home: false, accountId: watch.accountId, deviceId: watch.deviceId),
      );
    }
    // 3) 其余订阅者立即拿到最新全量（访客已由 presence 移出该空间；不等 tick）。
    await _fanoutSpaces(<String>{spaceId}, force: true);
    // 4) 被撤访客：终止帧后停止该空间帧。
    if (revoked.isNotEmpty) {
      final seq = _nextSeq(spaceId);
      for (final sub in revoked) {
        _sink?.deliverWorldFrame(
          accountId: sub.accountId,
          deviceId: sub.deviceId,
          encoded: encodeFrame(
            _revokedFrame(
              spaceId: spaceId,
              seq: seq,
              now: now,
              home: sub.home,
              reason: reason,
            ),
          ),
        );
      }
    }
  }

  /// 撤权终止帧：全量、空内景、`revoked=true` + 固定原因码；其 seq 大于此前的
  /// 更新帧，客户端据此清内景并停止该空间帧。
  WorldSnapshotFrame _revokedFrame({
    required String spaceId,
    required int seq,
    required DateTime now,
    required bool home,
    required String reason,
  }) =>
      WorldSnapshotFrame(
        id: 'ws-$spaceId-$seq',
        at: now,
        spaceId: spaceId,
        epoch: epoch,
        seq: seq,
        tServer: now.millisecondsSinceEpoch,
        full: true,
        residents: const <Map<String, Object?>>[],
        doors: const <Map<String, Object?>>[],
        visits: const <Map<String, Object?>>[],
        home: home,
        revoked: true,
        reason: reason,
      );

  /// 可靠事件有界日志：每空间保留最近 [WorldSyncLimits.maxEventLogEntries] 条，
  /// 空间数上限 [WorldSyncLimits.maxEventLogSpaces]（LRU）。被淘汰的最早 seq
  /// 记入 `_evictedSeq`，供游标续传判定 `gap`（快照仍权威，事件只是表现提示）。
  void _appendEventLog(String spaceId, int seq, String encoded) {
    var log = _eventLog.remove(spaceId);
    if (log == null) {
      log = ListQueue<({int seq, String encoded})>();
      if (_eventLog.length >= WorldSyncLimits.maxEventLogSpaces) {
        final oldestKey = _eventLog.keys.first;
        final oldest = _eventLog.remove(oldestKey);
        if (oldest != null && oldest.isNotEmpty) {
          _evictedSeq[oldestKey] = oldest.last.seq;
        }
      }
    }
    log.addLast((seq: seq, encoded: encoded));
    while (log.length > WorldSyncLimits.maxEventLogEntries) {
      _evictedSeq[spaceId] = log.removeFirst().seq;
    }
    _eventLog[spaceId] = log;
  }

  /// R3/W3：结算 `pendingClose` 门（占用清空 → closed），逐门写审计 + 发
  /// `door.changed` 事件并让该空间下一帧重发快照；仍被占用则继续等待。
  Future<void> _settlePendingDoors() async {
    final closed = await _doorControl.settlePending();
    for (final auto in closed) {
      final actor = auto.requestedBy ?? auto.spaceId;
      await presence.recordDoorChanged(
        spaceId: auto.spaceId,
        residentId: actor,
        doorId: auto.doorId,
        state: auto.state.status.wire,
        revision: auto.state.revision,
      );
      _emitEvent(
        spaceId: auto.spaceId,
        kind: WorldEventKind.doorChanged,
        actorId: actor,
        doorId: auto.doorId,
        reason: auto.state.status.wire,
      );
      _lastSig.remove(auto.spaceId);
    }
  }

  /// R3/W3：门路由拒绝（owner/室内访客校验失败）也进事件流，与 `/world/actions`
  /// 的 `door.denied` 同口径；审计由路由层写（避免重复）。
  void recordDoorDenied({
    required String spaceId,
    required String actorId,
    required String doorId,
    String reason = 'door_locked',
  }) {
    _emitEvent(
      spaceId: spaceId,
      kind: WorldEventKind.doorDenied,
      actorId: actorId,
      doorId: doorId,
      reason: reason,
    );
  }

  /// R3/W3：门路由（`POST /world/spaces/{spaceId}/doors/{doorId}`）写成功后通知
  /// 同步服务：发 `door.changed` 事件并让下一帧快照携带新门对象版本/占用延迟
  /// 状态（与 `/world/actions` 同一事件/快照口径）。调用方负责只在真实变化时
  /// 调用（与审计 `recordDoorChanged` 一致）。
  void notifyDoorChanged({
    required String spaceId,
    required String actorId,
    required String doorId,
    required String state,
    int? revision,
    bool deferred = false,
  }) {
    _emitEvent(
      spaceId: spaceId,
      kind: WorldEventKind.doorChanged,
      actorId: actorId,
      doorId: doorId,
      reason: deferred ? WorldEventReason.closeDeferred : state,
    );
    _lastSig.remove(spaceId);
  }

  /// 快照 `doors[]` 投影：保留既有 `doorId/state`，追加对象版本 `revision` 与
  /// 可选 `pendingClose`（仅延迟关门时为 true）。
  List<Map<String, Object?>> _doorsJson(String spaceId) => [
    for (final door in _doors.list(spaceId))
      {
        'doorId': door.doorId,
        'state': door.status.wire,
        'revision': door.revision,
        if (door.pendingClose) 'pendingClose': true,
      },
  ];

  /// 门状态签名（含 revision/pendingClose）：任一变化都会触发新快照。
  Map<String, String> _doorSignature(String spaceId) => {
    for (final door in _doors.list(spaceId))
      door.doorId:
          '${door.status.wire}/${door.revision}/${door.pendingClose ? 1 : 0}',
  };

  Future<void> _fanoutSpaces(Set<String> spaces, {required bool force}) async {
    final sink = _sink;
    if (sink == null) return;
    for (final space in spaces) {
      final raw = await presence.positions(space);
      if (raw.isErr) continue;
      final doors = _doorSignature(space);
      final doorsJson = _doorsJson(space);
      final objectsSig = await _objectSig(space);
      final online = presence.isOnline;
      final frozenSince = online
          ? null
          : (presence.frozenSince ?? clock.now().toUtc())
              .millisecondsSinceEpoch;
      final sig = _signature(
        raw.value,
        doors,
        frozen: !online,
        frozenSince: frozenSince,
        objects: objectsSig,
      );
      final unchanged = !force && sig == _lastSig[space];
      if (unchanged && (roomModel == null || !_home.values.any((s) => s.spaceId == space))) continue;
      _lastSig[space] = sig;
      final seq = _nextSeq(space);
      final now = clock.now().toUtc();
      final homeKeysForSpace = <String>{
        for (final entry in _home.entries)
          if (entry.value.spaceId == space) entry.key,
      };
      // 室内帧订阅者：每订阅者按隐私门禁取可见居民，再走与观看者无关的投影
      //（同屏 ≤8、同一 seq/门状态 → 主人与有效室内访客视图一致）。
      for (final entry in _home.entries.toList(growable: false)) {
        final sub = entry.value;
        if (sub.spaceId != space) continue;
        if (!await _canAccessHome(sub.accountId, space)) continue;
        final frame = await _buildFrame(
          viewerId: sub.accountId,
          spaceId: space,
          seq: seq,
          now: now,
          home: true,
          doorsJson: doorsJson,
          frozen: !online,
          frozenSince: frozenSince,
        );
        if (frame == null) continue;
        // 构建期间订阅可能已被撤权/替换（onVisitEnded 会先发终止帧）：不再向
        // 已失效的订阅投递内景快照。
        if (!identical(_home[entry.key], sub)) continue;
        final projection = jsonEncode(frame.residents);
        if (unchanged && projection == sub.lastProjection) continue;
        sub.lastProjection = projection;
        sink.deliverWorldFrame(
          accountId: sub.accountId,
          deviceId: sub.deviceId,
          encoded: encodeFrame(frame),
        );
      }
      if (unchanged) continue;
      for (final entry in _watch.entries.toList(growable: false)) {
        final watch = entry.value;
        if (!watch.spaceIds.contains(space)) continue;
        // 同一设备已订阅该空间室内帧时只发室内帧，避免同 seq 双份不同语义帧。
        if (homeKeysForSpace.contains(entry.key)) continue;
        final frame = await _buildFrame(
          viewerId: watch.accountId,
          spaceId: space,
          seq: seq,
          now: now,
          home: false,
          doorsJson: doorsJson,
          frozen: !online,
          frozenSince: frozenSince,
        );
        if (frame == null) continue;
        // 构建期间 watch 订阅可能已被撤权/替换：失效订阅不再投递。
        if (!identical(_watch[entry.key], watch) ||
            !watch.spaceIds.contains(space)) {
          continue;
        }
        sink.deliverWorldFrame(
          accountId: watch.accountId,
          deviceId: watch.deviceId,
          encoded: encodeFrame(frame),
        );
      }
    }
  }

  /// 构建某观看者在该空间的一帧全量快照（室内/街区共用；`home=true` 时按
  /// 同屏 ≤8 的视图无关投影收敛居民）。
  Future<WorldSnapshotFrame?> _buildFrame({
    required String viewerId,
    required String spaceId,
    required int seq,
    required DateTime now,
    required bool home,
    required List<Map<String, Object?>> doorsJson,
    required bool frozen,
    int? frozenSince,
  }) async {
    final visible = await presence.visiblePositions(
      viewerId: viewerId,
      spaceId: spaceId,
    );
    if (visible.isErr) return null;
    final viewerVisit = await presence.activeVisitInSpace(
      visitorId: viewerId,
      spaceId: spaceId,
    );
    final residents = home
        ? selectHomeResidents(visible.value, spaceId: spaceId)
            .map((record) => record.toJson())
            .toList(growable: false)
        : visible.value
            .take(WorldSyncLimits.maxResidentsPerSnapshot)
            .map((record) => record.toJson())
            .toList(growable: false);
    final project = roomModel;
    if (home && project != null) {
      for (final resident in residents) {
        final id = resident['residentId'] as String;
        if (id == viewerId) continue;
        try {
          final model = await project(viewerId, id);
          if (model != null) resident['publicVrm'] = model;
        } catch (_) {
          // Full snapshots clear the previous reference on lookup failure.
        }
      }
    }
    final objects = await _objectsJson(viewerId: viewerId, spaceId: spaceId);
    final generation = _runtime == null ? null : await _generationOf(spaceId);
    return WorldSnapshotFrame(
      id: 'ws-$spaceId-$seq',
      at: now,
      spaceId: spaceId,
      epoch: epoch,
      seq: seq,
      tServer: now.millisecondsSinceEpoch,
      residents: residents,
      doors: doorsJson,
      visits: [if (viewerVisit != null) viewerVisit.toJson()],
      home: home,
      frozen: frozen,
      frozenSince: frozen ? frozenSince : null,
      objects: objects,
      generation: generation,
    );
  }

  /// 对象投影（`world.snapshot.objects`；按观看者计算 `occupiedBySelf`/
  /// `heldBySelf`，绝不含占用者身份）。
  Future<List<Map<String, Object?>>> _objectsJson({
    required String viewerId,
    required String spaceId,
  }) async {
    final interact = _interact;
    if (interact == null) return const <Map<String, Object?>>[];
    try {
      return await interact.snapshotObjects(
        spaceId: spaceId,
        viewerId: viewerId,
      );
    } catch (_) {
      return const <Map<String, Object?>>[];
    }
  }

  Future<String> _objectSig(String spaceId) async {
    final interact = _interact;
    if (interact == null) return '';
    try {
      return await interact.signatureFor(spaceId);
    } catch (_) {
      return '';
    }
  }

  Future<int> _generationOf(String spaceId) async {
    final runtime = _runtime;
    if (runtime == null) return 0;
    try {
      return await runtime.generation(spaceId);
    } catch (_) {
      return 0;
    }
  }

  /// 拉黑 fail-closed：任一方向拉黑即视为不可访问；策略异常按拉黑处理。
  Future<bool> _blockedPair(String accountId, String spaceId) async {
    try {
      return await _policy.isBlocked(accountId, spaceId) ||
          await _policy.isBlocked(spaceId, accountId);
    } catch (_) {
      return true;
    }
  }

  int _nextSeq(String space) {
    final seq = (_seq[space] ?? 0) + 1;
    _seq[space] = seq;
    return seq;
  }

  /// 室内订阅权限：空间主人（自己家）或持有效 **indoor** 拜访且未被拉黑的访客。
  Future<bool> _canAccessHome(String accountId, String spaceId) async {
    try {
      if (spaceId == accountId) return true;
      if (await presence.homeSpaceOf(accountId) == spaceId) return true;
      if (await _blockedPair(accountId, spaceId)) return false;
      final visit = await presence.activeVisitInSpace(
        visitorId: accountId,
        spaceId: spaceId,
      );
      return visit != null && visit.location == VisitLocation.indoor;
    } catch (_) {
      return false;
    }
  }

  /// 切号：同一设备上其它账号的 watch / 室内订阅全部清掉（不跨账号残留）。
  void _dropOtherAccountsOnDevice(String accountId, String deviceId) {
    _watch.removeWhere(
      (_, watch) => watch.deviceId == deviceId && watch.accountId != accountId,
    );
    _home.removeWhere(
      (_, sub) => sub.deviceId == deviceId && sub.accountId != accountId,
    );
  }

  /// 受理一次幂等动作。拒绝返回固定失败码；越权门动作留 `door.denied` 事件。
  ///
  /// R3/W3：[expectedRevision] 仅用于门动作（可选 CAS，比较门对象 revision；
  /// 不匹配返回 conflict）；其他动作忽略。
  Future<Result<WorldActionResult>> applyAction({
    required String accountId,
    required String deviceId,
    required String commandId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
    int? expectedRevision,
  }) async {
    final String account;
    final String device;
    try {
      account = validateId(accountId, kind: 'owner');
      device = validateId(deviceId, kind: 'device');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad id');
    }
    if (commandId.isEmpty ||
        commandId.length > WorldSyncLimits.maxCommandIdLength) {
      return err(FailureCode.invalidArgument, 'bad command id');
    }
    if (!WorldActionKind.all.contains(kind)) {
      return err(FailureCode.invalidArgument, 'unknown action kind');
    }
    final dedupKey = '${_key(account, device)}/$commandId';
    final cached = _dedup[dedupKey];
    if (cached != null) {
      return Ok(WorldActionResult(
        kind: cached.kind,
        spaceId: cached.spaceId,
        motion: cached.motion,
        doorId: cached.doorId,
        doorState: cached.doorState,
        doorRevision: cached.doorRevision,
        pendingClose: cached.pendingClose,
        deferred: cached.deferred,
        cellId: cached.cellId,
        location: cached.location,
        duplicate: true,
      ));
    }
    final now = clock.now().toUtc();
    final last = _lastAction[account];
    if (last != null &&
        now.difference(last) < WorldSyncLimits.minActionInterval) {
      return err(FailureCode.rateLimited, 'action exceeds rate limit');
    }

    final result = await _apply(
      accountId: account,
      kind: kind,
      spaceId: spaceId,
      targetId: targetId,
      cellId: cellId,
      expectedRevision: expectedRevision,
    );
    if (result.isOk) {
      _lastAction[account] = now;
      _dedup[dedupKey] = result.value;
      if (_dedup.length > WorldSyncLimits.maxDedupEntries) {
        _dedup.remove(_dedup.keys.first);
      }
    }
    return result;
  }

  Future<Result<WorldActionResult>> _apply({
    required String accountId,
    required String kind,
    String? spaceId,
    String? targetId,
    String? cellId,
    int? expectedRevision,
  }) async {
    switch (kind) {
      case WorldActionKind.wave:
      case WorldActionKind.sit:
      case WorldActionKind.stand:
        return _motionAction(accountId, kind);
      case WorldActionKind.doorOpen:
      case WorldActionKind.doorClose:
        return _doorAction(
          accountId,
          kind,
          spaceId,
          targetId,
          expectedRevision,
        );
      case WorldActionKind.knock:
        return _knockAction(accountId, spaceId);
      case WorldActionKind.enter:
      case WorldActionKind.room:
        return _roomAction(accountId, kind, spaceId, cellId);
      default:
        return err(FailureCode.invalidArgument, 'unknown action kind');
    }
  }

  Future<Result<WorldActionResult>> _motionAction(
      String accountId, String kind) async {
    final current = await presence.record(accountId);
    if (current.isErr) {
      final registered = await presence.registerResident(
        residentId: accountId,
        homeSpaceId: accountId,
      );
      if (registered.isErr) return Err(registered.failureOrNull!);
    }
    final record = (await presence.record(accountId)).valueOrNull;
    if (record == null) return err(FailureCode.notFound, 'resident not found');
    final motion = switch (kind) {
      WorldActionKind.wave => PresenceMotion.wave,
      WorldActionKind.sit => PresenceMotion.sit,
      _ => PresenceMotion.idle,
    };
    final moved = await presence.move(
      residentId: accountId,
      spaceId: record.spaceId,
      position: record.position,
      motion: motion,
      location: record.location,
      cellId: record.cellId,
      yaw: record.yaw,
    );
    if (moved.isErr) return Err(moved.failureOrNull!);
    _emitEvent(
      spaceId: record.spaceId,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: kind,
    );
    _lastSig.remove(record.spaceId);
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: record.spaceId,
      motion: motion.wire,
    ));
  }

  Future<Result<WorldActionResult>> _doorAction(
    String accountId,
    String kind,
    String? spaceId,
    String? targetId,
    int? expectedRevision,
  ) async {
    if (spaceId == null || targetId == null) {
      return err(FailureCode.invalidArgument, 'door action needs spaceId/targetId');
    }
    final String space;
    final String door;
    try {
      space = validateId(spaceId, kind: 'space');
      door = validateId(targetId, kind: 'door');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad door id');
    }
    if (door.length > WorldSyncLimits.maxDoorIdLength) {
      return err(FailureCode.invalidArgument, 'door id too long');
    }
    // R3/W3：门权限 = 主人（自己家）或有效 indoor 访客；yard 访客不能开关门。
    if (!await _canAccessHome(accountId, space)) {
      _emitEvent(
        spaceId: space,
        kind: WorldEventKind.doorDenied,
        actorId: accountId,
        doorId: door,
        reason: 'door_locked',
      );
      await presence.recordDoorDenied(
        spaceId: space,
        residentId: accountId,
        doorId: door,
        reason: 'door_locked',
      );
      await presence.recordWalkDenied(
        residentId: accountId,
        spaceId: space,
        reason: 'door_locked',
      );
      return err(FailureCode.forbidden, 'door_locked');
    }
    final outcome = await _doorControl.set(
      spaceId: space,
      doorId: door,
      open: kind == WorldActionKind.doorOpen,
      expectedRevision: expectedRevision,
      actorId: accountId,
    );
    if (outcome.conflict) {
      return err(FailureCode.conflict, 'door revision mismatch');
    }
    final state = outcome.state.status.wire;
    // 只有门对象真实变化（状态/revision/pendingClose）才写审计 + 发事件；重复
    // open/close 幂等不再产生噪音事件。延迟关门是真实变化（revision+1）。
    if (outcome.changed) {
      await presence.recordDoorChanged(
        spaceId: space,
        residentId: accountId,
        doorId: door,
        state: state,
        revision: outcome.state.revision,
      );
      _emitEvent(
        spaceId: space,
        kind: WorldEventKind.doorChanged,
        actorId: accountId,
        doorId: door,
        reason: outcome.deferred ? WorldEventReason.closeDeferred : state,
      );
      _lastSig.remove(space);
    }
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: space,
      doorId: door,
      doorState: state,
      doorRevision: outcome.state.revision,
      pendingClose: outcome.state.pendingClose,
      deferred: outcome.deferred,
    ));
  }

  Future<Result<WorldActionResult>> _knockAction(
      String accountId, String? spaceId) async {
    if (spaceId == null) {
      return err(FailureCode.invalidArgument, 'knock needs spaceId');
    }
    final String space;
    try {
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    _emitEvent(
      spaceId: space,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: WorldActionKind.knock,
    );
    return Ok(WorldActionResult(kind: WorldActionKind.knock, spaceId: space));
  }

  Future<Result<WorldActionResult>> _roomAction(
      String accountId, String kind, String? spaceId, String? cellId) async {
    if (spaceId == null) {
      return err(FailureCode.invalidArgument, 'room action needs spaceId');
    }
    final String space;
    try {
      space = validateId(spaceId, kind: 'space');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'bad space id');
    }
    if (cellId != null &&
        (cellId.isEmpty ||
            cellId.length > WorldSyncLimits.maxCellIdLength ||
            cellId.codeUnits.any((u) => u < 0x20 || u == 0x7f))) {
      return err(FailureCode.invalidArgument, 'bad cell id');
    }
    // R3/W3：`enter`/`room` 必须主人或有效 indoor 拜访（yard 访客被拒），不再
    // 复用 watch 的小院权限。
    if (!await _canAccessHome(accountId, space)) {
      await presence.recordWalkDenied(
        residentId: accountId,
        spaceId: space,
        reason: 'indoor_requires_invitation',
      );
      return err(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    final current = await presence.record(accountId);
    if (current.isErr) {
      final registered = await presence.registerResident(
        residentId: accountId,
        homeSpaceId: accountId,
      );
      if (registered.isErr) return Err(registered.failureOrNull!);
    }
    final record = (await presence.record(accountId)).valueOrNull;
    if (record == null) return err(FailureCode.notFound, 'resident not found');
    final manifest = InteriorManifest.canonical;
    var position = record.position;
    if (cellId != null) {
      final room = manifest.rooms[cellId];
      if (room == null) return err(FailureCode.notFound, 'room not found');
      // R3/W3：换房必须经相邻且可通行的门洞（arch 常开；铰链门须 open），与
      // walk 权威同口径；不合法不移动（关闭门记 walk.denied）。
      final origin = indoorOriginRoom(manifest, record, space);
      if (origin != null && origin != cellId) {
        final invalid = validateIndoorRoomChange(
          spaceId: space,
          fromRoom: origin,
          toRoom: cellId,
          manifest: manifest,
          doors: _doors,
        );
        if (invalid != null) {
          if (invalid.code == FailureCode.forbidden) {
            await presence.recordWalkDenied(
              residentId: accountId,
              spaceId: space,
              reason: invalid.message,
            );
          }
          return Err(invalid);
        }
      }
      // 离散进房动作：位置不在目标房间盒内时落到该房间 canonical 安全锚点
      //（不把 A 房坐标贴上 B 房标签）。
      if (!room.contains(position.x, position.z)) {
        position = Position(room.anchor.x, position.y, room.anchor.z);
      }
    }
    final moved = await presence.move(
      residentId: accountId,
      spaceId: space,
      position: position,
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
      cellId: cellId,
    );
    if (moved.isErr) return Err(moved.failureOrNull!);
    _emitEvent(
      spaceId: space,
      kind: WorldEventKind.action,
      actorId: accountId,
      reason: kind,
    );
    _lastSig.remove(space);
    return Ok(WorldActionResult(
      kind: kind,
      spaceId: space,
      cellId: cellId,
      location: VisitLocation.indoor.wire,
    ));
  }

  Future<bool> _canWatch(String accountId, String spaceId) async {
    try {
      if (spaceId == 'street') return true;
      if (spaceId == accountId) return true;
      if (await presence.homeSpaceOf(accountId) == spaceId) return true;
      if (await _blockedPair(accountId, spaceId)) return false;
      return await presence.activeVisitInSpace(
            visitorId: accountId,
            spaceId: spaceId,
          ) !=
          null;
    } catch (_) {
      return false;
    }
  }

  /// R3/W5：交互物事件（座位占用/释放、对象变更）→ `world.event` + 触发新快照。
  /// `actorId` 固定为 `spaceId`（脱敏，不向非特权观看者泄露占用者身份）。
  void notifyInteractEvent({
    required String spaceId,
    required String kind,
    required String objectId,
    required int objectRevision,
    String? claimId,
    String? reason,
  }) {
    _emitEvent(
      spaceId: spaceId,
      kind: kind,
      actorId: spaceId,
      objectId: objectId,
      objectRevision: objectRevision,
      claimId: claimId,
      reason: reason,
    );
    _lastSig.remove(spaceId);
  }

  /// 记录并扇出一条离散事件：先追加有界事件日志（供游标续传重放），再投递给
  /// 当前关注该空间的 watch 与室内订阅者。`eventId` 含宿主 epoch，重启后不与
  /// 旧事件冲突；无连接（sink 缺席）时仍记账，后接的订阅者可按游标重放。
  int _emitEvent({
    required String spaceId,
    required String kind,
    required String actorId,
    String? targetId,
    String? visitId,
    String? doorId,
    String? reason,
    String? objectId,
    int? objectRevision,
    String? claimId,
  }) {
    final seq = _nextSeq(spaceId);
    final eventId = 'we-$epoch-${++_eventSequence}';
    final frame = WorldEventFrame(
      id: eventId,
      at: clock.now().toUtc(),
      spaceId: spaceId,
      seq: seq,
      eventId: eventId,
      kind: kind,
      actorId: actorId,
      targetId: targetId,
      visitId: visitId,
      doorId: doorId,
      reason: reason,
      epoch: epoch,
      objectId: objectId,
      objectRevision: objectRevision,
      claimId: claimId,
    );
    final encoded = encodeFrame(frame);
    _appendEventLog(spaceId, seq, encoded);
    final sink = _sink;
    if (sink == null) return seq;
    // 同一设备只投一帧（watch 与室内订阅重叠时按 key 去重）。
    final targets = <String, ({String accountId, String deviceId})>{};
    for (final watch in _watch.values) {
      if (!watch.spaceIds.contains(spaceId)) continue;
      targets['${watch.accountId}/${watch.deviceId}'] = (
        accountId: watch.accountId,
        deviceId: watch.deviceId,
      );
    }
    final indoorKeys = <String>{};
    for (final entry in _home.entries.toList(growable: false)) {
      final sub = entry.value;
      if (sub.spaceId != spaceId) continue;
      indoorKeys.add(entry.key);
      targets[entry.key] = (accountId: sub.accountId, deviceId: sub.deviceId);
    }
    if (kind == WorldEventKind.visitEnded) {
      // 室内拜访元数据（visitorId/visitId/原因码）只给室内订阅者与本次被撤
      // 访客本人（含其 watch 关注）；仅小院 watch 的旁观者收不到。
      targets.removeWhere(
        (key, target) =>
            !indoorKeys.contains(key) && target.accountId != actorId,
      );
    }
    for (final target in targets.values) {
      sink.deliverWorldFrame(
        accountId: target.accountId,
        deviceId: target.deviceId,
        encoded: encoded,
      );
    }
    return seq;
  }

  String _signature(
    List<PresenceRecord> records,
    Map<String, String> doors, {
    bool frozen = false,
    int? frozenSince,
    String objects = '',
  }) {
    final buffer = StringBuffer();
    for (final r in records) {
      buffer
        ..write(r.residentId)
        ..write('|')
        ..write(r.spaceId)
        ..write('|')
        ..write(r.position.x)
        ..write(',')
        ..write(r.position.y)
        ..write(',')
        ..write(r.position.z)
        ..write('|')
        ..write(r.motion.wire)
        ..write('|')
        ..write(r.location?.wire ?? '')
        ..write('|')
        ..write(r.cellId ?? '')
        ..write('|')
        ..write(r.yaw ?? '')
        ..write('|')
        ..write(r.updatedAt.microsecondsSinceEpoch)
        ..write(';');
    }
    for (final entry in doors.entries) {
      buffer
        ..write('D')
        ..write(entry.key)
        ..write('=')
        ..write(entry.value)
        ..write(';');
    }
    buffer
      ..write('F')
      ..write(frozen ? '1' : '0')
      ..write(':')
      ..write(frozenSince ?? '')
      ..write(';')
      ..write('O')
      ..write(objects)
      ..write(';');
    return buffer.toString();
  }
}
