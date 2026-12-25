/// M10 world 宿主模块：房间布局、连续街区寻路、presence、形象登记 + HTTP 路由。
///
/// 3D 渲染、Live2D/VRM 导入与客户端不在本模块。所有路由默认要求登录
/// （`Router.add` 默认 `Access.authenticated`），负责人/访客隔离在 handler 内基于
/// `request.principal` 判定，绝不信任请求 JSON 里的 owner。
library;

import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../world_snapshot_port.dart';
import '../ai/context/world_action_events.dart';
import '../storage/database.dart';
import 'action_service.dart';
import 'avatars.dart';
import 'default_layout.dart';
import 'door_control.dart';
import 'doors.dart';
import 'interact_service.dart';
import 'interact_store.dart';
import 'interior_manifest.dart';
import 'journey.dart';
import 'layout_store.dart';
import 'presence.dart';
import 'reception.dart';
import 'runtime_store.dart';
import 'snapshot.dart';
import 'visit_greeting.dart';
import 'sync.dart';
import 'walk.dart';
import 'world_recovery_service.dart';

/// 世界模块。`name = 'world'`；依赖 social 提供的好友/拉黑判定。
class WorldModule extends HostModule {
  WorldModule({
    SpaceLayoutStore? layouts,
    PresenceService? presence,
    AvatarRegistry? avatars,
    WorldJourneyService? journeys,
    WalkAuthorityService? walks,
    DoorRegistry? doors,
    WorldSyncService? sync,
    Future<Map<String, Object>?> Function(String viewer, String resident)? roomModel,
    WorldActionService? actions,
    ReceptionSettingsStore? reception,
    InteractStore? interactStore,
    SpaceRuntimeStore? runtime,
    VisitAccessPolicy? policy,
    Database? database,
    VisitGreetingPort? greetingPort,
    WorldActionEventHook? worldActionEventRecorder,
    WorldActionEventInTxHook? worldActionEventRecorderInTx,
    WorldActionRecoveryHook? worldActionRecoveryRecorder,
    this.clock = const SystemClock(),
  }) : _layouts = layouts ?? InMemorySpaceLayoutStore(clock: clock),
       _presence = presence ?? InMemoryPresenceService(clock: clock),
       _avatars = avatars ?? InMemoryAvatarRegistry(clock: clock),
       _doors = doors ?? DoorRegistry(clock: clock),
       _reception = reception ?? InMemoryReceptionSettingsStore(clock: clock),
       _interactStore = interactStore ?? InMemoryInteractStore(),
       _runtime = runtime ?? InMemorySpaceRuntimeStore(),
       _policy = policy ?? const DefaultVisitAccessPolicy() {
    _journeys = journeys ??
        WorldJourneyService(
          presence: _presence,
          clock: clock,
          layouts: _layouts,
          doors: _doors,
          worldActionEventRecorder: worldActionEventRecorder,
        );
    // 装配共享权威门仓库：roomMove A* 与 walk 权威都按同一门状态判定（注入的
    // 实例若已自带门仓库则保留，否则补上本模块的权威仓库）。
    _journeys.doors ??= _doors;
    _doorControl = DoorControlService(doors: _doors, presence: _presence);
    _walks = walks ??
        WalkAuthorityService(
          presence: _presence,
          layouts: _layouts,
          doors: _doors,
          clock: clock,
        );
    _walks.doors ??= _doors;
    // R3/W5：交互物状态机（灯/坐/起/拿/放 + 独占 claim + 命令幂等）。
    _interact = WorldInteractService(
      presence: _presence,
      layouts: _layouts,
      store: _interactStore,
      clock: clock,
      policy: _policy,
      worldActionEventRecorder: worldActionEventRecorder,
      worldActionEventRecorderInTx: worldActionEventRecorderInTx,
    );
    _sync = sync ??
        WorldSyncService(
          presence: _presence,
          doors: _doors,
          doorControl: _doorControl,
          clock: clock,
          policy: _policy,
          runtime: _runtime,
          interact: _interact,
        );
    // 交互事件 → world.event（对象事件 actorId 脱敏为 spaceId）+ 触发新快照。
    _interact.onEvent = ({
      required String spaceId,
      required String kind,
      required String objectId,
      required int objectRevision,
      String? claimId,
      String? reason,
    }) {
      _sync.notifyInteractEvent(
        spaceId: spaceId,
        kind: kind,
        objectId: objectId,
        objectRevision: objectRevision,
        claimId: claimId,
        reason: reason,
      );
    };
    // R3/W5：撤权联动——拉黑/撤邀等立即取消待入室行程（GPT A10）。
    if (roomModel != null) _sync.roomModel = roomModel;
    _sync.onVisitRevoked = (residentId, hostOwnerId, reason) =>
        _journeys.cancelVisitJourneys(
          residentId: residentId,
          hostOwnerId: hostOwnerId,
          reason: reason,
        );
    _actions = actions ??
        WorldActionService(
          presence: _presence,
          layouts: _layouts,
          doors: _doors,
          clock: clock,
          interact: _interact,
          worldActionEventRecorder: worldActionEventRecorder,
        );
    // R3/W5（GPT 增量①）：把共享交互账本注入 W4 动作服务（读书 → StudyChair）。
    actions?.attachInteract(_interact);
    _snapshots = WorldSnapshotService(
      presence: _presence,
      layouts: _layouts,
      clock: clock,
      journeys: _journeys,
      actions: _actions,
    );
    _recovery = WorldRecoveryService(
      database: database,
      presence: _presence,
      runtime: _runtime,
      clock: clock,
      policy: _policy,
      worldActionRecoveryRecorder: worldActionRecoveryRecorder,
    );
    // R3/W5 FR-37：接待问候门控（每 visitId 至多一条、持久去重、投递前复核撤权；
    // 实际发送/预算/静默窗/日上限由注入的 [VisitGreetingPort] 提供，未接线时不发送）。
    _greeting = VisitGreetingService(
      presence: _presence,
      policy: _policy,
      clock: clock,
      port: greetingPort,
    );
  }

  final SpaceLayoutStore _layouts;
  final PresenceService _presence;
  final AvatarRegistry _avatars;
  final DoorRegistry _doors;
  late final DoorControlService _doorControl;
  final ReceptionSettingsStore _reception;
  final InteractStore _interactStore;
  final SpaceRuntimeStore _runtime;
  final VisitAccessPolicy _policy;
  late final WorldInteractService _interact;
  late final WorldRecoveryService _recovery;
  late final VisitGreetingService _greeting;
  late final WorldJourneyService _journeys;
  late final WalkAuthorityService _walks;
  late final WorldSyncService _sync;
  late final WorldActionService _actions;
  late final WorldSnapshotService _snapshots;
  Timer? _journeyTimer;
  Future<void>? _journeyTick;
  DateTime? _lastRuntimeTouch;

  /// 供测试与装配注入；内存实现默认用它派生时间戳。
  final Clock clock;

  @override
  String get name => 'world';

