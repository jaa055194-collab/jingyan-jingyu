/// R3/W2 室内首页（home）推送收敛控制器。
///
/// 消费宿主 `world.snapshot`（`home: true`）/`world.event` 载荷，只做纯数据
/// 收敛，不触网、不渲染：
/// * 每空间按 (epoch, seq) latest-wins：同 epoch 下旧/重复 seq 丢弃；epoch 变化
///   （宿主重启）视为整场景重置；
/// * 撤权终止帧（`revoked: true`）立即清空内景（residents/doors 置空、标记
///   revoked、记录原因）并广播 [HomeRevocation]；同空间+同 epoch 的后续帧被
///   忽略，直到出现「新 epoch」或「seq 更大且 full 的非撤权快照」或新的订阅回执
///   （[acceptReceipt]）解除锁定；
/// * 离线冻结：快照 `frozen=true` 用 `frozenSince ?? tServer` 作为权威冻结时刻
///   （[HomeViewState.frozenAt]，UTC）；超过 [staleAfter] 没有新帧（[tick]）或
///   连接断开（[onConnectionLost]）时本地判定冻结，`frozenAt` 仍取最后一次
///   快照的 `tServer`（服务端标记时刻），`detectedAt` 记录本地发现时刻；下一
///   个非冻结快照即解冻；
/// * 事件按 epoch 分桶、按 `eventId` 有界去重，仅作为表现提示广播（[events]），
///   绝不回写/倒退场景状态。
///
/// 路由约定：[acceptSnapshot]/[acceptEvent] 接受已经过协议层解码的载荷 map；
/// `home` 标志由 runtime 决定是否喂给本控制器（本控制器接受一切合法快照载荷）。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import '../../net/world_api.dart';
import 'world_sync.dart';

/// 一次撤权终止的通知（伴随 [HomeViewState.revoked] 状态）。
class HomeRevocation {
  const HomeRevocation({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    this.reason,
  });

  final String spaceId;
  final String epoch;

  /// 撤权终止帧的 seq（该订阅的最后一帧）。
  final int seq;

  /// 撤权原因码（`visit_ended` / `visit_timed_out` / `invitation_revoked` /
  /// `access_revoked`）；旧宿主/缺省时为 null。
  final String? reason;

  Map<String, Object?> toJson() => <String, Object?>{
    'spaceId': spaceId,
    'epoch': epoch,
    'seq': seq,
    'reason': reason,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HomeRevocation &&
          other.spaceId == spaceId &&
          other.epoch == epoch &&
          other.seq == seq &&
          other.reason == reason;

  @override
  int get hashCode => Object.hash(spaceId, epoch, seq, reason);

  @override
  String toString() => 'HomeRevocation($spaceId, $epoch, $seq, $reason)';
}

/// 某一空间当前收敛出的室内场景视图（不可变值对象）。
///
/// [frozenAt] 是权威冻结时刻（UTC）：快照冻结取 `frozenSince ?? tServer`，本地
/// 判定冻结取最后一次快照的 `tServer`；[detectedAt] 是本地发现冻结的时刻。
/// [receivedAt] 是该状态对应快照的本地接收时刻（本地判定冻结不改变它）。
///
/// 相等性按 [toJson] 的 JSON 规范化值比较，便于测试比较两个控制器收敛出的
/// 同一场景（本地时刻字段也参与比较，测试比较场景时可忽略它们）。
class HomeViewState {
  const HomeViewState({
    required this.spaceId,
    required this.epoch,
    required this.seq,
    required this.tServer,
    required this.residents,
    required this.doors,
    this.frozen = false,
    this.frozenAt,
    this.detectedAt,
    this.revoked = false,
    this.revokeReason,
    this.receivedAt,
    this.objects = const <WorldObjectState>[],
    this.objectsKnown = false,
    this.generation = 0,
  });

  final String spaceId;
  final String epoch;
  final int seq;
  final int tServer;
  final List<WorldPresenceRecord> residents;
  final List<WorldDoor> doors;

  /// R3/W5：交互物全量（`world.snapshot.objects`）；旧宿主无此字段时保留上一份。
  final List<WorldObjectState> objects;

  /// R3/W5：是否已从宿主快照收到过 `objects`（撤权/旧宿主为 false）。
  final bool objectsKnown;

  /// R3/W5：空间恢复代次（`world.snapshot.generation`，缺省沿用上一份/0）。
  final int generation;

  /// 宿主离线冻结（快照标记或本地超时/断连判定）。
  final bool frozen;

  /// 权威冻结时刻（UTC）；未冻结时为 null。
  final DateTime? frozenAt;

  /// 本地发现冻结的时刻（快照冻结为接收该帧的本地时间）；未冻结时为 null。
  final DateTime? detectedAt;

  /// 订阅已被撤权终止；[residents]/[doors] 为空且 [frozen] 为 false。
  final bool revoked;

  /// 撤权原因码（仅 [revoked] 为 true 时可能有值）。
  final String? revokeReason;

  /// 当前状态对应快照的本地接收时刻。
  final DateTime? receivedAt;

  HomeViewState copyWith({
    int? seq,
    int? tServer,
    List<WorldPresenceRecord>? residents,
    List<WorldDoor>? doors,
    bool? frozen,
    DateTime? frozenAt,
    DateTime? detectedAt,
    bool? revoked,
    String? revokeReason,
    DateTime? receivedAt,
    List<WorldObjectState>? objects,
    bool? objectsKnown,
    int? generation,
  }) => HomeViewState(
    spaceId: spaceId,
    epoch: epoch,
    seq: seq ?? this.seq,
    tServer: tServer ?? this.tServer,
    residents: residents ?? this.residents,
    doors: doors ?? this.doors,
    frozen: frozen ?? this.frozen,
    frozenAt: frozenAt ?? this.frozenAt,
    detectedAt: detectedAt ?? this.detectedAt,
    revoked: revoked ?? this.revoked,
    revokeReason: revokeReason ?? this.revokeReason,
    receivedAt: receivedAt ?? this.receivedAt,
    objects: objects ?? this.objects,
    objectsKnown: objectsKnown ?? this.objectsKnown,
    generation: generation ?? this.generation,
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'spaceId': spaceId,
    'epoch': epoch,
    'seq': seq,
    'tServer': tServer,
    'residents': [
      for (final resident in residents) _presenceRecordToJson(resident),
    ],
    'doors': [for (final door in doors) door.toJson()],
    'objects': [for (final object in objects) object.toJson()],
    'objectsKnown': objectsKnown,
    'generation': generation,
    'frozen': frozen,
    'frozenAt': frozenAt?.toUtc().toIso8601String(),
    'detectedAt': detectedAt?.toUtc().toIso8601String(),
    'revoked': revoked,
    'revokeReason': revokeReason,
    'receivedAt': receivedAt?.toUtc().toIso8601String(),
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HomeViewState &&
          jsonEncode(toJson()) == jsonEncode(other.toJson());

  @override
  int get hashCode => jsonEncode(toJson()).hashCode;

  @override
  String toString() =>
      'HomeViewState($spaceId, epoch=$epoch, seq=$seq, tServer=$tServer, '
      'residents=${residents.length}, doors=${doors.length}, '
      'frozen=$frozen, revoked=$revoked)';
}

Map<String, Object?> _presenceRecordToJson(WorldPresenceRecord record) =>
    <String, Object?>{
      'residentId': record.residentId,
      'spaceId': record.spaceId,
      'x': record.x,
      'y': record.y,
      'z': record.z,
      'motion': record.motion,
      'updatedAt': record.updatedAt.toUtc().toIso8601String(),
      'label': record.label,
      'status': record.status?.wire,
      'location': record.location,
      'cellId': record.cellId,
      'yaw': record.yaw,
    };

/// 撤权锁：同一空间+epoch 的订阅在 [seq] 处已被终止。
class _RevokedSubscription {
  const _RevokedSubscription({required this.epoch, required this.seq});

  final String epoch;
  final int seq;
}

/// R3/W3 流帧路由（runtime `_onStreamFrame` 调用；纯函数便于单测）。
///
/// * `world.snapshot`：`home:true` 的室内首页帧只进 [homeSync]，街区帧只进
///   [worldSync]——室内帧绝不覆盖同空间的街区快照，反之亦然；
/// * `world.event`：事件本身不带 home 标志，先照旧喂给 [worldSync]；当事件
///   属于 [homeSync] 已订阅的室内空间时同时喂给它（撤权/门/拜访提示）。其它
///   空间的事件不会污染首页事件桶。
void routeWorldStreamFrame(
  String wire,
  Map<String, Object?> payload, {
  required WorldSyncController worldSync,
  required HomeSyncController homeSync,
}) {
  switch (wire) {
    case 'world.snapshot':
      if (payload['home'] == true) {
        homeSync.acceptSnapshot(payload);
      } else {
        worldSync.acceptSnapshot(payload);
      }
    case 'world.event':
      worldSync.acceptEvent(payload);
      final spaceId = payload['spaceId'];
      if (spaceId is String && homeSync.spaces.contains(spaceId)) {
        homeSync.acceptEvent(payload);
      }
  }
}

/// 室内首页推送收敛控制器（runtime 持有，室内页面订阅）。
class HomeSyncController {
  HomeSyncController({
    DateTime Function()? now,
    this.staleAfter = const Duration(milliseconds: 1500),
  }) : assert(!staleAfter.isNegative, 'staleAfter 不能为负'),
       _now = now ?? DateTime.now;