  @override
  List<String> get dependsOn => const <String>['social'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<SpaceLayoutStore>(_layouts, owner: name);
    services.provide<PresenceService>(_presence, owner: name);
    services.provide<AvatarRegistry>(_avatars, owner: name);
    services.provide<WorldJourneyService>(_journeys, owner: name);
    services.provide<WalkAuthorityService>(_walks, owner: name);
    services.provide<DoorRegistry>(_doors, owner: name);
    services.provide<WorldSyncService>(_sync, owner: name);
    // R3/W4：宿主动作状态机服务（预约/寻路/门前等待/对齐/动作/释放）。
    services.provide<WorldActionService>(_actions, owner: name);
    // R3/W5：交互物状态机 + 空间运行态（恢复代次/主人在线）。
    services.provide<WorldInteractService>(_interact, owner: name);
    services.provide<SpaceRuntimeStore>(_runtime, owner: name);
    // v2.1 §9.5/E6：AI 世界快照端口（中立接口；ai 模块只依赖该接口，不 import world）。
    services.provide<WorldSnapshotPort>(_snapshots, owner: name);
    services.provide<ReceptionSettingsStore>(_reception, owner: name);
  }

  @override
  Future<void> start() async {
    // R3/W3：宿主启动/重启先把持久化门状态（含 revision/pendingClose）载入；
    // 内存仓库为无操作。
    await _doors.loadPersisted();
    // R3/W5：启动恢复（安全点/claims 释放/held 回位/拜访与行程结算/generation+1），
    // 必须在 setOnline 与定时器之前执行。
    await _recovery.recoverOnStart();
    await _presence.setOnline(true);
    await _journeys.setOnline(true);
    _journeyTimer = Timer.periodic(WorldJourneyService.tickInterval, (_) {
      if (_journeyTick != null) return;
      _journeyTick = _tick().whenComplete(() => _journeyTick = null);
    });
  }

  /// 一个 250ms tick 同时推进行程、动作状态机、行走意图、交互 claim 与 world 推送
  /// 扇出（单飞）。公开给测试驱动确定性 tick（生产由定时器调用）。
  Future<void> tick() => _tick();

  Future<void> _tick() async {
    await _journeys.tick();
    await _actions.tick();
    await _walks.tick();
    await _interact.tick();
    await _sync.tick();
    await _touchRuntime();
  }

  /// R3/W5 FR-37：接待问候（宿主 AI 在主人缺席且接待开启时问候访客；每 visit 至多一条）。
  /// 由 `POST /world/visits` 受理室内拜访后触发；也公开给测试/装配调用。
  Future<bool> maybeGreet(VisitSession visit) => _greeting.maybeGreet(visit);

  /// R3/W5：节流刷新在线主人的 last_seen（连接存活期间不因 TTL 被误判离线）。
  Future<void> _touchRuntime() async {
    final now = clock.now().toUtc();
    final last = _lastRuntimeTouch;
    if (last != null && now.difference(last) < const Duration(seconds: 10)) {
      return;
    }
    _lastRuntimeTouch = now;
    try {
      await _runtime.touchConnectedOwners(
        now: now,
        staleAfter: const Duration(seconds: 20),
      );
    } catch (_) {
      // 运行态刷新失败不影响 tick。
    }
  }

  @override
  Future<void> stop() async {
    _journeyTimer?.cancel();
    _journeyTimer = null;
    await _journeyTick;
    await _journeys.setOnline(false);
    await _presence.setOnline(false);
  }

  @override
  void mount(Router router) {
    router.get(Routes.worldSpaceLayout, _getLayout);
    router.put(Routes.worldSpaceLayout, _putLayout);
    router.get(Routes.worldSpacePresence, _getPresence);
    router.get(Routes.worldSpacesPresence, _batchPresence);
    router.post(Routes.worldPresenceSelf, _walkIntent);
    router.post(Routes.worldSpaceEnter, _enterHome);
    router.post(Routes.worldSpaceHomeSubscribe, _subscribeHome);
    router.get(Routes.worldSpaceDoors, _listDoors);
    router.post(Routes.worldSpaceDoor, _interactDoor);
    router.post(Routes.worldInteractions, _interactions);
    router.post(Routes.worldInteractHeartbeat, _interactHeartbeat);
    router.get(Routes.worldSpaceRecovery, _getRecovery);
    router.post(Routes.worldActions, _action);
    router.post(Routes.worldWatch, _watch);
    router.post(Routes.worldJourneys, _createJourney);
    router.get(Routes.worldJourneyCurrent, _currentJourney);
    router.post(Routes.worldVisits, _createVisit);
    router.post(Routes.worldVisitEnd, _endVisit);
    router.post(Routes.worldVisitTimeout, _timeoutVisit);
    router.post(Routes.worldSpaceInvitations, _invite);
    router.delete(Routes.worldSpaceInvitationRevoke, _revokeInvitation);
    router.get(Routes.worldSpaceReception, _getReception);
    router.put(Routes.worldSpaceReception, _putReception);
    router.get(Routes.worldAvatars, _listAvatars);
    router.post(Routes.worldAvatars, _createAvatar);
    router.post(Routes.worldAvatarEnable, _enableAvatar);
    router.post(Routes.worldAvatarDisable, _disableAvatar);
    router.get(Routes.worldAvatarActive, _activeAvatar);
  }

  // ---- response helpers -----------------------------------------------------

  HostResponse _unauth() => HostResponse.failure(
    const Failure(FailureCode.unauthenticated, 'authentication required'),
  );