  /// 可注入时钟（测试用）；生产默认 [DateTime.now]。
  final DateTime Function() _now;

  /// 无新帧超过该时长即本地判定冻结（默认 1500ms，覆盖 2–5Hz 帧间隔）。
  final Duration staleAfter;

  /// 每空间当前场景状态（撤权后保留 revoked 状态，内容已清空）。
  final Map<String, HomeViewState> _views = <String, HomeViewState>{};

  /// 每空间最近一次被接受快照的本地接收时刻（冻结超时判定基准）。
  final Map<String, DateTime> _lastFrameAt = <String, DateTime>{};

  /// R3/W3：哪些空间的冻结是「本地判定」的（超时/断连），而不是宿主快照自带
  /// 的 `frozen:true`。只有前者值得重新订阅；宿主标记的冻结说明宿主在线。
  final Map<String, bool> _localFreeze = <String, bool>{};

  /// 每空间撤权锁（空间 -> 被终止的订阅 epoch/seq）。
  final Map<String, _RevokedSubscription> _revokedLocks =
      <String, _RevokedSubscription>{};

  /// 每空间当前已知 epoch（来自回执或被接受的快照）。
  final Map<String, String> _knownEpochs = <String, String>{};

  /// 事件去重表与其所属 epoch 桶（null = 不带 epoch 的 legacy 桶）。
  final LinkedHashMap<String, bool> _seenEvents = LinkedHashMap<String, bool>();
  String? _eventEpoch;

  /// 最近一次被快照/回执触及的空间（[state] 读取它；单室内场景即唯一空间）。
  String? _activeSpaceId;

  final StreamController<HomeViewState> _stateController =
      StreamController<HomeViewState>.broadcast();
  final StreamController<WorldEvent> _eventController =
      StreamController<WorldEvent>.broadcast();
  final StreamController<HomeRevocation> _revocationController =
      StreamController<HomeRevocation>.broadcast();

  static const int maxSeenEvents = 256;

  /// 每次场景收敛（新快照、撤权清空、本地判定冻结）后的最新状态。
  Stream<HomeViewState> get states => _stateController.stream;

  /// 去重后的离散事件（表现提示，不改变场景状态）。
  Stream<WorldEvent> get events => _eventController.stream;

  /// 撤权终止通知（与对应 revoked 状态一同到达）。
  Stream<HomeRevocation> get revocations => _revocationController.stream;

  /// 当前（最近触及的空间的）场景状态；无状态或回执清空后为 null。
  HomeViewState? get state =>
      _activeSpaceId == null ? null : _views[_activeSpaceId];

  /// 指定空间的场景状态（无则 null）。
  HomeViewState? stateFor(String spaceId) => _views[spaceId];

  /// 当前持有状态的空间集合（含已撤权的空间）。
  Iterable<String> get spaces => _views.keys;

  /// 该空间当前是否因「本地超时/连接断开」而冻结（区别于宿主快照的 frozen 标记）。
  ///
  /// 重连恢复只应针对这种冻结重新订阅：宿主自带 frozen:true 时宿主仍在线，重新
  /// 订阅既无必要也会打断 2–5Hz 的冻结快照。新快照/回执/重置都会清除标记。
  bool isFrozenByConnection(String spaceId) => _localFreeze[spaceId] == true;

  /// 消费一帧 `world.snapshot` 载荷（home 帧）。
  ///
  /// 非法载荷静默丢弃；被撤权锁拒绝的帧也静默丢弃。
  void acceptSnapshot(Map<String, Object?> payload) {
    final WorldSnapshot snap;
    try {
      snap = WorldSnapshot.fromJson(payload);
    } on FormatException {
      return;
    }
    final now = _now();
    final spaceId = snap.spaceId;
    final lock = _revokedLocks[spaceId];
    if (lock != null) {
      if (snap.revoked) {
        // 同一订阅的重复/更旧终止帧：忽略；更高 seq 或新 epoch 的终止帧继续处理。
        if (lock.epoch == snap.epoch && snap.seq <= lock.seq) return;
      } else {
        // 撤权后只接受「新订阅/宿主重启」：新 epoch，或同 epoch 下 seq 更大
        // 且 full 的非撤权快照（新订阅先推快照、回执后到，故这里先放行）。
        final newEpoch = lock.epoch != snap.epoch;
        final newerFull =
            lock.epoch == snap.epoch && snap.full && snap.seq > lock.seq;
        if (!newEpoch && !newerFull) return;
        _revokedLocks.remove(spaceId);
      }
    }
    final prev = _views[spaceId];
    if (prev == null) {
      // 回执已宣告当前 epoch 但状态被清空（reset/epoch 变化）：旧 epoch 的
      // 在途快照不得把场景回填成过期帧。
      final known = _knownEpochs[spaceId];
      if (known != null && known != snap.epoch) return;
    }
    if (snap.revoked) {
      // 撤权终止帧：内景清空但保留 revoked 状态；之后同空间+同 epoch 的帧被
      // 撤权锁忽略，直到新订阅/新 epoch 带来新的全量快照。
      if (prev == null || prev.epoch != snap.epoch) {
        _switchEventEpoch(snap.epoch);
      }
      _revokedLocks[spaceId] = _RevokedSubscription(
        epoch: snap.epoch,
        seq: snap.seq,
      );
      _knownEpochs[spaceId] = snap.epoch;
      _lastFrameAt.remove(spaceId);
      _localFreeze.remove(spaceId);
      final next = HomeViewState(
        spaceId: spaceId,
        epoch: snap.epoch,
        seq: snap.seq,
        tServer: snap.tServer,
        residents: const <WorldPresenceRecord>[],
        doors: const <WorldDoor>[],
        frozen: false,
        frozenAt: null,
        detectedAt: null,
        revoked: true,
        revokeReason: snap.reason,
        receivedAt: now,
        objects: const <WorldObjectState>[],
        objectsKnown: false,
        generation: snap.generation ?? prev?.generation ?? 0,
      );
      _setState(next);
      if (!_revocationController.isClosed) {
        _revocationController.add(
          HomeRevocation(
            spaceId: snap.spaceId,
            epoch: snap.epoch,
            seq: snap.seq,
            reason: snap.reason,
          ),
        );
      }
      return;
    }
    // latest-wins：同 epoch 下 seq 不大于当前状态的旧/重复帧丢弃。不同 epoch
    // 视为宿主重启/新订阅，整场景按新快照重建（不补造中间轨迹）。
    if (prev != null && prev.epoch == snap.epoch && snap.seq <= prev.seq) {
      return;
    }
    if (prev == null || prev.epoch != snap.epoch) {
      _switchEventEpoch(snap.epoch);
    }
    _knownEpochs[spaceId] = snap.epoch;
    final frozen = snap.frozen;
    final next = HomeViewState(
      spaceId: spaceId,
      epoch: snap.epoch,
      seq: snap.seq,
      tServer: snap.tServer,
      residents: snap.residents,
      doors: snap.doors,
      frozen: frozen,
      frozenAt: frozen
          ? DateTime.fromMillisecondsSinceEpoch(
              snap.frozenSince ?? snap.tServer,
              isUtc: true,
            )
          : null,
      detectedAt: frozen ? now : null,
      revoked: false,
      revokeReason: null,
      receivedAt: now,
      // R3/W5：`objects` 是权威全量；没有该字段的旧宿主帧保留上一份（不误清空）。
      objects: snap.hasObjects ? snap.objects : (prev?.objects ?? const []),
      objectsKnown:
          snap.hasObjects || (prev?.objectsKnown ?? false),
      generation: snap.generation ?? prev?.generation ?? 0,
    );
    _lastFrameAt[spaceId] = now;
    // 新快照（无论宿主是否标记 frozen）都说明连接/订阅仍在工作：清除本地断连
    // 冻结标记，重连恢复不再重复订阅宿主已在推送的场景。
    _localFreeze.remove(spaceId);
    _setState(next);
  }

  /// 消费一条 `world.event` 载荷。
  ///
  /// 事件只是表现提示：总是（去重后）广播到 [events]，不检查撤权锁、不改写
  /// 场景状态。去重按 epoch 分桶：事件 epoch 变化即清空旧桶；不带 epoch 的
  /// 旧宿主事件落在 legacy 桶；事件 epoch 与当前场景 epoch 不一致时仍广播，
  /// 只是在各自的桶里去重。
  void acceptEvent(Map<String, Object?> payload) {
    final WorldEvent event;
    try {
      event = WorldEvent.fromJson(payload);
    } on FormatException {
      return;
    }
    _switchEventEpoch(event.epoch);
    if (_seenEvents.containsKey(event.eventId)) return;
    _seenEvents[event.eventId] = true;
    while (_seenEvents.length > maxSeenEvents) {
      _seenEvents.remove(_seenEvents.keys.first);
    }
    if (!_eventController.isClosed) _eventController.add(event);
  }