  HostResponse _bad() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'bad request'),
  );

  HostResponse _notFound() =>
      HostResponse.failure(const Failure(FailureCode.notFound, 'not found'));

  // ---- layout ---------------------------------------------------------------

  Future<HostResponse> _getLayout(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final result = await _layouts.get(spaceId);
    if (result.isOk) return HostResponse.ok(result.value.toJson());
    if (result.failureOrNull?.code == FailureCode.notFound &&
        await _canReadDefaultLayout(principal.accountId, spaceId)) {
      // R3/W5：无保存行 → 400㎡ canonical 默认布局（不写库；legacy 已保存布局不改写）。
      return HostResponse.ok(DefaultHomeLayout.canonicalFor(spaceId).toJson());
    }
    return HostResponse.failure(result.failureOrNull!);
  }

  /// 默认布局可按 id 读取的口径（与既有「已保存布局任意登录用户可读」一致）：
  /// 自己的家/空间、已登记的家空间、或当前有拜访的空间；未知 id 仍 404。
  Future<bool> _canReadDefaultLayout(String accountId, String spaceId) async {
    if (spaceId == accountId) return true;
    try {
      if (await _presence.homeSpaceOf(accountId) == spaceId) return true;
      if (await _presence.homeSpaceOf(spaceId) != null) return true;
      if (await _presence.activeVisitInSpace(
            visitorId: accountId,
            spaceId: spaceId,
          ) !=
          null) {
        return true;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  /// 读布局（无保存行时回退 400㎡ 默认布局；授权由调用方保证）。
  Future<Result<SpaceLayout>> _layoutFor(String spaceId) async {
    final result = await _layouts.get(spaceId);
    if (result.isOk) return result;
    if (result.failureOrNull?.code == FailureCode.notFound) {
      try {
        validateId(spaceId, kind: 'space');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'bad space id');
      }
      return Ok(DefaultHomeLayout.canonicalFor(spaceId));
    }
    return result;
  }

  Future<HostResponse> _putLayout(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    // 只有别墅主人能改自己的布局；对他人一律按不可见处理，避免探测。
    if (spaceId != principal.accountId) return _notFound();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final expected = json['expectedVersion'];
    final styleRaw = json['style'];
    final color = json['mainColor'];
    final roomsRaw = json['rooms'];
    final formatRaw = json['format'];
    final format = formatRaw == null ? SpaceLayoutFormat.legacy : SpaceLayoutFormat.tryParse(formatRaw);
    final manifestVersion = json['manifestVersion'];
    final manifestSha256 = json['manifestSha256'];
    if (expected is! int ||
        styleRaw is! String ||
        (color != null && color is! String) ||
        roomsRaw is! List<Object?> ||
        format == null ||
        (manifestVersion != null && manifestVersion is! int) ||
        (manifestSha256 != null && manifestSha256 is! String)) {
      return _bad();
    }
    if (format == SpaceLayoutFormat.manifest &&
        (manifestVersion == null || manifestSha256 == null)) {
      return _bad();
    }
    final style = RoomStyle.tryParse(styleRaw);
    if (style == null) return _bad();
    final rooms = _parseRooms(roomsRaw);
    if (rooms == null) return _bad();
    // R3/W5：无保存行时 400㎡ 默认布局是 version=1 的基线：PUT expectedVersion=1
    // 成功并产出 version=2；同时兼容旧客户端 expectedVersion=0 首次保存（version=1）。
    var effectiveExpected = expected;
    final existing = await _layouts.get(spaceId);
    if (existing.isErr && existing.failureOrNull?.code == FailureCode.notFound) {
      if (expected == DefaultHomeLayout.version) {
        final canonical = InteriorManifest.canonical;
        final seeded = await _layouts.save(
          spaceId: spaceId,
          expectedVersion: 0,
          style: RoomStyle.modern,
          rooms: DefaultHomeLayout.canonicalFor(spaceId).rooms,
          format: SpaceLayoutFormat.manifest,
          manifestVersion: canonical.version,
          manifestSha256: canonical.sha256Hex,
        );
        if (seeded.isErr) {
          return HostResponse.failure(seeded.failureOrNull!);
        }
        effectiveExpected = DefaultHomeLayout.version;
      }
    }
    final result = await _layouts.save(
      spaceId: spaceId,
      expectedVersion: effectiveExpected,
      style: style,
      mainColor: color as String?,
      rooms: rooms,
      format: format,
      manifestVersion: manifestVersion as int?,
      manifestSha256: manifestSha256 as String?,
    );
    return HostResponse.fromResult(result, (layout) => layout.toJson());
  }

  List<RoomLayout>? _parseRooms(List<Object?> raw) {
    final rooms = <RoomLayout>[];
    for (final entry in raw) {
      if (entry is! Map<String, Object?>) return null;
      final roomId = entry['roomId'];
      final name = entry['name'];
      final furnitureRaw = entry['furniture'];
      if (roomId is! String || name is! String || furnitureRaw is! List) {
        return null;
      }
      final furniture = <FurniturePlacement>[];
      for (final item in furnitureRaw) {
        if (item is! Map<String, Object?>) return null;
        final itemId = item['itemId'];
        final assetId = item['assetId'];
        final x = item['x'] ?? 0;
        final y = item['y'] ?? 0;
        final z = item['z'] ?? 0;
        final rotation = item['rotation'] ?? 0;
        if (itemId is! String ||
            assetId is! String ||
            x is! num ||
            y is! num ||
            z is! num ||
            rotation is! num) {
          return null;
        }
        furniture.add(
          FurniturePlacement(
            itemId: itemId,
            assetId: assetId,
            x: x.toDouble(),
            y: y.toDouble(),
            z: z.toDouble(),
            rotation: rotation.toDouble(),
          ),
        );
      }
      final boundsRaw = entry['bounds'];
      RoomBounds? bounds;
      if (boundsRaw != null) {
        if (boundsRaw is! Map<String, Object?>) return null;
        final minX = boundsRaw['minX'];
        final maxX = boundsRaw['maxX'];
        final minZ = boundsRaw['minZ'];
        final maxZ = boundsRaw['maxZ'];
        if (minX is! num || maxX is! num || minZ is! num || maxZ is! num) return null;
        bounds = RoomBounds(
          minX: minX.toDouble(),
          maxX: maxX.toDouble(),
          minZ: minZ.toDouble(),
          maxZ: maxZ.toDouble(),
        );
      }
      rooms.add(RoomLayout(roomId: roomId, name: name, furniture: furniture, bounds: bounds));
    }
    return rooms;
  }

  // ---- presence -------------------------------------------------------------

  /// v2.1 §5.6 隐私门禁：室内记录只返回给主人与有效室内访客；街区按好友/
  /// 拉黑收敛；不可见一律不返回，不泄露存在性（fail-closed 由服务实现保证）。
  Future<HostResponse> _getPresence(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final result = await _presence.visiblePositions(
      viewerId: principal.accountId,
      spaceId: spaceId,
    );
    return HostResponse.fromResult(
      result,
      (records) => {
        'positions': [for (final record in records) record.toJson()],
      },
    );
  }

  /// 批量 presence（推送不可用时的降级路径）：`?ids=a,b,c`，最多 13 个空间。
  ///
  /// 与单空间路由同一套门禁与去重口径；非法/不可见空间只贡献空列表，不报错，
  /// 避免用它探测空间是否存在。旧客户端不认识该路由，仍走单空间读取。
  Future<HostResponse> _batchPresence(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final raw = request.query['ids'];
    if (raw == null || raw.isEmpty) return _bad();
    final ids = <String>[];
    for (final part in raw.split(',')) {
      final id = part.trim();
      if (id.isEmpty) continue;
      if (ids.length >= 13) return _bad();
      try {
        validateId(id, kind: 'space');
      } on FormatException {
        return _bad();
      }
      ids.add(id);
    }
    if (ids.isEmpty) return _bad();
    final seen = <String>{};
    final merged = <Map<String, Object?>>[];
    for (final spaceId in ids) {
      final result = await _presence.visiblePositions(
        viewerId: principal.accountId,
        spaceId: spaceId,
      );
      if (result.isErr) continue;
      for (final record in result.value) {
        if (!seen.add(record.residentId)) continue;
        merged.add(record.toJson());
      }
    }
    return HostResponse.ok({'positions': merged});
  }

  Future<bool> _ownsSpace(String accountId, String spaceId) async =>
      spaceId == accountId || await _presence.homeSpaceOf(accountId) == spaceId;

  /// 拉黑 fail-closed：任一方向拉黑即视为不可访问；策略异常按拉黑处理。
  Future<bool> _isBlockedPair(String accountId, String spaceId) async {
    try {
      return await _policy.isBlocked(accountId, spaceId) ||
          await _policy.isBlocked(spaceId, accountId);
    } catch (_) {
      return true;
    }
  }

  /// owner 可直接；其他人必须有该空间有效 indoor 拜访且未被拉黑，fail-closed。
  Future<Failure?> _authorizeIndoor(String accountId, String spaceId) async {
    if (await _ownsSpace(accountId, spaceId)) return null;
    if (await _isBlockedPair(accountId, spaceId)) {
      return const Failure(FailureCode.forbidden, 'blocked');
    }
    final visit = await _presence.activeVisitInSpace(
      visitorId: accountId,
      spaceId: spaceId,
    );
    if (visit == null || visit.location != VisitLocation.indoor) {
      return const Failure(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    return null;
  }

  bool _validDoorId(String id) =>
      id.isNotEmpty &&
      id.length <= 64 &&
      !id.codeUnits.any((unit) => unit < 0x20 || unit == 0x7f);

  Future<HostResponse> _denyDoor(
    String accountId,
    String spaceId,
    String doorId,
    Failure failure, {
    bool emitEvent = true,
  }) async {
    await _presence.recordDoorDenied(
      spaceId: spaceId,
      residentId: accountId,
      doorId: doorId,
      reason: failure.message,
    );
    // R3/W3：门拒绝同时进同步事件流（door.denied），与 /world/actions 同口径；
    // 审计与事件都只含固定原因码。`doorState` 的 locked 仅为拒绝响应语义，
    // 绝不落库/写入门对象。
    if (emitEvent) {
      _sync.recordDoorDenied(
        spaceId: spaceId,
        actorId: accountId,
        doorId: doorId,
        reason: failure.message,
      );
    }
    return HostResponse(
      403,
      json: {
        'error': 'door_locked',
        'doorState': {'doorId': doorId, 'state': DoorStatus.locked.wire},
        'reason': failure.message,
      },
    );
  }

  /// v1.6 进入室内：owner 或有效 indoor 访客；成功返回 layout、positions 与门状态。
  ///
  /// R3/W2：进入同时登记本设备的室内帧订阅并重放初始全量快照（先订阅后快照），
  /// 响应追加 `epoch/seq/tServer/frozen/frozenSince?` 供客户端与流帧对齐；原
  /// `layout/positions/doors` 字段与拒绝口径不变。
  Future<HostResponse> _enterHome(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {'doorId', 'commandId'}).isNotEmpty) {
      return _bad();
    }
    final doorId = json['doorId'] ?? 'front';
    final commandId = json['commandId'];
    if (doorId is! String ||
        !_validDoorId(doorId) ||
        (commandId != null &&
            (commandId is! String || commandId.length > 64))) {
      return _bad();
    }
    // R3/W5：断线后 30s 重连窗内重入：核验原会话/邀请绑定（撤销会结束会话）/
    // 关系/锁门/期限/接待；成功恢复原会话（同一 visitId、不重复占名额），再走
    // 正常 enterHome（换新 seq 全量快照）。无暂停会话则回落到常规鉴权。
    if (!await _ownsSpace(principal.accountId, spaceId)) {
      final resumeFailure = await _resumePausedVisit(principal, spaceId);
      if (resumeFailure != null) {
        return _denyDoor(principal.accountId, spaceId, doorId, resumeFailure);
      }
    }
    final denied = await _authorizeIndoor(principal.accountId, spaceId);
    if (denied != null) {
      return _denyDoor(principal.accountId, spaceId, doorId, denied);
    }
    final layout = await _layoutFor(spaceId);
    if (layout.isErr) return HostResponse.failure(layout.failureOrNull!);
    final current = await _presence.record(principal.accountId);
    if (current.isErr) {
      final registered = await _presence.registerResident(
        residentId: principal.accountId,
        homeSpaceId: spaceId,
      );
      if (registered.isErr) {
        return HostResponse.failure(registered.failureOrNull!);
      }
    }
    final position =
        (await _presence.record(principal.accountId)).valueOrNull?.position ??
        const Position(0, 0, 0);
    final moved = await _presence.move(
      residentId: principal.accountId,
      spaceId: spaceId,
      position: position,
      motion: PresenceMotion.idle,
      location: VisitLocation.indoor,
    );
    if (moved.isErr) return HostResponse.failure(moved.failureOrNull!);
    // 防 TOCTOU：搬入后再次确认仍有室内权限；若期间拜访被结束或邀请被撤销，
    // 立即回滚到自家并清室内标记，避免留下“幽灵室内居民”。
    final recheck = await _authorizeIndoor(principal.accountId, spaceId);
    if (recheck != null) {
      await _rollbackIndoorEntry(principal.accountId, position);
      return _denyDoor(principal.accountId, spaceId, doorId, recheck);
    }
    final receipt = await _sync.subscribeHome(
      accountId: principal.accountId,
      deviceId: principal.deviceId,
      spaceId: spaceId,
    );
    if (receipt.isErr) {
      // 订阅时再校验失败（如构建期间被撤权）：回滚入室移动并返回拒绝。
      await _rollbackIndoorEntry(principal.accountId, position);
      return _denyDoor(
        principal.accountId,
        spaceId,
        doorId,
        receipt.failureOrNull!,
      );
    }
    final positions = await _presence.visiblePositions(
      viewerId: principal.accountId,
      spaceId: spaceId,
    );
    if (positions.isErr) {
      return HostResponse.failure(positions.failureOrNull!);
    }
    return HostResponse.ok({
      'layout': layout.value.toJson(),
      'positions': [for (final record in positions.value) record.toJson()],
      'doors': [for (final door in _doors.list(spaceId)) door.toJson()],
      'epoch': receipt.value.epoch,
      'seq': receipt.value.seq,
      'tServer': receipt.value.tServer,
      'frozen': receipt.value.frozen,
      if (receipt.value.frozenSince != null)
        'frozenSince': receipt.value.frozenSince,
      // R3/W5 additive：交互物全量（self 标记按观看者计算）、布局版本、恢复代次。
      'objects': await _interact.snapshotObjects(
        spaceId: spaceId,
        viewerId: principal.accountId,
      ),
      'layoutVersion': layout.value.version,
      'generation': await _runtime.generation(spaceId),
      'safePoint': await _interact.safePointFor(
        spaceId: spaceId,
        residentId: principal.accountId,
        owner: principal.accountId == spaceId,
      ),
    });
  }

  /// R3/W5：重连窗内恢复暂停拜访（无暂停会话返回 null，走常规鉴权）。
  Future<Failure?> _resumePausedVisit(
    Principal principal,
    String spaceId,
  ) async {
    final paused = await _presence.pausedVisitInSpace(
      visitorId: principal.accountId,
      spaceId: spaceId,
    );
    if (paused == null) return null;
    // 重连窗内仍离线（没有当前连接）时不授予访问：只有新连接建立后才能恢复。
    if (!_sync.hasOpenConnection(principal.accountId)) {
      return const Failure(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    final now = clock.now().toUtc();
    final until = paused.pausedUntil;
    if (until == null || !until.isAfter(now)) {
      return const Failure(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    if (paused.expiresAt != null && !paused.expiresAt!.isAfter(now)) {
      return const Failure(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    if (await _isBlockedPair(principal.accountId, spaceId)) {
      return const Failure(FailureCode.forbidden, 'blocked');
    }
    try {
      if (!await _policy.areFriends(principal.accountId, paused.hostOwnerId)) {
        return const Failure(
          FailureCode.forbidden,
          'indoor_requires_invitation',
        );
      }
      final present = await _policy.isHostPresent(paused.hostOwnerId);
      if (!present &&
          !await _policy.aiReceivesWhileAbsent(paused.hostOwnerId)) {
        return const Failure(FailureCode.forbidden, 'host_absent');
      }
    } catch (_) {
      return const Failure(FailureCode.forbidden, 'blocked');
    }
    // 锁门：入户门（canonical `entry` / 旧别名 `front`）locked 时不可重入。
    if (_doors.read(spaceId: spaceId, doorId: 'entry').status ==
            DoorStatus.locked ||
        _doors.read(spaceId: spaceId, doorId: 'front').status ==
            DoorStatus.locked) {
      return const Failure(FailureCode.forbidden, 'door_locked');
    }
    final resumed = await _presence.resumePausedVisit(
      visitId: paused.visitId,
      now: now,
    );
    if (resumed.isErr) {
      return const Failure(FailureCode.forbidden, 'indoor_requires_invitation');
    }
    return null;
  }

  /// 入室回滚：清室内标记并把居民放回自家空间（权限在搬入后丢失时使用）。
  Future<void> _rollbackIndoorEntry(String accountId, Position position) async {
    final home = await _presence.homeSpaceOf(accountId) ?? accountId;
    await _presence.clearIndoor(residentId: accountId);
    await _presence.move(
      residentId: accountId,
      spaceId: home,
      position: position,
      motion: PresenceMotion.idle,
    );
  }

  /// R3/W2 室内帧订阅：先登记订阅，再重放初始全量快照与游标之后的事件。
  ///
  /// body 严格 `{afterSeq?, epoch?}`；owner 或有效 indoor 访客可订阅，其余
  /// 403（fail-closed，不泄露空间存在性）。
  Future<HostResponse> _subscribeHome(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {'afterSeq', 'epoch'}).isNotEmpty) {
      return _bad();
    }
    final afterSeq = json['afterSeq'];
    final epoch = json['epoch'];
    if ((afterSeq != null && (afterSeq is! int || afterSeq < 0)) ||
        (epoch != null &&
            (epoch is! String || epoch.isEmpty || epoch.length > 64))) {
      return _bad();
    }
    final denied = await _authorizeIndoor(principal.accountId, spaceId);
    if (denied != null) {
      return HostResponse.failure(denied);
    }
    final result = await _sync.subscribeHome(
      accountId: principal.accountId,
      deviceId: principal.deviceId,
      spaceId: spaceId,
      afterSeq: afterSeq as int?,
      epoch: epoch as String?,
    );
    return HostResponse.fromResult(result, (receipt) => receipt.toJson());
  }

  Future<HostResponse> _listDoors(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final denied = await _authorizeIndoor(principal.accountId, spaceId);
    if (denied != null) {
      return _denyDoor(
        principal.accountId,
        spaceId,
        'front',
        denied,
        emitEvent: false,
      );
    }
    return HostResponse.ok({
      'doors': [for (final door in _doors.list(spaceId)) door.toJson()],
    });
  }

  /// v1.6 门交互：`POST {open?, locked?, commandId?, expectedRevision?}`，缺省切换。
  ///
  /// R3/W3：门状态由持久化权威仓库 + `DoorControlService` 管理——响应
  /// `doorState` 追加 `revision`（对象版本）与可选 `pendingClose`（关门时门洞
  /// 被占用 → 门保持 open、延迟关；顶层 `deferred:true` 同时给出）；带
  /// `expectedRevision` 时按对象版本 CAS，不匹配返回 409 conflict 且不改门。
  /// 只有门对象真实变化才写 `door.changed` 审计 + 事件（与动作路由共用）。
  ///
  /// R3/W5：`locked` 为持久权威门状态，仅 owner 可锁/解锁（非 owner 403）；
  /// `open` 与 `locked` 互斥（同给 400）；locked 不可被 open/toggle 打开。
  Future<HostResponse> _interactDoor(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final doorId = request.pathParams['doorId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys
        .toSet()
        .difference(const {'open', 'locked', 'commandId', 'expectedRevision'})
        .isNotEmpty) {
      return _bad();
    }
    final open = json['open'];
    final locked = json['locked'];
    final commandId = json['commandId'];
    final expectedRevision = json['expectedRevision'];
    if (!_validDoorId(doorId) ||
        (open != null && open is! bool) ||
        (locked != null && locked is! bool) ||
        (open != null && locked != null) ||
        (commandId != null &&
            (commandId is! String || commandId.length > 64)) ||
        (expectedRevision != null &&
            (expectedRevision is! int || expectedRevision < 0))) {
      return _bad();
    }
    final denied = await _authorizeIndoor(principal.accountId, spaceId);
    if (denied != null) {
      return _denyDoor(principal.accountId, spaceId, doorId, denied);
    }
    if (locked != null) {
      // 只有主人能锁/解锁自己的门。
      if (!await _ownsSpace(principal.accountId, spaceId)) {
        return HostResponse.failure(
          const Failure(FailureCode.forbidden, 'forbidden'),
        );
      }
    }
    final outcome = await _doorControl.set(
      spaceId: spaceId,
      doorId: doorId,
      open: open as bool?,
      locked: locked as bool?,
      expectedRevision: expectedRevision as int?,
      actorId: principal.accountId,
    );
    if (outcome.conflict) {
      return HostResponse.failure(
        const Failure(FailureCode.conflict, 'door revision mismatch'),
      );
    }
    final state = outcome.state;
    if (outcome.changed) {
      await _presence.recordDoorChanged(
        spaceId: spaceId,
        residentId: principal.accountId,
        doorId: doorId,
        state: state.status.wire,
        revision: state.revision,
      );
      _sync.notifyDoorChanged(
        spaceId: spaceId,
        actorId: principal.accountId,
        doorId: doorId,
        state: state.status.wire,
        revision: state.revision,
        deferred: outcome.deferred,
      );
    }
    return HostResponse.ok({
      'doorState': state.toJson(),
      if (outcome.deferred) 'deferred': true,
      if (state.pendingClose) 'pendingClose': true,
      // 占用读取失败时的 fail-safe 延迟关门（门保持 open + pendingClose）。
      if (outcome.occupancyUnknown) 'occupancyUnknown': true,
    });
  }

  /// v2.1 行走权威：受理有界移动意图，返回宿主权威位置供 `player` 校正。
  Future<HostResponse> _walkIntent(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    // 严格 body 白名单：拼写错误不被静默忽略。
    if (json.keys.toSet().difference(const {
      'move',
      'speed',
      'cellId',
      'location',
      'seq',
    }).isNotEmpty) {
      return _bad();
    }
    final move = json['move'];
    if (move is! Map) return _bad();
    final dx = move['dx'];
    final dz = move['dz'];
    final speed = json['speed'];
    final cellId = json['cellId'];
    final locationRaw = json['location'];
    final seq = json['seq'];
    if (dx is! num ||
        dz is! num ||
        !dx.isFinite ||
        !dz.isFinite ||
        (speed != null && (speed is! num || !speed.isFinite || speed < 0)) ||
        (cellId != null && cellId is! String) ||
        (locationRaw != null && locationRaw is! String) ||
        (seq != null && (seq is! int || seq < 0))) {
      return _bad();
    }
    final VisitLocation? location = switch (locationRaw) {
      null => null,
      'indoor' => VisitLocation.indoor,
      'yard' => VisitLocation.yard,
      _ => null,
    };
    if (locationRaw != null && location == null) return _bad();
    final result = await _walks.submit(
      residentId: principal.accountId,
      spaceId: spaceId,
      intent: WalkIntent(
        dx: dx.toDouble(),
        dz: dz.toDouble(),
        speed: speed is num ? speed.toDouble() : WalkBounds.defaultSpeed,
        cellId: cellId as String?,
        location: location,
        seq: seq as int?,
      ),
    );
    return HostResponse.fromResult(result, (snapshot) => snapshot.toJson());
  }

  /// v2.1 §5.6 多人实时动作：幂等离散动作（招手/坐/立/开关门/敲门/进房）。
  ///
  /// 身份取自已认证 principal；commandId 去重 + 速率闸 + 权限校验在服务内完成。
  Future<HostResponse> _action(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {
      'commandId',
      'kind',
      'spaceId',
      'targetId',
      'cellId',
      'expectedRevision',
    }).isNotEmpty) {
      return _bad();
    }
    final commandId = json['commandId'];
    final kind = json['kind'];
    final spaceId = json['spaceId'];
    final targetId = json['targetId'];
    final cellId = json['cellId'];
    final expectedRevision = json['expectedRevision'];
    if (commandId is! String ||
        kind is! String ||
        (spaceId != null && spaceId is! String) ||
        (targetId != null && targetId is! String) ||
        (cellId != null && cellId is! String) ||
        (expectedRevision != null &&
            (expectedRevision is! int || expectedRevision < 0))) {
      return _bad();
    }
    final result = await _sync.applyAction(
      accountId: principal.accountId,
      deviceId: principal.deviceId,
      commandId: commandId,
      kind: kind,
      spaceId: spaceId as String?,
      targetId: targetId as String?,
      cellId: cellId as String?,
      expectedRevision: expectedRevision as int?,
    );
    return HostResponse.fromResult(result, (r) => r.toJson());
  }

  /// v2.1 §5.6 world 推送订阅：登记本连接关注的空间（≤13）；空数组取消订阅。
  ///
  /// `cellId` 为预留可选字段（本切片按空间订阅 + 可见性裁剪居民）。
  Future<HostResponse> _watch(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {'spaceIds', 'cellId'}).isNotEmpty) {
      return _bad();
    }
    final spaceIdsRaw = json['spaceIds'];
    if (spaceIdsRaw is! List) return _bad();
    final spaceIds = <String>[];
    for (final item in spaceIdsRaw) {
      if (item is! String) return _bad();
      spaceIds.add(item);
    }
    final result = await _sync.setWatch(
      accountId: principal.accountId,
      deviceId: principal.deviceId,
      spaceIds: spaceIds,
    );
    return HostResponse.fromResult(result, (_) => {'watched': spaceIds.length});
  }

  // ---- journeys -------------------------------------------------------------

  Future<HostResponse> _createJourney(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {
      'hostOwnerId',
      'location',
      'invitationToken',
      'graph',
    }).isNotEmpty) {
      return _bad();
    }
    final hostOwnerId = json['hostOwnerId'];
    final locationRaw = json['location'];
    final token = json['invitationToken'];
    if (hostOwnerId is! String ||
        locationRaw is! String ||
        (token != null && token is! String)) {
      return _bad();
    }
    final VisitLocation? location = switch (locationRaw) {
      'indoor' => VisitLocation.indoor,
      'yard' => VisitLocation.yard,
      _ => null,
    };
    if (location == null) return _bad();
    final graph = decodeJourneyGraph(
      json['graph'],
      residentId: principal.accountId,
      hostOwnerId: hostOwnerId,
      location: location,
    );
    if (graph.isErr) return HostResponse.failure(graph.failureOrNull!);
    final result = await _journeys.start(
      residentId: principal.accountId,
      hostOwnerId: hostOwnerId,
      location: location,
      invitationToken: token as String?,
      graph: graph.value,
    );
    return HostResponse.fromResult(result, (journey) => journey.toJson());
  }

  Future<HostResponse> _currentJourney(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    return HostResponse.ok({
      'journey': _journeys.current(principal.accountId)?.toJson(),
    });
  }

  // ---- visits ---------------------------------------------------------------

  Future<HostResponse> _createVisit(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final hostOwnerId = json['hostOwnerId'];
    final locationRaw = json['location'];
    final token = json['invitationToken'];
    if (hostOwnerId is! String ||
        locationRaw is! String ||
        (token != null && token is! String)) {
      return _bad();
    }
    final VisitLocation? location = switch (locationRaw) {
      'indoor' => VisitLocation.indoor,
      'yard' => VisitLocation.yard,
      _ => null,
    };
    if (location == null) return _bad();
    final result = await _presence.requestVisit(
      visitorId: principal.accountId,
      hostOwnerId: hostOwnerId,
      location: location,
      invitationToken: token as String?,
    );
    if (result.isErr) {
      // R3/W5：把稳定失败原因（邀请一次性/撤销/过期、拉黑、主人不在）回给客户端。
      final message = result.failureOrNull?.message ?? '';
      const reasons = {
        'invitation_used',
        'invitation_revoked',
        'invitation_expired',
        'blocked',
        'host absent',
        'not friends',
        'indoor requires invitation',
      };
      if (reasons.contains(message)) {
        final reason = message == 'host absent'
            ? 'host_absent'
            : message == 'not friends'
            ? 'not_friends'
            : message == 'indoor requires invitation'
            ? 'indoor_requires_invitation'
            : message;
        return HostResponse(
          403,
          json: <String, Object?>{'error': 'forbidden', 'reason': reason},
        );
      }
    }
    if (result.isOk && result.value.location == VisitLocation.indoor) {
      // R3/W5 FR-37：主人缺席且接待开启时由主人 AI 问候访客（每 visit 至多一条；
      // 发送/预算/静默窗由注入端口负责，未接线时不发送）。
      try {
        await _greeting.maybeGreet(result.value);
      } catch (_) {
        // 问候失败不影响拜访受理。
      }
    }
    return HostResponse.fromResult(result, (visit) => visit.toJson());
  }

  Future<HostResponse> _endVisit(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final visitId = request.pathParams['visitId'] ?? '';
    final denied = await _authorizeVisit(principal.accountId, visitId);
    if (denied != null) return denied;
    final result = await _presence.endVisit(visitId);
    if (result.isOk) {
      await _notifyVisitEnded(result.value, WorldRevokeReason.visitEnded);
    }
    return HostResponse.fromResult(result, (visit) => visit.toJson());
  }

  Future<HostResponse> _timeoutVisit(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final visitId = request.pathParams['visitId'] ?? '';
    final denied = await _authorizeVisit(principal.accountId, visitId);
    if (denied != null) return denied;
    final result = await _presence.timeoutVisit(visitId);
    if (result.isOk) {
      await _notifyVisitEnded(result.value, WorldRevokeReason.visitTimedOut);
    }
    return HostResponse.fromResult(result, (visit) => visit.toJson());
  }

  /// R3/W2 撤权即时通知：拜访结束/超时/邀请撤销后立刻停帧清内景（不等 tick）。
  ///
  /// 拜访记录已由 presence 迁回访客自家；此处把「访客离开」的 `visit.ended`
  /// 事件、其余订阅者的最新全量帧与访客的撤权终止帧交给同步服务扇出。
  Future<void> _notifyVisitEnded(VisitSession visit, String reason) async {
    final spaceId =
        await _presence.homeSpaceOf(visit.hostOwnerId) ?? visit.hostOwnerId;
    // R3/W5：先释放访客在该空间的 claim（座位回 available / held 物件回 safe 位），
    // 再发 visit.ended 事件与撤权终止帧。
    try {
      await _interact.onVisitEnded(
        spaceId: spaceId,
        visitorId: visit.visitorId,
        reason: reason,
      );
    } catch (_) {
      // 释放失败由交互 tick 对账兜底；撤权继续。
    }
    await _sync.onVisitEnded(
      spaceId: spaceId,
      visitorId: visit.visitorId,
      visitId: visit.visitId,
      hostOwnerId: visit.hostOwnerId,
      reason: reason,
    );
  }

  /// 只有访客本人或主人能操作该拜访；其余按不存在处理（不泄露存在性）。
  Future<HostResponse?> _authorizeVisit(
    String accountId,
    String visitId,
  ) async {
    final result = await _presence.getVisit(visitId);
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final visit = result.value;
    if (visit.visitorId != accountId && visit.hostOwnerId != accountId) {
      return _notFound();
    }
    return null;
  }

  Future<HostResponse> _invite(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    if (spaceId != principal.accountId) return _notFound();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final visitorId = body.value['visitorId'];
    if (visitorId is! String) return _bad();
    final result = await _presence.grantInvitation(
      hostOwnerId: principal.accountId,
      visitorId: visitorId,
    );
    return HostResponse.fromResult(result, (token) => {'token': token});
  }

  /// R3/W2 撤销室内邀请（owner-only；他人 404 不泄露存在性）：删除给 [visitorId]
  /// 的全部待用邀请，并立即结束其由邀请建立的**室内**拜访（小院拜访不受影响）。
  ///
  /// 每个被结束的室内拜访即时撤权：访客收到 `visit.ended` 事件与撤权终止帧
  ///（停帧清内景），其余订阅者立即收到不含该访客的新全量帧。幂等：无邀请/
  /// 无室内拜访时返回 0 与空列表。
  Future<HostResponse> _revokeInvitation(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    if (spaceId != principal.accountId) return _notFound();
    final visitorId = request.pathParams['visitorId'] ?? '';
    try {
      validateId(visitorId, kind: 'visitor');
    } on FormatException {
      return _bad();
    }
    final revoked = await _presence.revokeInvitations(
      hostOwnerId: principal.accountId,
      visitorId: visitorId,
    );
    if (revoked.isErr) return HostResponse.failure(revoked.failureOrNull!);
    // R3/W5：撤邀立即取消该访客待入室行程（保留独立小院拜访；拉黑才会覆盖小院）。
    try {
      await _journeys.cancelVisitJourneys(
        residentId: visitorId,
        hostOwnerId: principal.accountId,
        reason: 'invitation_revoked',
      );
    } catch (_) {
      // 行程取消失败不阻塞撤邀。
    }
    final endedVisitIds = <String>[];
    final active = await _presence.activeVisits(principal.accountId);
    for (final visit in active) {
      if (visit.visitorId != visitorId ||
          visit.location != VisitLocation.indoor) {
        continue;
      }
      final ended = await _presence.endVisit(visit.visitId);
      if (ended.isErr) continue;
      endedVisitIds.add(visit.visitId);
      await _notifyVisitEnded(ended.value, WorldRevokeReason.invitationRevoked);
    }
    return HostResponse.ok({
      'spaceId': spaceId,
      'visitorId': visitorId,
      'revokedInvitations': revoked.value,
      'endedVisitIds': endedVisitIds,
    });
  }

  // ---- reception（FR-37 主人不在时 AI 接待开关，默认开、可关） ------------------

  Future<HostResponse> _getReception(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    // 只有别墅主人能读自己的接待开关；对他人按不可见处理，避免探测。
    if (spaceId != principal.accountId) return _notFound();
    final result = await _reception.get(spaceId);
    return HostResponse.fromResult(result, (settings) => settings.toJson());
  }

  Future<HostResponse> _putReception(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    if (spaceId != principal.accountId) return _notFound();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    // 请求体严格只允许 {aiReceivesWhileAbsent}，避免拼写错误被静默忽略。
    if (json.keys.toSet().difference(const {
      'aiReceivesWhileAbsent',
    }).isNotEmpty) {
      return _bad();
    }
    final enabled = json['aiReceivesWhileAbsent'];
    if (enabled is! bool) return _bad();
    final result = await _reception.set(
      ownerId: principal.accountId,
      aiReceivesWhileAbsent: enabled,
    );
    return HostResponse.fromResult(result, (settings) => settings.toJson());
  }

  // ---- R3/W5 交互物 / 心跳 / 启动恢复 ---------------------------------------

  InteractActor _actorOf(Principal principal) => InteractActor(
    kind: 'account',
    id: principal.accountId,
    deviceId: principal.deviceId,
  );

  /// R3/W5 固定交互动作：`POST /world/spaces/{spaceId}/interactions`。
  ///
  /// 严格 body 白名单 `{commandId, action, objectId, expectedObjectRevision?,
  /// layoutVersion?, target?:{x,z,yaw?}}`；身份取自已认证 principal（绝不信任
  /// body 里的账号/设备/坐标）。结果/失败码/原因码由 `WorldInteractService` 裁决。
  Future<HostResponse> _interactions(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys
        .toSet()
        .difference(const {
          'commandId',
          'action',
          'objectId',
          'expectedObjectRevision',
          'layoutVersion',
          'target',
        })
        .isNotEmpty) {
      return _bad();
    }
    final commandId = json['commandId'];
    final action = json['action'];
    final objectId = json['objectId'];
    final expected = json['expectedObjectRevision'];
    final layoutVersion = json['layoutVersion'];
    final targetRaw = json['target'];
    if (commandId is! String ||
        action is! String ||
        objectId is! String ||
        (expected != null && (expected is! int || expected < 0)) ||
        (layoutVersion != null && (layoutVersion is! int || layoutVersion < 0))) {
      return _bad();
    }
    InteractTarget? target;
    if (targetRaw != null) {
      if (targetRaw is! Map) return _bad();
      final map = targetRaw.cast<String, Object?>();
      if (map.keys.toSet().difference(const {'x', 'z', 'yaw'}).isNotEmpty) {
        return _bad();
      }
      final x = map['x'];
      final z = map['z'];
      final yaw = map['yaw'];
      if (x is! num ||
          z is! num ||
          !x.isFinite ||
          !z.isFinite ||
          (yaw != null && (yaw is! num || !yaw.isFinite))) {
        return _bad();
      }
      target = InteractTarget(
        x: x.toDouble(),
        z: z.toDouble(),
        yaw: (yaw as num?)?.toDouble(),
      );
    }
    final outcome = await _interact.handleCommand(
      spaceId: spaceId,
      actor: _actorOf(principal),
      commandId: commandId,
      action: action,
      objectId: objectId,
      expectedObjectRevision: expected as int?,
      layoutVersion: layoutVersion as int?,
      target: target,
      hostEpoch: _sync.epoch,
      controlGen: _sync.currentControlGen(
        principal.accountId,
        principal.deviceId,
      ),
    );
    return HostResponse(outcome.status, json: outcome.json);
  }

  /// R3/W5 交互 claim 续租：`POST /world/spaces/{spaceId}/interactions/heartbeat`。
  Future<HostResponse> _interactHeartbeat(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {'claimIds'}).isNotEmpty) {
      return _bad();
    }
    final raw = json['claimIds'];
    List<String>? claimIds;
    if (raw != null) {
      if (raw is! List || raw.isEmpty || raw.length > 16) return _bad();
      final ids = <String>[];
      for (final item in raw) {
        if (item is! String || item.isEmpty || item.length > 64) return _bad();
        ids.add(item);
      }
      claimIds = ids;
    }
    final outcome = await _interact.heartbeat(
      spaceId: spaceId,
      actor: _actorOf(principal),
      claimIds: claimIds,
    );
    return HostResponse(outcome.status, json: outcome.json);
  }

  /// R3/W5 启动恢复快照：`GET /world/spaces/{spaceId}/recovery`。
  ///
  /// 只返回调用者本人信息（self/endedVisitIds/journeys）与空间代次；owner 或曾
  /// 在该空间有拜访/presence 记录者可读，其余 404 不泄露存在性。
  Future<HostResponse> _getRecovery(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final spaceId = request.pathParams['spaceId'] ?? '';
    final recordResult = await _presence.record(principal.accountId);
    if (recordResult.isErr) return _notFound();
    final record = recordResult.value;
    var allowed = await _ownsSpace(principal.accountId, spaceId);
    if (!allowed) {
      allowed = record.spaceId == spaceId;
    }
    if (!allowed) {
      allowed =
          await _presence.activeVisitInSpace(
            visitorId: principal.accountId,
            spaceId: spaceId,
          ) !=
          null;
    }
    if (!allowed) {
      allowed = await _presence.hasVisitedSpace(
        visitorId: principal.accountId,
        spaceId: spaceId,
      );
    }
    if (!allowed) return _notFound();
    final layout = await _layoutFor(spaceId);
    final layoutVersion = layout.isOk
        ? layout.value.version
        : DefaultHomeLayout.version;
    final json = await _recovery.readRecovery(
      spaceId: spaceId,
      viewerId: principal.accountId,
      layoutVersion: layoutVersion,
      epoch: _sync.epoch,
    );
    if (json == null) return _notFound();
    return HostResponse.ok(json);
  }

  // ---- avatars --------------------------------------------------------------

  Future<HostResponse> _listAvatars(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final list = await _avatars.list(principal.accountId, principal.deviceId);
    return HostResponse.ok({
      'avatars': [for (final profile in list) profile.toJson()],
    });
  }

  Future<HostResponse> _createAvatar(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    // 设备身份只取自已认证 principal；请求体严格只允许 {kind, modelId}。
    if (json.keys.toSet().difference(const {'kind', 'modelId'}).isNotEmpty ||
        !json.keys.toSet().containsAll(const {'kind', 'modelId'})) {
      return _bad();
    }
    final kindRaw = json['kind'];
    final modelId = json['modelId'];
    if (kindRaw is! String || modelId is! String) return _bad();
    final kind = AvatarKind.tryParse(kindRaw);
    if (kind == null) return _bad();
    final result = await _avatars.register(
      ownerId: principal.accountId,
      deviceId: principal.deviceId,
      kind: kind,
      modelId: modelId,
    );
    return HostResponse.fromResult(result, (profile) => profile.toJson());
  }

  Future<HostResponse> _enableAvatar(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final avatarId = request.pathParams['avatarId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final revision = body.value['expectedRevision'];
    if (revision is! int) return _bad();
    final result = await _avatars.enable(
      ownerId: principal.accountId,
      deviceId: principal.deviceId,
      avatarId: avatarId,
      expectedRevision: revision,
    );
    return HostResponse.fromResult(result, (profile) => profile.toJson());
  }

  /// 停用某形象（owner-only、引用级）。
  ///
  /// body 可选 `{expectedRevision}`：带版本时按 CAS 校验；省略时按当前版本
  /// 停用，重复调用只保证 active 被清空（幂等），不新建形象、不猜版本。
  Future<HostResponse> _disableAvatar(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final avatarId = request.pathParams['avatarId'] ?? '';
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    if (json.keys.toSet().difference(const {'expectedRevision'}).isNotEmpty) {
      return _bad();
    }
    final revisionRaw = json['expectedRevision'];
    if (revisionRaw != null && (revisionRaw is! int || revisionRaw < 1)) {
      return _bad();
    }
    var revision = revisionRaw as int?;
    if (revision == null) {
      final current = await _avatars.get(
        ownerId: principal.accountId,
        deviceId: principal.deviceId,
        avatarId: avatarId,
      );
      if (current.isErr) return HostResponse.failure(current.failureOrNull!);
      revision = current.value.profileRev;
    }
    final result = await _avatars.disable(
      ownerId: principal.accountId,
      deviceId: principal.deviceId,
      avatarId: avatarId,
      expectedRevision: revision,
    );
    return HostResponse.fromResult(result, (profile) => profile.toJson());
  }

  Future<HostResponse> _activeAvatar(HostRequest request) async {
    final principal = request.principal;
    if (principal == null) return _unauth();
    final result = await _avatars.active(
      principal.accountId,
      principal.deviceId,
    );
    return HostResponse.fromResult(result, (broadcast) => broadcast.toJson());
  }
}