  /// 本地超时检查：超过 [staleAfter] 未收到新帧则判定宿主离线冻结。
  ///
  /// 冻结时 `frozenAt` 取最后一次快照的 `tServer`（服务端标记时刻），
  /// `detectedAt` 取 [at]（缺省为注入时钟的当前时刻）；其余字段不变。已冻结/
  /// 已撤权/无状态的空间不会重复广播。
  void tick([DateTime? at]) {
    final now = at ?? _now();
    for (final spaceId in _views.keys.toList(growable: false)) {
      final state = _views[spaceId]!;
      if (state.revoked || state.frozen) continue;
      final last = _lastFrameAt[spaceId];
      if (last == null) continue;
      if (now.difference(last) <= staleAfter) continue;
      _freeze(state, now);
    }
  }

  /// 连接断开：立即判定冻结（不等 [staleAfter]）。
  ///
  /// `frozenAt` 取最后一次快照的 `tServer`，`detectedAt` 取 [at]（缺省为注入
  /// 时钟的当前时刻）。已冻结/已撤权/无状态时无操作。
  void onConnectionLost([DateTime? at]) {
    final now = at ?? _now();
    for (final spaceId in _views.keys.toList(growable: false)) {
      final state = _views[spaceId]!;
      if (state.revoked || state.frozen) continue;
      _freeze(state, now);
    }
  }

  /// 新订阅开始（enterHome 或 subscribeHome 的回执到达）。
  ///
  /// 解除该空间的撤权锁。宿主在回执返回前已把初始全量快照推到流上，故
  /// `reset=true` 时只清空**相对回执已过期**的旧状态：仅当已有状态被撤权、
  /// epoch 与回执不同，或 `state.seq < receipt.seq`（回执对应的新快照尚未
  /// 到达）才清空；同 epoch 且 `state.seq >= receipt.seq` 的非撤权状态就是
  /// 回执所指的新场景，保留不动。非 `reset` 回执只按 epoch 判定（epoch 不同
  /// 即旧场景作废），并等待流上新快照覆盖旧 seq。清空时不凭空捏造居民。
  /// 回执声明了该空间的当前 epoch，并作为事件去重桶的当前 epoch。
  void acceptReceipt(WorldSubscriptionReceipt receipt) {
    final spaceId = receipt.spaceId;
    _revokedLocks.remove(spaceId);
    // 注意：回执本身不清除断连冻结标记。订阅刚登记好、首个快照尚未到达时若
    // 连接再次断开，仍应保留「本地判定冻结」以便下一轮重试；只有新快照/撤权帧
    // 才证明订阅真正恢复。
    _knownEpochs[spaceId] = receipt.epoch;
    final prev = _views[spaceId];
    if (prev != null) {
      final epochChanged = prev.epoch != receipt.epoch;
      final staleForReset =
          receipt.reset && (prev.revoked || prev.seq < receipt.seq);
      if (epochChanged || staleForReset) {
        _views.remove(spaceId);
        _lastFrameAt.remove(spaceId);
      }
    }
    _switchEventEpoch(receipt.epoch);
    _activeSpaceId = spaceId;
  }

  /// 账号切换/离开室内：清空全部状态、事件去重表、撤权锁与 epoch 记录。
  ///
  /// 不广播清空事件；调用方自行切换/关闭室内视图。
  void reset() {
    _views.clear();
    _lastFrameAt.clear();
    _localFreeze.clear();
    _revokedLocks.clear();
    _knownEpochs.clear();
    _seenEvents.clear();
    _eventEpoch = null;
    _activeSpaceId = null;
  }

  Future<void> dispose() async {
    await _stateController.close();
    await _eventController.close();
    await _revocationController.close();
  }

  void _setState(HomeViewState next) {
    _views[next.spaceId] = next;
    _activeSpaceId = next.spaceId;
    if (!_stateController.isClosed) _stateController.add(next);
  }

  void _freeze(HomeViewState state, DateTime at) {
    final next = state.copyWith(
      frozen: true,
      frozenAt: DateTime.fromMillisecondsSinceEpoch(state.tServer, isUtc: true),
      detectedAt: at,
    );
    _localFreeze[state.spaceId] = true;
    _views[state.spaceId] = next;
    if (!_stateController.isClosed) _stateController.add(next);
  }

  /// 切换到新的去重桶：桶变化即清空旧桶（宿主重启/新 epoch 后事件身份重计）。
  void _switchEventEpoch(String? epoch) {
    if (_eventEpoch == epoch) return;
    _seenEvents.clear();
    _eventEpoch = epoch;
  }
}
