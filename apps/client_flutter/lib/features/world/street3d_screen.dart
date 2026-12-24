import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/friends_api.dart';
import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import 'home_sync.dart';
import 'public_vrm_service.dart';
import 'room_registration.dart';

import 'package:jingyu_client_kit/jingyu_client_kit.dart'
    show PublicVrmRef, PublicVrmResolutionKind, VrmDownloadCancellation;

import 'offline_home.dart';
import 'street3d_protocol.dart';
import 'street3d_quality.dart';
import 'street3d_source.dart';
import 'street3d_telemetry.dart';

/// Why the view that hosts the 3D page stopped working.
enum Street3DSurfaceFailureKind {
  /// The page could not be loaded.
  loadFailed,

  /// The WebView's renderer process went away.
  crashed,

  /// The WebView is too old for the page's message bridge.
  unsupported,
}

class Street3DSurfaceFailure {
  const Street3DSurfaceFailure(this.kind, [this.detail]);

  final Street3DSurfaceFailureKind kind;
  final String? detail;
}

/// The view the 3D street page runs in: an Android WebView
/// (street3d_android_surface.dart), or a fake in tests. Messages are the JSON
/// envelopes of PROTOCOL.md in packages/jingyu_street3d_web.
abstract interface class RoomFileSurface {
  Future<void> roomFiles(Map<String, String> files);
}

abstract interface class Street3DSurface {
  /// Envelopes the page posted, in order.
  Stream<String> get messages;

  Stream<Street3DSurfaceFailure> get failures;

  /// Sends one envelope; the surface holds it until the page has said hello.
  Future<void> send(String json);

  Future<void> pause();

  Future<void> resume();

  void dispose();
}

/// Builds the view for the page and reports its surface once it exists.
typedef Street3DSurfaceBuilder = Widget Function(
  BuildContext context,
  ValueChanged<Street3DSurface> onCreated,
);

/// The independent 3D street page (FR-12, M10): the signed-in account's villa,
/// its AIs' and its friends' villas on one street, with residents moving as
/// the host reports. Positions are read twice a second while the page is
/// visible and interpolated by the page.
class Street3DScreen extends StatefulWidget {
  const Street3DScreen({
    this.publicVrm,
    super.key,
    required this.source,
    required this.surfaceBuilder,
    this.homeRepository,
    this.presenceInterval = const Duration(milliseconds: 500),
    this.quality = street3dDefaultQuality,
    this.captureStats = false,
    this.telemetry,
    this.hostFriendState,
  });

  /// Null when there is no host connection.
  final Street3DDataSource? source;
  final PublicVrmService? publicVrm;

  /// 生产好友路由的当前状态（可信授权依据）。室内被宿主拒绝后，只有这里
  /// 观察到 `friends` 才会清除本地拒绝并重新鉴权；页面帧的到达顺序不参与
  /// 判断。null 表示没有宿主连接（离线/测试替身），此时不自动恢复。
  final Future<FriendState> Function(String ownerId)? hostFriendState;

  /// Null when the current test or host environment has no 3D surface.
  final Street3DSurfaceBuilder? surfaceBuilder;

  /// Optional cache-only own-home entry. Supplying this enables the street ↔
  /// interior transition without changing the existing source or host APIs.
  final OfflineHomeRepository? homeRepository;

  final Duration presenceInterval;

  /// Explicit W6 quality tier sent in hello-ack; the page keeps
  /// `renderScale = 1` and applies only this tier's pixel ratio and shadows.
  final Street3DQuality quality;

  /// W6 capture mode: when true, hello-ack asks for `statsIntervalMs = 1000`
  /// and the page's 1 Hz stats windows are collected. Release default is off.
  final bool captureStats;

  /// Where stats windows go; null uses [Street3DTelemetryController.instance].
  final Street3DTelemetryController? telemetry;

  @override
  State<Street3DScreen> createState() => _Street3DScreenState();
}

class _Problem {
  const _Problem(
    this.icon,
    this.title,
    this.detail, {
    this.tone = StatusTone.error,
    this.canRetry = true,
  });

  final IconData icon;
  final String title;
  final String detail;
  final StatusTone tone;
  final bool canRetry;

  static const unsupported = _Problem(
    Icons.view_in_ar_outlined,
    '这个平台还不能显示 3D 街区',
    '3D 街区需要 Android WebView 宿主；当前运行环境未提供该适配器。',
    tone: StatusTone.empty,
    canRetry: false,
  );
  static const offline = _Problem(
    Icons.cloud_off_outlined,
    '没有连接宿主',
    '街区里的别墅和居民位置都来自宿主；连接宿主后再打开。',
    tone: StatusTone.offline,
    canRetry: false,
  );
  static const offlineCacheEmpty = _Problem(
    Icons.home_outlined,
    '本机还没有街区缓存',
    '离线时只能查看本机加密缓存。先连接宿主读取一次街区，或到「世界」页编辑自己的别墅后再回来。',
    tone: StatusTone.empty,
  );
  static const unreachable = _Problem(
    Icons.cloud_off_outlined,
    '暂时连不上宿主',
    '读不到街区里的别墅。',
    tone: StatusTone.offline,
  );
  static const denied = _Problem(
    Icons.lock_outline,
    '无权读取街区',
    '登录状态可能已失效，请重新登录后再打开。',
    canRetry: false,
  );
  static const loadFailed = _Problem(
    Icons.error_outline,
    '读取街区失败',
    '宿主返回的街区数据无法使用。',
  );
  static const pageFailed = _Problem(
    Icons.error_outline,
    '3D 页面没有加载出来',
    '应用内置的街区页面加载失败。',
  );
  static const crashed = _Problem(
    Icons.error_outline,
    '3D 画面意外停止',
    'WebView 的渲染进程退出了。',
  );
  static const webViewTooOld = _Problem(
    Icons.system_update_outlined,
    'WebView 版本过旧',
    '请在系统里更新 Android System WebView 后再打开。',
    canRetry: false,
  );
  static const noWebGl = _Problem(
    Icons.error_outline,
    '这台设备不能显示 3D 画面',
    'WebView 无法创建 WebGL 画布。',
    canRetry: false,
  );
  static const mismatch = _Problem(
    Icons.system_update_outlined,
    '3D 页面和应用版本不一致',
    '请把应用更新到同一个版本。',
    canRetry: false,
  );
  static const pageError = _Problem(
    Icons.error_outline,
    '3D 街区出错了',
    '页面报告了无法继续的错误。',
  );

  static _Problem forLoadError(Object error) {
    if (error is! HostRequestException) return loadFailed;
    if (error.failure.details['offlineCacheEmpty'] == true) {
      return offlineCacheEmpty;
    }
    return switch (error.failure.code) {
      FailureCode.unauthenticated || FailureCode.forbidden => denied,
      FailureCode.unavailable => unreachable,
      _ => loadFailed,
    };
  }

  static _Problem forPageError(String code) => switch (code) {
    'webgl_unavailable' => noWebGl,
    'protocol_mismatch' => mismatch,
    _ => pageError,
  };
}

/// 最后一次转发给页面的门状态（revision 用于拒绝旧回显，内容用于去重）。
typedef _DoorEcho = ({
  int revision,
  String state,
  bool pendingClose,
  String? reason,
});

class _Street3DScreenState extends State<Street3DScreen>
    with WidgetsBindingObserver {
  /// Failed position reads in a row before the page says so.
  static const _quietFailures = 4;

  final _host = Street3DHostMessages();
  final _clock = Stopwatch()..start();
  Key _surfaceKey = UniqueKey();
  Street3DSurface? _surface;
  StreamSubscription<String>? _pageMessages;
  StreamSubscription<Street3DSurfaceFailure>? _surfaceFailures;
  StreamSubscription<WorldSnapshot>? _worldPush;
  Street3DStreet? _street;
  _Problem? _problem;
  Timer? _timer;
  String? _theme;
  int _loads = 0;
  int _lastT = 0;
  int _failedPolls = 0;
  final Map<String, int> _sentVersions = {};
  bool _acked = false;
  bool _laidOut = false;
  bool _ready = false;
  bool _paused = false;
  bool _polling = false;
  List<WorldPresenceRecord> _records = const <WorldPresenceRecord>[];
  String _herSignature = '';
  OfflineHomeSnapshot? _home;
  int _homeRoomIndex = 0;
  int _homeRequests = 0;
  WorldJourney? _journey;
  bool _journeyBusy = false;
  String? _visitNotice;

  /// R3/W3：最后一次 roomChange 使用的 seq（与 [_walkWatermark] 同属一条单调
  /// 序列，只增不减）。
  int _roomSeq = 0;

  /// R3/W3：页面 input 与宿主 walk/roomChange 响应共享的行走序号水位。
  ///
  /// 宿主按居民拒绝低于上次已受理 seq 的意图（409）：roomChange 必须取
  /// `max(水位, _roomSeq) + 1`，且页面下发的每个 input.seq 与每个宿主响应的
  /// seq 都计入水位。水位不随进出室内/页面重载而回退（宿主侧序号也不回退）。
  int _walkWatermark = 0;

  /// 已转发给页面的最高 `player` 校正 seq；更小的迟到响应直接丢弃。
  ///
  /// R3/W3 review：该水位在页面重载（hello）/进出室内时**不重置**。宿主按居民
  /// 单调递增 seq，新页面被受理的首个意图响应 seq ≥ 宿主已受理的最大 seq ≥ 本
  /// 值，因此持久门禁不会挡住新页面的首个权威校正，却能挡住重载前在途的旧响应。
  int _lastAppliedPlayerSeq = -1;

  /// 页面会话代次：hello（重载）/进入或离开室内时递增；在途请求携带发起时的
  /// 代次，响应回来若代次已变则丢弃（不再回写已重置的页面玩家）。
  int _playerEpoch = 0;

  /// 行走请求序号：只有最新发起的请求完成时才清理在途标记/补发 pending，
  /// 避免重载前旧请求的 finally 误清新页面请求的在途状态。
  int _walkRequestSerial = 0;

  /// 最近一次宿主权威室内位置（房间切换被拒时用来把页面拉回原房间/位置）。
  ({double x, double z, double? yaw, String? cellId})? _indoorPose;

  /// 当前室内已知的宿主权威门对象（进入回执 + 后续快照/门交互）。
  ///
  /// 随初始/重入 `home` 原子下发（`home.doors`），页面据此一次性恢复门；后续
  /// 变化仍逐条走 `door-state`（旧页面兼容）。
  List<WorldDoorState> _homeDoors = const <WorldDoorState>[];

  /// v1.4 local-player intent in flight; the newest pending intent wins.
  bool _walkInFlight = false;
  Street3DInput? _pendingWalk;

  /// R3/W3 重连恢复：断连冻结后重新订阅当前室内。
  ///
  /// 有界重试：立即一次，之后按 1s/2s/4s/8s（tick 计数）退避，共最多 5 次，覆盖
  /// runtime 事件流重连的 1s/2s/4s/8s 退避窗口（宿主在流关闭时清空订阅，过早
  /// 重新订阅的初始快照可能落在尚无流的连接上）。
  static const int _maxHomeResubscribeAttempts = 5;
  int _homeResubscribeAttempts = 0;
  int _homeResubscribeWaitTicks = 0;
  int _homeResubscribeToken = 0;
  bool _homeResubscribing = false;

  /// R3/W3 房间切换的 429 重试（宿主每 200ms 才受理一次行走意图）。
  static const int _maxRoomChangeAttempts = 3;
  static const Duration _roomChangeRetryDelay = Duration(milliseconds: 250);
  String? _pendingRoomChangeRoomId;
  int _roomChangeAttempt = 0;
  Timer? _roomRetryTimer;

  /// R3/W3 室内首页推送订阅与冻结心跳。
  StreamSubscription<HomeViewState>? _homeStates;
  StreamSubscription<HomeRevocation>? _homeRevocations;
  Timer? _homeTick;

  /// 当前内景是否来自宿主 enterHome（false = 本机缓存/默认自宅）。
  bool _homeOnline = false;

  /// 当前内景是否被宿主/本地判定冻结（仅在线内景）。
  bool _homeFrozen = false;

  /// 每扇门最后一次转发给页面的权威状态；更旧 revision 的回显直接丢弃。
  final Map<String, _DoorEcho> _doorEchoes = {};

  /// 最后一次 home-presence 的居民内容签名（相同内容不重复推送）。
  String _homePresenceSignature = '';
  final _roomReads = <String, VrmDownloadCancellation>{};
  final _roomKeys = <String, String>{};
  final _roomReady = <String, String>{};

  /// Old digests awaiting a successful replacement. Unlike a publish-local
  /// snapshot this survives failed attempts, pause/resume and surface rebuilds;
  /// a later version switch can add another retired digest without losing v1.
  final _roomRetiredModels = <String, Set<String>>{};

  /// 当前室内模型解析的授权/恢复代次：暂停、冻结恢复、重新鉴权都会递增。
  /// 在途回调只有代次仍相等时才能写 ready/缓存/登记。
  int _roomGen = 0;
  int _roomSurfaceGen = 0;
  final _roomFileOperations = <RoomFileSurface, Future<void>>{};

  /// 当前 surface 代次里强制清空失败的记录：完成后排队的登记必须拒绝写入
  /// 已失效视图；新一代 surface（如重试重建）不受旧代次记录影响。
  final _roomFileFailedGeneration = <RoomFileSurface, int>{};

  /// 每个 owner 当前在途读取所属代次与引用。
  final _roomReadGen = <String, int>{};

  /// 室内好友模型在瞬时离线/超时/暂不可用后的有界重试：每个被引用的 owner
  /// 记录已尝试次数与下一次重试时间，按 0.5s/1s/2s/4s 退避，最多 5 次
  /// （首次 + 4 次重试）；撤权、拉黑或引用消失时立即清掉该 owner 的计数。
  /// 恢复链路还会重新走宿主逐块复核（`PublicVrmService.resolveFriend`）。
  /// 预算按 owner+引用保留：同签名重发、其他居民/门变化不会重置它。
  static const int _maxRoomModelAttempts = 5;
  final _roomAttempts = <String, int>{};
  final _roomAttemptRef = <String, String>{};
  final _roomRetryAt = <String, DateTime>{};
  Timer? _roomModelRetryTimer;
  String _lastRoomRefSignature = '';

  /// 已明确撤权/拉黑/解除好友的 owner：不再自动重新解析；只有授权代次
  /// 前进或重建房间时才清除。
  final _deniedOwners = <String>{};
  final _roomAuthorizationGeneration = <String, int>{};

  /// 生产好友路由最近一次观察到的状态（按 owner 持久化）。重进房/重建视图
  /// 不重置基线，因此"仍是好友"不会在重进房时被误当作新的授权依据。
  final _hostFriendStates = <String, FriendState>{};

  /// 房间投影中缺失→重新出现 publicVrm、且最近好友路由为 friends 的 owner：
  /// 说明共享重新打开，允许再走一次生产好友路由确认。不是帧到达本身解锁。
  final _hostGrantArmed = <String>{};

  /// 最近一次发布的房间帧里携带 publicVrm 的 owner 集合。用来区分共享关闭后
  /// 重新打开（缺失→出现）与旧帧重投（一直存在）。
  final _lastPublicVrmPresence = <String>{};

  /// 生产好友路由确认过的授权代次。只有当前代次与本表相等时，页面帧才会
  /// 清除 [_deniedOwners]：测试/别处手工调 `restoreFriend`、单纯切版、重进
  /// 房、B 的变化或旧帧重投都只推进服务代次，不构成可信新授权依据。
  final _hostConfirmedGeneration = <String, int>{};
  Timer? _hostGrantTimer;
  bool _hostGrantPollInFlight = false;

  /// 重试预算用尽（仍被引用但多次离线失败）的 owner：保留引用与默认形象，
  /// 不再自动重试；引用变化/重连恢复时清除。
  final _roomGaveUp = <String>{};

  final _registration = RoomRegistration();
  final _registeredOwners = <String>{};

  void _resetRoomReads() {
    _roomGen += 1;
    for (final token in _roomReads.values) {
      token.cancel();
    }
    _roomReads.clear();
    _roomReadGen.clear();
    _roomKeys.clear();
    _roomReady.clear();
    _roomRetryAt.clear();
    // 拒绝、已用预算与授权代次是 owner+引用级证据，不能因为重建房间读取
    // 而丢弃：重新进入房间、页面重载、切版都不得让被拒/已耗尽的 A 借机
    // 复位。只有 A 自己的新引用、新授权依据（生产好友路由确认）或有效
    // 重连才清除它们。
    _lastRoomRefSignature = '';
    _roomModelRetryTimer?.cancel();
    _roomModelRetryTimer = null;
    _stopHostGrantPolling();
    // 好友路由确认的一次性凭据与待确认信号绑定当前房间会话：页面重载/
    // 重进房/切 surface 都必须重新走生产好友路由观察，不能凭旧凭据解锁。
    _hostConfirmedGeneration.clear();
    _hostGrantArmed.clear();
    // 新房间会话的第一帧必须重新视为“缺失→出现”，但仍须生产好友
    // 路由确认后才能清除 denial；旧会话的 presence 不得阻止重新观察。
    _lastPublicVrmPresence.clear();
  }

  void _clearRoomFiles() {
    _registration.invalidate();
    _registeredOwners.clear();
    _resetRoomReads();
    final Object? surface = _surface;
    if (surface is RoomFileSurface) {
      final generation = ++_roomSurfaceGen;
      unawaited(_clearNativeRoomFiles(surface, generation));
    }
  }

  /// Native file calls are serialized per surface. A delayed old clear can
  /// therefore never complete after and overwrite a newer registration.
  ///
  /// [expectedGeneration] fences the surface generation captured at call time:
  /// an operation that was queued for a view which has since been replaced
  /// (reload, detach, clear) must not touch the new view's files.
  Future<void> _setRoomFiles(
    RoomFileSurface surface,
    Map<String, String> files,
    int expectedGeneration, {
    int? registrationGeneration,
    bool failClosedClear = false,
  }) {
    final previous = _roomFileOperations[surface];
    final operation = () async {
      if (previous != null) {
        try {
          await previous;
        } catch (_) {
          // A failed older operation must not block the current surface fence,
          // but a failed mandatory clear for this generation still blocks any
          // registration queued behind it (checked below).
        }
      }
      if (!mounted || !identical(surface, _surface)) return;
      if (_roomSurfaceGen != expectedGeneration) return;
      if (files.isNotEmpty &&
          _roomFileFailedGeneration[surface] == expectedGeneration) {
        return;
      }
      if (registrationGeneration != null &&
          _registration.generation != registrationGeneration) {
        return;
      }
      try {
        await surface.roomFiles(files);
      } catch (_) {
        if (failClosedClear) {
          _roomFileFailedGeneration[surface] = expectedGeneration;
        }
        rethrow;
      }
    }();
    _roomFileOperations[surface] = operation;
    return operation.whenComplete(() {
      if (identical(_roomFileOperations[surface], operation)) {
        _roomFileOperations.remove(surface);
      }
    });
  }

  Future<void> _clearNativeRoomFiles(
    RoomFileSurface surface,
    int generation, {
    int? onExhaustedRegistrationGeneration,
  }) async {
    try {
      await _setRoomFiles(
        surface,
        const {},
        generation,
        failClosedClear: onExhaustedRegistrationGeneration == null,
      );
    } catch (_) {
      if (!mounted ||
          generation != _roomSurfaceGen ||
          !identical(surface, _surface)) {
        return;
      }
      if (onExhaustedRegistrationGeneration != null &&
          _registration.generation != onExhaustedRegistrationGeneration) {
        // 同一 surface 上已有更新的登记接替：旧 onExhausted 的清空延迟失败
        // 只属于旧登记代次，不得销毁/误关新会话，也不得阻断新登记写入。
        return;
      }
      // The current native fence failed closed. Detach the dead surface first so
      // no further registration/permission write can land on it, then surface an
      // explicit recoverable failure (retry rebuilds a fresh surface). An older
      // clear failure cannot reach here: its generation no longer matches.
      _detach();
      if (mounted) _fail(_Problem.pageFailed);
    }
  }

  /// 断连/冻结恢复后：把已就绪的好友模型视为待重新鉴权（清除就绪标记与
  /// 已登记文件），下一次 [_publishRoom] 会重新走宿主逐块复核；撤权/拉黑
  /// 或删除模型时，恢复后不会因旧缓存而复显。即使只有在途读取也必须取消
  /// 旧读取并作废旧代次回调（迟到首块/末块/旧登记不得写缓存、发布 ready
  /// 或复显）。重连给一轮新的重试预算。
  void _invalidateRoomReadyForReauth() {
    _registration.invalidate();
    final Object? surface = _surface;
    final surfaceGeneration = ++_roomSurfaceGen;
    _roomGen += 1;
    for (final token in _roomReads.values) {
      token.cancel();
    }
    _roomReads.clear();
    _roomReadGen.clear();
    _roomKeys.clear();
    _roomReady.clear();
    _registeredOwners.clear();
    // 重连恢复给一轮新的重试预算与重新鉴权机会。
    _roomGaveUp.clear();
    _roomAttempts.clear();
    _roomAttemptRef.clear();
    _roomRetryAt.clear();
    _roomModelRetryTimer?.cancel();
    _roomModelRetryTimer = null;
    // Fence old reads, registration callbacks, native permissions and ready at
    // the invalidation point itself; correctness must not await another publish.
    final home = _home;
    if (home != null) {
      _send(
        _host.homePresence(_nextT(), home.residents, readyOwners: const {}),
      );
    }
    if (surface is RoomFileSurface) {
      unawaited(_clearNativeRoomFiles(surface, surfaceGeneration));
    }
  }

  /// 计划一次室内模型重试（同一引用、同一 owner，有界）。达到上限后保留引用
  /// 与默认形象，不再自动重试；只有引用变化（撤权/拉黑/换模型）或有效重连
  /// （[_invalidateRoomReadyForReauth]）才会重置计数。
  void _scheduleRoomModelRetry(String id) {
    if (!mounted || _paused || _home == null) return;
    if (_roomRetryAt.containsKey(id)) return;
    final attempts = (_roomAttempts[id] ?? 0) + 1;
    if (attempts >= _maxRoomModelAttempts) {
      // 重试预算用尽：保留引用与默认形象，不再自动重试。把该 owner 记入
      // _roomGaveUp，使 _publishRoom 的同引用分支不再立刻重复解析（等待
      // 引用变化/重连恢复重新鉴权）。
      _roomAttempts[id] = attempts;
      _roomAttemptRef[id] = _roomKeys[id] ?? _roomAttemptRef[id] ?? '';
      _roomRetryAt.remove(id);
      _roomGaveUp.add(id);
      return;
    }
    _roomAttempts[id] = attempts;
    _roomAttemptRef[id] = _roomKeys[id] ?? _roomAttemptRef[id] ?? '';
    final delay = Duration(milliseconds: 500 * (1 << (attempts - 1)));
    _roomRetryAt[id] = DateTime.now().add(delay);
    _armRoomModelRetry();
  }

  void _armRoomModelRetry() {
    if (_roomModelRetryTimer != null) return;
    if (_paused || !mounted) return;
    final now = DateTime.now();
    DateTime? earliest;
    for (final due in _roomRetryAt.values) {
      if (earliest == null || due.isBefore(earliest)) earliest = due;
    }
    if (earliest == null) return;
    var remaining = earliest.difference(now);
    if (remaining.isNegative) remaining = Duration.zero;
    _roomModelRetryTimer = Timer(remaining, _onRoomModelRetryTick);
  }

  void _onRoomModelRetryTick() {
    _roomModelRetryTimer = null;
    if (!mounted || _paused || _home == null) return;
    // 定时器按最早到期的重试时间触发：本轮把所有已登记的重试窗口视为到期
    // （生产与测试环境都只依赖 Timer 的时长，不依赖墙钟比较）。
    final due = _roomRetryAt.keys.toList();
    for (final id in due) {
      _roomRetryAt.remove(id);
      // 引用已消失/已就绪：只清计划，不重新请求。
      if (!_roomKeys.containsKey(id) || _roomReady.containsKey(id)) continue;
      _roomKeys.remove(id);
    }
    if (due.isNotEmpty) _publishRoom(_home!.residents);
    _armRoomModelRetry();
  }

  /// 引用集合或某 owner 的引用变化时，重置该 owner 的重试计数。
  void _resetRoomAttempt(String id) {
    _roomAttempts.remove(id);
    _roomAttemptRef.remove(id);
    _roomRetryAt.remove(id);
    _roomGaveUp.remove(id);
    _clearRoomAttemptsIfEmpty();
  }

  void _clearRoomAttemptsIfEmpty() {
    if (_roomAttempts.isEmpty && _roomRetryAt.isEmpty) {
      _roomModelRetryTimer?.cancel();
      _roomModelRetryTimer = null;
    }
  }

  bool _roomDigestStillInUse(String modelId, String exceptOwnerId) {
    final referenced = _home?.residents.any(
      (resident) =>
          resident.record.residentId != exceptOwnerId &&
          resident.role == Street3DRole.friend &&
          resident.record.publicVrm?['sha256'] == modelId,
    );
    return (referenced ?? false) ||
        _roomReady.entries.any(
          (entry) => entry.key != exceptOwnerId && entry.value == modelId,
        );
  }

  /// 发布室内居民并管理好友模型的解析/登记/可见性。
  ///
  /// 同一个模型引用（同一 owner + sha）再次到达时：未就绪或处于重试窗口的
  /// owner 会重新向宿主逐块鉴权；已就绪的模型保持就绪直到引用变化或
  /// [_invalidateRoomReadyForReauth] 标回未就绪。
  void _publishRoom(List<Street3DResident> residents) {
    final service = widget.publicVrm;
    final Object? surface = _surface;
    if (surface is! RoomFileSurface || service == null) {
      _send(_host.homePresence(_nextT(), residents));
      return;
    }
    final keys = <String, String>{
      for (final r in residents)
        if (r.role == Street3DRole.friend && r.record.publicVrm != null)
          r.record.residentId: jsonEncode(r.record.publicVrm),
    };
    final refSignature = jsonEncode(keys);
    final refsChanged = refSignature != _lastRoomRefSignature;
    _lastRoomRefSignature = refSignature;
    if (refsChanged) {
      for (final id in _roomKeys.keys.toList()) {
        final previous = _roomKeys[id];
        if (previous == keys[id]) continue;
        if (previous != null && keys.containsKey(id)) {
          final retired = (jsonDecode(previous) as Map)['sha256'] as String;
          if (retired != (jsonDecode(keys[id]!) as Map)['sha256']) {
            _roomRetiredModels.putIfAbsent(id, () => <String>{}).add(retired);
          }
        }
        _roomReads.remove(id)?.cancel();
        _roomReadGen.remove(id);
        if (!keys.containsKey(id)) {
          unawaited(
            service.purgeRoomOwner(
              id,
              retain: (modelId) => _roomDigestStillInUse(modelId, id),
            ),
          );
        } else {
          // 仅真正替换引用时重置预算。引用消失必须保留 owner+ref 预算；
          // 取消读取、清 ready 与后面的退避清理仍照常执行。
          _resetRoomAttempt(id);
        }
        _roomKeys.remove(id);
        _roomReady.remove(id);
        _registeredOwners.remove(id);
      }
      for (final id in _roomAttempts.keys.toList()) {
        if (keys.containsKey(id)) continue;
        // 引用暂时消失只停止重试，不能清掉 owner+引用预算：旧 publicVrm 帧
        // 稍后重投（缺失→出现）不得因此获得新一轮请求。真正的新引用仍会在
        // 门控中按 _roomAttemptRef != ref 复位。
        _roomRetryAt.remove(id);
      }
      if (_roomRetryAt.isEmpty) {
        _roomModelRetryTimer?.cancel();
        _roomModelRetryTimer = null;
      }
    }
    // 共享投影缺失→重新出现：只有最近一次生产好友路由确认仍为 friends 才
    // 记为待确认。旧帧重投（publicVrm 一直存在）不会产生该信号。
    for (final id in keys.keys) {
      if (_lastPublicVrmPresence.contains(id)) continue;
      if (!_deniedOwners.contains(id) && !_roomGaveUp.contains(id)) continue;
      if (_hostFriendStates[id] == FriendState.friends) {
        _hostGrantArmed.add(id);
      }
    }
    _lastPublicVrmPresence
      ..clear()
      ..addAll(keys.keys);
    // 不携带当前引用的 owner 不能留存旧凭据。
    _hostConfirmedGeneration.removeWhere((id, _) => !keys.containsKey(id));
    // Authorization is owner-scoped. Another resident joining, leaving,
    // reordering or changing a reference must not clear A's refusal/budget.
    // A's own reference change is handled by _roomAttemptRef below for
    // transient failures.
    //
    // Only a generation confirmed by the production friend route counts as a
    // trusted new grant. Any other bump (a test calling restoreFriend, an
    // account-level unblock, a page reload) must leave the refusal in place:
    // the epoch alone is not evidence that the host will now serve bytes.
    for (final id in keys.keys) {
      final generation = service.authorizationGeneration(id);
      _roomAuthorizationGeneration[id] = generation;
      // 凭据一次性消费：只有"好友路由确认过的那个代次"能解锁一次。
      // 消费后即便后续帧仍携带相同引用、或再次推进代次，都必须重新确认。
      if (_hostConfirmedGeneration.remove(id) != generation) continue;
      _deniedOwners.remove(id);
      _resetRoomAttempt(id);
    }
    // 统一门控：撤销/拒绝、预算用尽、退避窗口、在途读取、暂停、已就绪——
    // 任一命中都不得为该 owner 创建新 token 或发起网络请求。撤权/拉黑/
    // 服务层拒绝立即撤下已登记文件与 ready 声明。
    final toStart = <String>[];
    for (final id in keys.keys) {
      final ref = keys[id]!;
      if (service.isDenied(id) || _deniedOwners.contains(id)) {
        _roomReads.remove(id)?.cancel();
        _roomReadGen.remove(id);
        _roomKeys.remove(id);
        _roomReady.remove(id);
        _registeredOwners.remove(id);
        if (service.isDenied(id)) _deniedOwners.add(id);
        continue;
      }
      // 预算按 owner+引用保留：引用真的变化（新 sha/新 assetId）才重置。
      final attemptRef = _roomAttemptRef[id];
      if (attemptRef != null && attemptRef.isNotEmpty && attemptRef != ref) {
        _resetRoomAttempt(id);
      }
      if (_roomGaveUp.contains(id)) {
        _roomKeys.remove(id);
        continue;
      }
      if (_roomRetryAt.containsKey(id)) continue;
      if (_roomReady.containsKey(id) && _roomKeys[id] == ref) continue;
      if (_roomReads.containsKey(id)) continue;
      if (_paused) continue;
      toStart.add(id);
    }
    for (final id in toStart) {
      final entry = keys[id]!;
      _roomKeys[id] = entry;
      final gen = _roomGen;
      _roomReadGen[id] = gen;
      final token = _roomReads[id] = VrmDownloadCancellation();
      final raw = jsonDecode(entry) as Map;
      final ref = PublicVrmRef(
        ownerId: id,
        assetId: raw['assetId'] as String,
        sha256: raw['sha256'] as String,
        sizeBytes: raw['sizeBytes'] as int,
      );
      unawaited(() async {
        try {
          final result = await service.resolveFriend(ref, cancellation: token);
          if (!mounted || token.isCancelled || _home == null) return;
          // 先记录明确拒绝，再移除在途标记或等待旧摘要清理；否则下一帧可
          // 在结果回调尚未分类时重复发起一次解析。
          if (!result.ready &&
              (result.kind == PublicVrmResolutionKind.blocked ||
                  const {
                    'blocked',
                    'revoked',
                    'not-friend',
                  }.contains(result.reason))) {
            _deniedOwners.add(id);
          }
          if (identical(_roomReads[id], token)) {
            _roomReads.remove(id);
            _roomReadGen.remove(id);
          }
          // 旧代次（暂停/冻结恢复后的迟到回调）不得写 ready 或发布。
          if (_roomGen != gen) return;
          if (!result.ready) {
            _roomReady.remove(id);
            if (result.reason == 'cancelled') {
              _roomKeys.remove(id);
              return;
            }
            final reason = result.reason ?? '';
            if (result.kind == PublicVrmResolutionKind.blocked ||
                reason == 'blocked' ||
                reason == 'revoked' ||
                reason == 'not-friend') {
              // 明确撤权/拉黑/解除好友：不自动重试，保留默认形象；只有引用
              // 或新帧按新授权重新到达时才重新鉴权。立即撤下页面已登记的
              // 文件与 ready 声明，避免复显。不递归重入解析。
              _roomKeys.remove(id);
              _roomReady.remove(id);
              _registeredOwners.remove(id);
              _deniedOwners.add(id);
              _resetRoomAttempt(id);
              if (mounted && _home != null) _publishRoom(_home!.residents);
              return;
            }
            if (const {'network', 'timeout', 'unavailable'}.contains(reason) ||
                reason.startsWith('download-failed:')) {
              // 宿主/网络瞬时失败（缓存复核探测或分块下载抛 network/timeout/
              // unavailable）：保留同一模型引用，按有界退避重试并重新向宿主
              // 逐块鉴权；受控缓存由服务层保留，恢复后需重新鉴权才可用。
              // 失败期间立即把模型从页面撤下（不再声明 ready）。
              _roomReady.remove(id);
              _registeredOwners.remove(id);
              // 先登记重试窗口再重发，防止 _publishRoom 的同引用分支立刻重复解析。
              _scheduleRoomModelRetry(id);
              _publishRoom(_home!.residents);
              return;
            }
            // 非瞬时失败（hash/size 不符、超大、非法引用等）：保留引用与默认
            // 形象，不自动重试，等引用变化或新帧重新鉴权。
            _roomKeys.remove(id);
            return;
          }
          _resetRoomAttempt(id);
          _roomReady[id] = ref.sha256;
          _publishRoom(_home!.residents);
          // 旧摘要清理放在新模型 ready/发布之后异步执行，避免缓存删除的
          // 磁盘 I/O 拖住用户可见的新模型登记；待清理集合跨重试/重建保留，
          // 若旧摘要仍被其他居民使用则继续保留，待后续成功发布再清理。
          final retiredModels =
              _roomRetiredModels[id]?.toList() ?? const <String>[];
          if (retiredModels.isNotEmpty) {
            unawaited(() async {
              for (final retiredModel in retiredModels) {
                if (retiredModel == ref.sha256 ||
                    _roomDigestStillInUse(retiredModel, id)) {
                  continue;
                }
                await service.forgetCachedModel(retiredModel);
                _roomRetiredModels[id]?.remove(retiredModel);
              }
              if (_roomRetiredModels[id]?.isEmpty ?? false) {
                _roomRetiredModels.remove(id);
              }
            }());
          }
        } catch (_) {
          if (token.isCancelled) return;
          if (_roomGen != gen) return;
          if (identical(_roomReads[id], token)) {
            _roomReads.remove(id);
            _roomReadGen.remove(id);
          }
          if (_roomKeys.containsKey(id)) _scheduleRoomModelRetry(id);
        }
      }());
    }
    // Remove withdrawn references immediately, before waiting for native I/O.
    _send(
      _host.homePresence(_nextT(), residents, readyOwners: _registeredOwners),
    );
    _syncHostGrantPolling();
    final ready = Map<String, String>.of(_roomReady);
    final surfaceGeneration = _roomSurfaceGen;
    final roomGeneration = _roomGen;
    unawaited(
      _registration.replace(
        onExhausted: () async {
          final exhaustedRegistrationGeneration = _registration.generation;
          if (!mounted ||
              !identical(surface, _surface) ||
              _roomSurfaceGen != surfaceGeneration ||
              _roomGen != roomGeneration ||
              _registration.generation != exhaustedRegistrationGeneration) {
            return;
          }
          _registeredOwners.clear();
          _send(_host.homePresence(_nextT(), residents, readyOwners: const {}));
          await _clearNativeRoomFiles(
            surface,
            surfaceGeneration,
            onExhaustedRegistrationGeneration: exhaustedRegistrationGeneration,
          );
        },
        register: () => _setRoomFiles(
          surface,
          {
            for (final digest in ready.values)
              '$digest.glb': service.roomPath(digest),
          },
          surfaceGeneration,
          registrationGeneration: _registration.generation,
        ),
        publish: () {
          if (!mounted ||
              !identical(surface, _surface) ||
              _roomSurfaceGen != surfaceGeneration ||
              _roomGen != roomGeneration) {
            return;
          }
          _registeredOwners.addAll(ready.keys);
          _send(
            _host.homePresence(
              _nextT(),
              residents,
              readyOwners: _registeredOwners,
            ),
          );
        },
      ),
    );
  }

  /// 被宿主拒绝/预算耗尽的居民：只有生产好友路由（[Street3DScreen.hostFriendState]）
  /// 观察到状态转换到 friends，或共享投影缺失→重新出现且好友路由仍为 friends
  /// 时，才确认一次新授权并重新鉴权。单纯旧帧重投/手动 restoreFriend 都不
  /// 构成可信新授权依据。
  void _syncHostGrantPolling() {
    final service = widget.publicVrm;
    final home = _home;
    if (widget.hostFriendState == null || service == null || home == null) {
      _stopHostGrantPolling();
      return;
    }
    final targets = _hostGrantTargets();
    if (targets.isEmpty || _paused) {
      _stopHostGrantPolling();
      return;
    }
    final start = _hostGrantTimer == null;
    if (start) {
      _hostGrantTimer = Timer.periodic(
        // 与存在轮询同一节奏；只在确有被拒居民且在室内时才跑。
        widget.presenceInterval,
        (_) => unawaited(_pollHostGrants()),
      );
    }
    if (start || _hostGrantArmed.isNotEmpty) {
      unawaited(_pollHostGrants());
    }
  }

  void _stopHostGrantPolling() {
    _hostGrantTimer?.cancel();
    _hostGrantTimer = null;
  }

  List<String> _hostGrantTargets() {
    final service = widget.publicVrm;
    final home = _home;
    if (service == null || home == null) return const [];
    final targets = <String>[];
    for (final r in home.residents) {
      if (r.role != Street3DRole.friend) continue;
      final id = r.record.residentId;
      if (service.isLocallyBlocked(id)) {
        _hostFriendStates.remove(id);
        _hostGrantArmed.remove(id);
        continue;
      }
      if (service.isDenied(id) ||
          _deniedOwners.contains(id) ||
          _roomGaveUp.contains(id)) {
        targets.add(id);
      }
    }
    return targets;
  }

  Future<void> _pollHostGrants() async {
    if (_hostGrantPollInFlight) return;
    final poll = widget.hostFriendState;
    final service = widget.publicVrm;
    final home = _home;
    final surface = _surface;
    if (poll == null ||
        service == null ||
        home == null ||
        surface == null ||
        _paused) {
      _stopHostGrantPolling();
      return;
    }
    final targets = _hostGrantTargets();
    if (targets.isEmpty) {
      _stopHostGrantPolling();
      return;
    }
    final keys = <String, String>{
      for (final r in home.residents)
        if (r.role == Street3DRole.friend && r.record.publicVrm != null)
          r.record.residentId: jsonEncode(r.record.publicVrm),
    };
    String? currentRef(String id) {
      for (final r in _home?.residents ?? const <Street3DResident>[]) {
        if (r.role == Street3DRole.friend &&
            r.record.residentId == id &&
            r.record.publicVrm != null) {
          return jsonEncode(r.record.publicVrm);
        }
      }
      return null;
    }

    final roomGeneration = _roomGen;
    final surfaceGeneration = _roomSurfaceGen;
    final homeSpaceId = home.layout.spaceId;
    // 居民位置变化会替换 _home 快照对象，但不改变房间会话。轮询应按
    // space/surface/room 代次判定，不能让移动帧反复饿死授权恢复。
    bool currentSession() =>
        mounted &&
        !_paused &&
        _home?.layout.spaceId == homeSpaceId &&
        identical(surface, _surface) &&
        _roomGen == roomGeneration &&
        _roomSurfaceGen == surfaceGeneration;

    _hostGrantPollInFlight = true;
    var granted = false;
    try {
      for (final id in targets) {
        if (!currentSession()) return;
        final expectedAuthorization = service.authorizationGeneration(id);
        final state = await poll(id);
        if (!currentSession() ||
            service.authorizationGeneration(id) != expectedAuthorization ||
            currentRef(id) != keys[id]) {
          return;
        }
        final previous = _hostFriendStates[id];
        _hostFriendStates[id] = state;
        if (state != FriendState.friends) {
          _hostGrantArmed.remove(id);
          continue;
        }
        // 第一次观察只记录基线，不视为新的授权；只有观察到非 friends→friends
        // 的真实转换，或共享投影缺失→重新出现（armed），才确认授权。
        final transitioned =
            previous != null && previous != FriendState.friends;
        final armed = _hostGrantArmed.contains(id);
        if (!keys.containsKey(id) || (!transitioned && !armed)) continue;
        _hostGrantArmed.remove(id);
        await service.confirmHostGrant(
          id,
          expectedAuthorizationGeneration: expectedAuthorization,
        );
        if (!currentSession() ||
            service.authorizationGeneration(id) != expectedAuthorization + 1 ||
            currentRef(id) != keys[id]) {
          return;
        }
        // 把"好友路由确认 + 授权代次推进"这一可信依据留给下一次发布帧消费；
        // 单纯切版/重进房/测试手工 restoreFriend 都不会写这条凭据。
        _hostConfirmedGeneration[id] = expectedAuthorization + 1;
        granted = true;
      }
    } catch (_) {
      // 路由瞬时失败：保持拒绝，下一轮再看。
    } finally {
      _hostGrantPollInFlight = false;
    }
    if (granted && currentSession()) {
      _publishRoom(_home!.residents);
    }
  }

  // ---- R3/W5 交互物 / 固定动作 / 心跳 / 访客内景 / 冷启动恢复 ----------------

  /// 当前在线内景的交互物全量（`home.objects` 与 `world.snapshot.objects`）。
  List<WorldObjectState> _homeObjects = const <WorldObjectState>[];

  /// 当前布局版本（`enterHome.layoutVersion`，缺省回退布局 version）。
  int _homeLayoutVersion = 0;

  /// 当前空间恢复代次（`enterHome.generation` / `world.snapshot.generation`）。
  int _homeGeneration = 0;

  /// 页面控制代次：每次重发 `home` 递增；`interact-state` 回显它，旧代次回包丢弃。
  int _controlGen = 0;

  /// 每次重发 `home` 递增的页内 epoch（整数，用于页面诊断/排序）。
  int _homeEpoch = 0;

  /// 最后一次下发 `object-state` 的内容签名（generation + layoutVersion + 对象）。
  String _objectStateSignature = '';

  /// 当前内景是否为好友家（经授权访客内景）；退出/撤权/切号即清空。
  bool _homeVisitor = false;

  /// 当前内景主人空间的显示名（访客内景标题/房间条用）。
  String? _homeHostLabel;

  /// 冷启动恢复读到的宿主安全点（`GET recovery.self`）；离开内景即清空。
  WorldSafePoint? _recoverySafePoint;

  /// 活跃 claim：claimId -> objectId。座位/手持每 2s 续租；断线立即清空。
  final Map<String, String> _activeClaims = <String, String>{};
  bool _claimsSynced = false;
  Timer? _heartbeatTimer;
  bool _heartbeatInFlight = false;

  /// 本 home 会话内 `requestId|action|objectId` -> commandId；重试复用同一幂等键。
  final Map<String, String> _interactCommandIds = <String, String>{};
  int _interactSerial = 0;

  /// 轻量交互提示（拒绝原因/冻结/恢复）；不新增底部大面板。
  String? _interactNotice;
  Timer? _interactNoticeTimer;

  /// 冷启动：本轮街区是否已查过 currentJourney（本地行程为空时也要查一次）。
  bool _journeyChecked = false;
  bool _restoringVisit = false;

  /// 冷启动重入只对同一段行程尝试一次（失败/被拒后不在每次轮询重复）。
  String? _visitRestoreKey;

  /// runtime 注入的室内首页控制器（离线/旧源为 null）。
  HomeSyncController? get _homeSync {
    final source = widget.source;
    return source is Street3DHomeSyncSource ? source.homeSync : null;
  }

  /// 数据源是否具备在线固定交互能力（hello-ack 的 `interactions` 开关）。
  bool get _sourceSupportsInteract {
    final source = widget.source;
    return source is Street3DInteractSource && source.interactAvailable;
  }

  /// R3/W5：当前是否可把页面动作转发给宿主（在线内景、未冻结、具备交互能力）。
  bool get _interactEnabled {
    if (_paused || _home == null || !_homeOnline || _homeFrozen) return false;
    return _sourceSupportsInteract;
  }

  /// 轻量提示（拒绝原因/冻结/恢复）；4 秒后自动收起，不新增底部大面板。
  void _showInteractNotice(String text) {
    if (!mounted) return;
    _interactNoticeTimer?.cancel();
    setState(() => _interactNotice = text);
    _interactNoticeTimer = Timer(const Duration(seconds: 4), () {
      _interactNoticeTimer = null;
      if (mounted && _interactNotice == text) {
        setState(() => _interactNotice = null);
      }
    });
  }

  void _stopHeartbeat() {
    _heartbeatTimer?.cancel();
    _heartbeatTimer = null;
    _heartbeatInFlight = false;
  }

  /// 离开/失败/切号/退出内景时清空全部交互态（不跨会话保留他人对象或占用）。
  void _resetInteractSession() {
    _stopHeartbeat();
    _activeClaims.clear();
    _claimsSynced = false;
    _homeObjects = const <WorldObjectState>[];
    _homeLayoutVersion = 0;
    _homeGeneration = 0;
    _objectStateSignature = '';
    _interactCommandIds.clear();
    _homeVisitor = false;
    _homeHostLabel = null;
    _recoverySafePoint = null;
    _interactNoticeTimer?.cancel();
    _interactNoticeTimer = null;
    _interactNotice = null;
  }

  /// 重发 `home` 时下发的宿主权威落位点：恢复安全点 → 最近权威位置 → 自身记录。
  WorldSafePoint? _safePointForHome() {
    final home = _home;
    if (home == null) return null;
    final recovery = _recoverySafePoint;
    if (recovery != null) return recovery;
    final pose = _indoorPose;
    if (pose != null) {
      return WorldSafePoint(
        x: pose.x,
        z: pose.z,
        yaw: pose.yaw,
        roomId: pose.cellId,
        cellId: pose.cellId,
      );
    }
    final selfId = _selfSpaceId;
    for (final resident in home.residents) {
      final record = resident.record;
      if (record.residentId == selfId &&
          record.spaceId == home.layout.spaceId) {
        return WorldSafePoint(
          x: record.x,
          z: record.z,
          yaw: record.yaw,
          roomId: record.cellId,
          cellId: record.cellId,
        );
      }
    }
    return null;
  }

  /// R3/W5 续租：每 2s 续租活跃 claim；首次进入/解冻后用 `claimIds=null` 发现
  /// 宿主侧仍属于本人的 claim（重连恢复后座位不自动恢复，但既有 claim 仍续租）。
  Future<void> _heartbeatTick({bool discover = false}) async {
    if (!mounted || _paused || _homeFrozen || !_acked) return;
    final home = _home;
    if (home == null || !_homeOnline) return;
    final source = widget.source;
    if (source is! Street3DInteractSource || !source.interactAvailable) return;
    if (_heartbeatInFlight) return;
    final ids = _activeClaims.keys.toList(growable: false);
    if (!discover && _claimsSynced && ids.isEmpty) return;
    _heartbeatInFlight = true;
    final spaceId = home.layout.spaceId;
    final session = _homeRequests;
    try {
      final result = await source.interactHeartbeat(
        spaceId: spaceId,
        claimIds: discover || ids.isEmpty ? null : ids,
      );
      if (!mounted ||
          _home == null ||
          _home!.layout.spaceId != spaceId ||
          _homeRequests != session ||
          !_homeOnline) {
        return;
      }
      if (result.expired) {
        // 至少一个 claim 已失效/不属于本人：清空本地预测，页面由随后的
        // object-state/重新 home 收敛，并提示原因。
        _activeClaims.clear();
        _claimsSynced = false;
        _showInteractNotice(street3dReasonText('claim_expired'));
        return;
      }
      _claimsSynced = true;
      if (discover || ids.isEmpty) {
        _activeClaims
          ..clear()
          ..addEntries(
            result.claims.map(
              (claim) => MapEntry(claim.claimId, claim.objectId),
            ),
          );
      } else {
        // 只保留宿主回执里仍存在的 claim；消失的 claim 不再续租。
        final alive = {for (final claim in result.claims) claim.claimId};
        _activeClaims.removeWhere((claimId, _) => !alive.contains(claimId));
      }
    } catch (_) {
      // 心跳失败静默；下一轮（或断连冻结）再处理，绝不本地假装成功。
    } finally {
      _heartbeatInFlight = false;
    }
  }

  void _startHeartbeat() {
    _stopHeartbeat();
    if (_home == null || !_homeOnline) return;
    final source = widget.source;
    if (source is! Street3DInteractSource || !source.interactAvailable) return;
    _claimsSynced = false;
    unawaited(_heartbeatTick(discover: true));
    _heartbeatTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(_heartbeatTick());
    });
  }

  /// 断线/宿主冻结：立即清本地座位/持物预测、停止续租并让页面挂起互动。
  void _suspendInteractionsForFreeze() {
    _activeClaims.clear();
    _claimsSynced = false;
    _stopHeartbeat();
    if (_acked) _send(_host.pause());
  }

  /// 解冻：页面恢复后整份重发 `home`（对象/安全点以宿主为准，座位不自动恢复）。
  void _resumeInteractionsFromFreeze() {
    if (_acked) _send(_host.resume());
    _startHeartbeat();
  }

  /// 街区在线行走（v1.4）：离线街区与室内场景都不提交街区位置。
  bool get _streetWalkEnabled {
    final source = widget.source;
    if (source is! Street3DWalkSource || !source.walkAvailable) return false;
    if (_paused || _home != null) return false;
    final street = _street;
    return street != null && !street.offline;
  }

  /// R3/W3 室内在线行走：只有宿主权威内景 + 室内行走能力才开启。
  bool get _indoorWalkEnabled {
    if (_paused || _home == null || !_homeOnline) return false;
    final source = widget.source;
    return source is Street3DIndoorWalkSource && source.indoorWalkAvailable;
  }

  /// Whether the page should report joystick input (v1.4 `config.walk`).
  ///
  /// Street walking needs an online walk source; W3 adds indoor walking when
  /// the source implements [Street3DIndoorWalkSource]. Offline streets and
  /// cache-only interiors keep a local-only player.
  bool get _walkEnabled => _streetWalkEnabled || _indoorWalkEnabled;

  /// 暂停/离开/失败时丢弃尚未提交的页面输入，恢复后不补发旧意图。
  void _clearWalkInput() {
    _pendingWalk = null;
  }

  void _finishWalk(int serial) {
    // 重载/切房后旧请求的 finally 不得清理新请求的在途状态或补发已丢弃的输入。
    if (serial != _walkRequestSerial) return;
    _walkInFlight = false;
    final pending = _pendingWalk;
    _pendingWalk = null;
    if (pending != null && mounted && !_paused) _submitWalk(pending);
  }

  /// 记入共享行走水位（页面 input seq 与宿主响应 seq 都算）。
  void _noteWalkSeq(int seq) {
    if (seq > _walkWatermark) _walkWatermark = seq;
  }

  /// roomChange 的 seq：严格大于已见过的任何 input/响应/上次 roomChange。
  int _nextRoomWalkSeq() {
    final base = _walkWatermark > _roomSeq ? _walkWatermark : _roomSeq;
    final next = base + 1;
    _roomSeq = next;
    _walkWatermark = next;
    return next;
  }

  void _rememberIndoorPose(WorldPresenceRecord record, {String? fallbackCell}) {
    _indoorPose = (
      x: record.x,
      z: record.z,
      yaw: record.yaw,
      cellId: record.cellId ?? fallbackCell,
    );
  }

  /// 进入（重入）时的初始房间：优先恢复安全点的房间，其次宿主回执里自身记录的
  /// cellId（本人或访客本人）；有效且存在于布局才采用，否则回退第一间房。
  int _initialHomeRoomIndex(WorldHomeEntry entry, {WorldSafePoint? safe}) {
    final rooms = entry.layout.rooms;
    for (final id in [safe?.cellId, safe?.roomId]) {
      if (id == null) continue;
      final index = rooms.indexWhere((room) => room.roomId == id);
      if (index >= 0) return index;
    }
    final selfId = _selfSpaceId;
    for (final record in entry.positions) {
      if (record.residentId != selfId &&
          record.residentId != entry.layout.spaceId) {
        continue;
      }
      final cellId = record.cellId;
      if (cellId == null || cellId.isEmpty) continue;
      final index = rooms.indexWhere((room) => room.roomId == cellId);
      if (index >= 0) return index;
    }
    return 0;
  }

  /// 记住宿主权威门对象（进入回执/快照/门交互）；旧 revision 不回退。
  void _rememberHomeDoor(WorldDoorState door) {
    // 403 拒绝的 locked(rev 0) 只是提示，不是门对象状态，不写入 home.doors。
    if (door.state == 'locked' && door.revision == 0) return;
    final next = <String, WorldDoorState>{
      for (final existing in _homeDoors) existing.doorId: existing,
    };
    final prev = next[door.doorId];
    if (prev != null && door.revision < prev.revision) return;
    next[door.doorId] = door;
    _homeDoors = List<WorldDoorState>.unmodifiable(next.values);
  }

  void _rememberHomeDoors(Iterable<WorldDoorState> doors) {
    for (final door in doors) {
      _rememberHomeDoor(door);
    }
  }

  bool _stillInHome(String spaceId) =>
      mounted &&
      _home != null &&
      _homeOnline &&
      _home!.layout.spaceId == spaceId;

  void _cancelRoomChangeRetry() {
    _roomRetryTimer?.cancel();
    _roomRetryTimer = null;
    _pendingRoomChangeRoomId = null;
    _roomChangeAttempt = 0;
  }

  /// Forwards one bounded move intent to the host and echoes the authoritative
  /// position back to the page as `player`. Never invents a position itself.
  ///
  /// W3: while a host-authoritative interior is on screen, intents route to
  /// [Street3DIndoorWalkSource] with the current room cell and the correction
  /// carries `indoor:true` + `cellId`. Street intents keep the v1.4 shape.
  void _submitWalk(Street3DInput input) {
    _noteWalkSeq(input.seq);
    if (_home != null) {
      _submitIndoorWalk(input);
      return;
    }
    // 页面误把室内意图发到街区时，绝不拿房间局部坐标去驱动街区权威。
    if (input.indoor) return;
    final source = widget.source;
    if (source is! Street3DWalkSource || !_streetWalkEnabled) return;
    if (_walkInFlight) {
      _pendingWalk = input;
      return;
    }
    _walkInFlight = true;
    final epoch = _playerEpoch;
    final serial = ++_walkRequestSerial;
    unawaited(() async {
      try {
        final snapshot = await source.walk(
          dx: input.dx,
          dz: input.dz,
          seq: input.seq,
        );
        // 宿主响应 seq 是已受理水位的权威来源；即使随后被丢弃也计入水位。
        _noteWalkSeq(snapshot.seq);
        // 重载/进出室内前发出的请求：响应回来不得回写新页面。
        if (epoch != _playerEpoch) return;
        if (!mounted || !_acked || _paused || _home != null) return;
        final record = snapshot.record;
        if (record.spaceId != 'street') return;
        // 更小的迟到响应不得把页面玩家拉回旧位置。
        if (snapshot.seq < _lastAppliedPlayerSeq) return;
        _lastAppliedPlayerSeq = snapshot.seq;
        _send(
          _host.player(
            seq: snapshot.seq,
            x: record.x,
            z: record.z,
            yaw: record.yaw,
          ),
        );
      } on HostRequestException {
        // Old host without the walk route: the page keeps its local prediction.
      } catch (_) {
        // Transient failures are honest silence: the page keeps predicting.
      } finally {
        _finishWalk(serial);
      }
    }());
  }

  /// 提交一次室内移动意图（spaceId=家, location=indoor, cellId=当前房间）。
  ///
  /// 宿主返回的 presence 才是权威：只有它属于当前家时才回 `player` 校正；
  /// 旧宿主没有室内行走能力时保持静默，页面继续本地预测。
  void _submitIndoorWalk(Street3DInput input) {
    final source = widget.source;
    final home = _home;
    if (home == null) return;
    if (source is! Street3DIndoorWalkSource || !_indoorWalkEnabled) return;
    if (_walkInFlight) {
      _pendingWalk = input;
      return;
    }
    _walkInFlight = true;
    final spaceId = home.layout.spaceId;
    final currentCell = _homeRoom?.roomId;
    final requestedCell = input.cellId ?? currentCell;
    final epoch = _playerEpoch;
    final serial = ++_walkRequestSerial;
    unawaited(() async {
      try {
        final snapshot = await source.indoorWalk(
          spaceId: spaceId,
          cellId: requestedCell,
          dx: input.dx,
          dz: input.dz,
          seq: input.seq,
        );
        _noteWalkSeq(snapshot.seq);
        // 重载/重入/离开室内前发出的请求：响应回来不得回写新页面。
        if (epoch != _playerEpoch) return;
        if (!mounted || !_acked || _paused) return;
        if (_home == null || _home!.layout.spaceId != spaceId) return;
        final record = snapshot.record;
        if (record.spaceId != spaceId) return;
        // 宿主 seq 单调非减：更小的迟到响应（例如切房后才回来的旧移动）丢弃。
        if (snapshot.seq < _lastAppliedPlayerSeq) return;
        _lastAppliedPlayerSeq = snapshot.seq;
        final cellId = record.cellId ?? requestedCell;
        _rememberIndoorPose(record, fallbackCell: cellId);
        _send(
          _host.player(
            seq: snapshot.seq,
            x: record.x,
            z: record.z,
            yaw: record.yaw,
            indoor: true,
            cellId: cellId,
          ),
        );
      } on HostRequestException {
        // 旧宿主没有室内行走权威：页面保持本地预测，不伪造校正。
      } catch (_) {
        // 瞬时失败同样静默。
      } finally {
        _finishWalk(serial);
      }
    }());
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.surfaceBuilder == null) {
      _problem = _Problem.unsupported;
    } else if (widget.source == null) {
      _problem = _Problem.offline;
    } else {
      _load();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = _themeOf(context);
    if (_acked && theme != _theme) {
      _theme = theme;
      _send(_host.theme(theme));
    }
  }

  // A brief inactive spell (a system dialog, the app switcher) keeps the street
  // running; hidden and paused stop it.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _resume();
    } else if (state != AppLifecycleState.inactive) {
      _pause();
    }
  }

  @override
  void dispose() {
    _clearRoomFiles();
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
    _stopHomeSync();
    _resetInteractSession();
    _cancelRoomChangeRetry();
    _detach();
    super.dispose();
  }

  String _themeOf(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? 'dark' : 'light';

  Future<void> _load() async {
    final load = ++_loads;
    try {
      final street = await _readStreet();
      if (!mounted || load != _loads) return;
      _stopHomeSync();
      _resetInteractSession();
      _journeyChecked = false;
      _restoringVisit = false;
      _visitRestoreKey = null;
      setState(() {
        _street = street;
        _home = null;
        _homeOnline = false;
        _homeFrozen = false;
        _homeRequests += 1;
        _records = const <WorldPresenceRecord>[];
        _herSignature = '';
      });
      _resetHomeEchoes();
      _homeDoors = const <WorldDoorState>[];
      _indoorPose = null;
      _playerEpoch += 1;
      _sendLayout();
    } catch (error) {
      if (!mounted || load != _loads) return;
      _fail(_Problem.forLoadError(error));
    }
  }

  Future<Street3DStreet> _readStreet() async {
    try {
      return await widget.source!.loadStreet();
    } on HostRequestException catch (error) {
      final repository = widget.homeRepository;
      if (error.failure.details['offlineCacheEmpty'] != true ||
          repository == null) {
        rethrow;
      }
      // No cached villa is not an error anymore: show one self-only exterior
      // backed by the same furnished, non-persisted default used for entry.
      final home = await repository.enter();
      return Street3DStreet(
        spaces: [home.streetSpace],
        people: home.people,
        offline: true,
        pendingVillaSync: false,
      );
    }
  }

  void _attach(Street3DSurface surface) {
    if (!mounted || _problem != null) {
      surface.dispose();
      return;
    }
    _detach();
    _surface = surface;
    _pageMessages = surface.messages.listen(_onPageMessage);
    _surfaceFailures = surface.failures.listen(_onSurfaceFailure);
    if (_paused) unawaited(surface.pause());
  }

  void _detach() {
    _roomSurfaceGen += 1;
    _registration.invalidate();
    final Object? oldSurface = _surface;
    _pageMessages?.cancel();
    _surfaceFailures?.cancel();
    _pageMessages = null;
    _surfaceFailures = null;
    _surface?.dispose();
    _surface = null;
    // 视图换了：在途读取、定时器、ready 与登记都属于旧视图，必须立即作废，
    // 否则旧解析会在新 surface 上写 ready/缓存/登记。denial 仍按 owner 保留。
    _roomGen += 1;
    for (final token in _roomReads.values) {
      token.cancel();
    }
    _roomReads.clear();
    _roomReadGen.clear();
    _roomKeys.clear();
    _roomReady.clear();
    _registeredOwners.clear();
    // surface 重建不重置 owner+ref 的已用预算；新引用仍可在发布时
    // 通过 _roomAttemptRef 的变化复位，旧引用重投不能获得新预算。
    _roomRetryAt.clear();
    _roomModelRetryTimer?.cancel();
    _roomModelRetryTimer = null;
    _stopHostGrantPolling();
    _hostConfirmedGeneration.clear();
    _hostGrantArmed.clear();
    _lastPublicVrmPresence.clear();
    if (oldSurface is RoomFileSurface) {
      _roomFileFailedGeneration.remove(oldSurface);
    }
  }

  void _send(String json) {
    final surface = _surface;
    if (surface != null) unawaited(surface.send(json));
  }

  void _onPageMessage(String raw) {
    if (!mounted) return;
    switch (Street3DPageMessage.parse(raw)) {
      case final Street3DHello hello:
        if (!hello.compatible) {
          _fail(_Problem.mismatch);
          return;
        }
        // A reloaded page says hello again and is sent everything again.
        final theme = _themeOf(context);
        _theme = theme;
        _acked = true;
        _laidOut = false;
        _walkInFlight = false;
        _pendingWalk = null;
        // 新页面会话：重载前在途的请求作废（不再回写/清理新请求），但已应用的
        // player 序号与行走水位都不回退——宿主按居民单调，新页面被受理的首个
        // 响应 seq 必然 ≥ 已应用值；持久门禁挡住重载前的迟到响应。
        _playerEpoch += 1;
        _walkRequestSerial += 1;
        // R3/W5：新页面会话即新的控制代次；旧会话在途交互回包一律丢弃。
        _controlGen += 1;
        _interactCommandIds.clear();
        _send(
          _host.helloAck(
            theme: theme,
            quality: widget.quality.wire,
            walk: _walkEnabled,
            adaptiveResolution: false,
            statsIntervalMs: widget.captureStats
                ? street3dTelemetryIntervalMs
                : 0,
            interactions: _sourceSupportsInteract,
          ),
        );
        if (_paused) _send(_host.pause());
        _sendLayout();
        if (_home != null) {
          // 重新加载的页面收不到旧消息：门/居民状态随 home 整份重发（权限仍受
          // revision 排序约束，旧回显不会因为页面重载而倒退）。
          _resetHomeEchoes();
          _sendHome();
          _syncHomeFromController();
        }
        if (_ready) setState(() => _ready = false);
      case Street3DReady():
        if (!_ready) setState(() => _ready = true);
      case final Street3DInput input:
        _submitWalk(input);
      case final Street3DEnterHome enter:
        _enterHomeFromPage(enter);
      case final Street3DDoorInteract door:
        _interactDoorFromPage(door);
      case final Street3DRoomChange room:
        _changeRoomFromPage(room);
      case final Street3DInteract interact:
        _interactFromPage(interact);
      case final Street3DTap tap:
        // A resident is followed. Only the signed-in account's villa can enter
        // the interior; all other villa taps retain the page's exterior zoom.
        if (tap.kind == 'resident' && _home == null) {
          _send(_host.focusResident(tap.id));
        } else if (tap.kind == 'villa' &&
            _home == null &&
            tap.id == widget.homeRepository?.selfId) {
          unawaited(_enterHome());
        } else if (tap.kind == 'villa' && _home == null) {
          final street = _street;
          if (street == null || street.offline) return;
          for (final space in street.spaces) {
            if (space.layout.spaceId == tap.id &&
                space.relation == Street3DRelation.friend) {
              _showVisitSheet(space);
              return;
            }
          }
        }
      case final Street3DStats stats:
        // W6: 1 Hz stats windows go to the in-memory ring; exports are
        // sanitized counters only (no ids, names or raw bridge text).
        (widget.telemetry ?? Street3DTelemetryController.instance).record(
          stats,
        );
      case final Street3DPageError error:
        if (error.fatal) _fail(_Problem.forPageError(error.code));
      default:
        break;
    }
  }

  void _onSurfaceFailure(Street3DSurfaceFailure failure) {
    if (!mounted) return;
    _fail(switch (failure.kind) {
      Street3DSurfaceFailureKind.loadFailed => _Problem.pageFailed,
      Street3DSurfaceFailureKind.crashed => _Problem.crashed,
      Street3DSurfaceFailureKind.unsupported => _Problem.webViewTooOld,
    });
  }

  void _showVisitSheet(Street3DSpace target) {
    final label = target.label ?? target.layout.spaceId;
    final source = widget.source;
    final available =
        source is Street3DVisitSource &&
        source.visitAvailable &&
        _street?.offline != true;
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('拜访 $label', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: 12),
              const Text('从自己的别墅出发，经院门和街道步行到好友的小院；到达时由宿主复核拜访权限。'),
              const SizedBox(height: 20),
              FilledButton.icon(
                key: const Key('street3d-start-visit'),
                onPressed: available && !_journeyBusy
                    ? () {
                        Navigator.of(context).pop();
                        unawaited(_startVisit(target));
                      }
                    : null,
                icon: const Icon(Icons.directions_walk),
                label: const Text('步行去小院'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _startVisit(
    Street3DSpace target, {
    String location = 'yard',
    String? invitationToken,
  }) async {
    final street = _street;
    final source = widget.source;
    if (street == null ||
        street.offline ||
        source is! Street3DVisitSource ||
        !source.visitAvailable ||
        _journeyBusy) {
      return;
    }
    Street3DSpace self;
    try {
      self = street.spaces.firstWhere(
        (space) => space.relation == Street3DRelation.self,
      );
    } on StateError {
      return;
    }
    final label = target.label ?? target.layout.spaceId;
    setState(() => _journeyBusy = true);
    try {
      final journey = await source.startVisit(
        hostOwnerId: target.layout.spaceId,
        graph: street.visitGraph(
          residentId: self.layout.spaceId,
          hostOwnerId: target.layout.spaceId,
        ),
        // R3/W5：受邀入室时透传 indoor 与一次性邀请凭证（不再写死 yard）。
        location: location,
        invitationToken: invitationToken,
      );
      if (!mounted) return;
      setState(() {
        _journey = journey;
        _visitNotice = _journeyNotice(journey, label);
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _visitNotice = '暂时无法发起拜访，请稍后重试。');
    } finally {
      if (mounted) setState(() => _journeyBusy = false);
    }
  }

  Future<void> _refreshJourney(
    Street3DStreet street,
    Street3DDataSource source,
  ) async {
    final journey = _journey;
    if (street.offline ||
        source is! Street3DVisitSource ||
        !source.visitAvailable ||
        _journeyBusy ||
        _restoringVisit) {
      return;
    }
    // R3/W5 冷启动：本地行程为空时也先查一次 `currentJourney()`（旧代码在这里
    // 直接 return，重启后永远恢复不了），之后无行程就不再重复查询。
    if (journey == null && _journeyChecked) return;
    try {
      final current = await source.currentVisit();
      if (!mounted || !identical(_street, street)) return;
      _journeyChecked = true;
      if (current == null) {
        if (journey != null) setState(() => _journey = null);
        return;
      }
      final target = street.spaces
          .where((space) => space.layout.spaceId == current.hostOwnerId)
          .firstOrNull;
      // 只有行程本身变化时才覆盖提示；否则冷启动恢复/拒绝的提示会被下一次
      // 轮询的「正在前往/已到达」冲掉。
      final changed =
          journey == null ||
          journey.journeyId != current.journeyId ||
          journey.status != current.status ||
          journey.location != current.location ||
          journey.hostOwnerId != current.hostOwnerId ||
          journey.visitId != current.visitId;
      setState(() {
        _journey = current;
        if (changed) {
          _visitNotice = _journeyNotice(
            current,
            target?.label ?? current.hostOwnerId,
          );
        }
      });
      // 冷启动恢复：本地没有内景、宿主仍报告有效室内拜访（arrived + indoor +
      // visitId）时，先读恢复快照核实，再重入并按其安全点落位。
      if (_home == null &&
          current.visitId != null &&
          current.status == 'arrived' &&
          current.location == 'indoor' &&
          current.hostOwnerId != _selfSpaceId) {
        final key = '${current.journeyId}|${current.visitId}';
        if (_visitRestoreKey != key) {
          _visitRestoreKey = key;
          await _restoreIndoorVisit(street, source, current);
        }
      }
    } catch (_) {
      // Presence polling already has its own honest failure banner. Keep the
      // last accepted journey state rather than inventing arrival or failure.
    }
  }

  /// R3/W5 冷启动重入受邀内景：先读 `recovery`（安全点/代次/已结算拜访），
  /// 拜访已被宿主结束则只提示原因不重入；仍有效则重新 `enterHome` 鉴权并进入；
  /// 无权限（403 reason）时退出并提示。
  Future<void> _restoreIndoorVisit(
    Street3DStreet street,
    Street3DDataSource source,
    WorldJourney journey,
  ) async {
    if (_restoringVisit || _home != null) return;
    final hostId = journey.hostOwnerId;
    final doorSource = widget.source;
    if (doorSource is! Street3DDoorSource || !doorSource.doorAvailable) return;
    _restoringVisit = true;
    try {
      WorldSpaceRecovery? recovery;
      if (source is Street3DRecoverySource && source.recoveryAvailable) {
        try {
          recovery = await source.recovery(spaceId: hostId);
        } catch (_) {
          recovery = null;
        }
      }
      if (!mounted || !identical(_street, street) || _home != null) return;
      final visitId = journey.visitId;
      if (recovery != null) {
        if (visitId != null && recovery.endedVisitIds.contains(visitId)) {
          setState(() => _visitNotice = street3dReasonText('host_restart'));
          return;
        }
        if (recovery.self.spaceId != hostId ||
            recovery.self.location != 'indoor') {
          // 恢复后本人已不在该空间（已回自家/安全点）：拜访已结算结束。
          setState(() => _visitNotice = '室内拜访已结束，已返回街区。');
          return;
        }
      }
      await _enterHomeAt(hostId, recovery: recovery, restore: true);
    } finally {
      _restoringVisit = false;
    }
  }

  static String _journeyNotice(WorldJourney journey, String label) =>
      switch (journey.status) {
        'en_route' => '正在前往 $label 的小院。',
        'strolling' => '正在街区散步。',
        'arrived' => '已到达 $label 的小院，拜访进行中。',
        'returning' => '正在从 $label 返回。',
        'denied' => '$label 的小院暂未允许进入，正在返回。',
        'timed_out' => '前往 $label 时寻路超时，正在返回。',
        _ => '这段行程已结束。',
      };

  String? get _selfSpaceId {
    final repository = widget.homeRepository;
    if (repository != null) return repository.selfId;
    final people = _street?.people;
    if (people == null) return null;
    for (final entry in people.entries) {
      if (entry.value.role == Street3DRole.self) return entry.key;
    }
    return null;
  }

  /// v1.6 enter-home：先走本地离线自宅；在线时用宿主 enter 判定与布局。
  ///
  /// R3/W5：好友家（受邀/被接待）不再只提示，而是走真实 `enterHome` 并发送
  /// 经授权的访客 `home` 载荷（viewerId/hostSpaceId/allowedInteractions）。
  Future<void> _enterHomeFromPage(Street3DEnterHome intent) async {
    final repository = widget.homeRepository;
    final requested = intent.spaceId ?? _selfSpaceId;
    if (requested == null) return;
    final source = widget.source;
    if (source is! Street3DDoorSource || !source.doorAvailable) {
      if (repository != null && requested == repository.selfId) {
        await _enterHome();
      }
      return;
    }
    await _enterHomeAt(
      requested,
      doorId: intent.doorId,
      repository: repository,
    );
  }

  /// 向宿主请求进入 [requested] 的内景（本人或经授权访客），成功后打开内景。
  Future<void> _enterHomeAt(
    String requested, {
    String? doorId,
    OfflineHomeRepository? repository,
    WorldSpaceRecovery? recovery,
    bool restore = false,
  }) async {
    final source = widget.source;
    if (source is! Street3DDoorSource || !source.doorAvailable) return;
    final request = ++_homeRequests;
    try {
      final entry = await source.enterHome(spaceId: requested, doorId: doorId);
      if (!mounted || request != _homeRequests) return;
      final street = _street;
      if (street == null) return;
      _openOnlineHome(entry, street: street, recovery: recovery);
    } on HostRequestException catch (error) {
      if (!mounted || request != _homeRequests) return;
      if (!restore &&
          repository != null &&
          requested == repository.selfId &&
          error.failure.code == FailureCode.notFound) {
        await _enterHome();
        return;
      }
      // 403 拒绝带机器可读 reason（indoor_requires_invitation/blocked/host_absent/
      // door_locked…）：按统一文案表提示，不伪造进入内景。
      final reason = error.failure.details['reason'];
      final notice =
          reason is String && street3dInteractReasons.contains(reason)
          ? street3dReasonText(reason)
          : '当前不能进入室内（需要主人或有效室内邀请）。';
      setState(() => _visitNotice = notice);
    } catch (_) {
      if (!mounted || request != _homeRequests) return;
      if (!restore && repository != null && requested == repository.selfId) {
        await _enterHome();
      }
    }
  }

  /// 打开在线内景：本人自宅或经授权的访客内景（标题/房间条显示主人家）。
  void _openOnlineHome(
    WorldHomeEntry entry, {
    required Street3DStreet street,
    WorldSpaceRecovery? recovery,
  }) {
    final selfId = _selfSpaceId;
    final hostSpaceId = entry.layout.spaceId;
    final visitor = selfId == null || hostSpaceId != selfId;
    String? hostLabel;
    if (visitor) {
      for (final space in street.spaces) {
        if (space.layout.spaceId == hostSpaceId) {
          hostLabel = space.label;
          break;
        }
      }
      hostLabel ??= street.people[hostSpaceId]?.label ?? hostSpaceId;
    }
    final residents = <Street3DResident>[
      for (final record in entry.positions) street.interiorResident(record),
    ];
    final safe = recovery != null && recovery.self.spaceId == hostSpaceId
        ? recovery.self.toSafePoint()
        : null;
    _clearWalkInput();
    _cancelRoomChangeRetry();
    // 页面进入室内时会重置它自己的 player 校正序号；宿主侧的行走水位与
    // 已应用序号都不回退（新页面被受理的响应 seq ≥ 已应用值），只作废在途
    // 的旧会话请求并清空旧位置。
    _playerEpoch += 1;
    _walkRequestSerial += 1;
    _indoorPose = null;
    // 重入时用恢复安全点/宿主回执里自身的 cellId 选初始房间（旧宿主回退第一间）。
    final initialRoom = _initialHomeRoomIndex(entry, safe: safe);
    // 进入回执的门对象随 home 原子下发；后续变化仍逐条 door-state。
    _homeDoors = List<WorldDoorState>.unmodifiable(entry.doors);
    // R3/W5：对象/版本/代次随 home 原子恢复；旧会话的 claim/幂等键全部作废。
    _homeObjects = List<WorldObjectState>.unmodifiable(entry.objects);
    _homeLayoutVersion = entry.layoutVersion ?? entry.layout.version;
    _homeGeneration = entry.generation ?? recovery?.generation ?? 0;
    _objectStateSignature = '';
    _activeClaims.clear();
    _claimsSynced = false;
    _stopHeartbeat();
    _interactCommandIds.clear();
    _homeVisitor = visitor;
    _homeHostLabel = hostLabel;
    _recoverySafePoint = safe;
    _interactNoticeTimer?.cancel();
    _interactNoticeTimer = null;
    _interactNotice = null;
    setState(() {
      _home = OfflineHomeSnapshot(
        layout: entry.layout,
        residents: residents,
        localDefault: false,
        pendingSync: false,
      );
      _homeOnline = true;
      _homeFrozen = false;
      _homeRoomIndex = initialRoom;
      _ready = false;
    });
    _stopPolling();
    _sendHome();
    _applyHomeEntry(entry);
    _startHeartbeat();
  }

  int _revisionOf(String objectId) {
    for (final object in _homeObjects) {
      if (object.objectId == objectId) return object.revision;
    }
    return 0;
  }

  /// 页面 `requestId|action|objectId` 对应的宿主幂等键；同一请求重发时复用。
  String _commandIdFor(Street3DInteract request) {
    final key = '${request.requestId}|${request.action}|${request.objectId}';
    final existing = _interactCommandIds[key];
    if (existing != null) return existing;
    final id = 'w5-${++_interactSerial}';
    if (_interactCommandIds.length >= 32) {
      _interactCommandIds.remove(_interactCommandIds.keys.first);
    }
    _interactCommandIds[key] = id;
    return id;
  }

  void _sendInteractState({
    required Street3DInteract request,
    required String commandId,
    required String status,
    required int objectRevision,
    String? reason,
    String? state,
    String? claimId,
    WorldInteractLanding? landing,
    int? layoutVersion,
    int? controlGen,
  }) {
    if (!_acked) return;
    _send(
      _host.interactState(
        requestId: request.requestId,
        commandId: commandId,
        action: request.action,
        objectId: request.objectId,
        status: status,
        reason: reason,
        state: state,
        objectRevision: objectRevision,
        claimId: claimId,
        slotId: request.slotId,
        landing: landing,
        layoutVersion: layoutVersion ?? _homeLayoutVersion,
        generation: _homeGeneration,
        controlGen: controlGen ?? _controlGen,
      ),
    );
  }

  void _rejectInteract(
    Street3DInteract request,
    String commandId,
    String reason, {
    int? controlGen,
  }) {
    _sendInteractState(
      request: request,
      commandId: commandId,
      status: 'rejected',
      reason: reason,
      objectRevision: _revisionOf(request.objectId),
      controlGen: controlGen,
    );
    _showInteractNotice(street3dReasonText(reason));
  }

  /// R3/W5：转发页面固定动作 → 宿主 HTTP → 回 `interact-state`。
  ///
  /// 页面绝不本地落座/搬动：只有宿主回执为 completed 时页面才应用；这里还把
  /// 拒绝原因按统一文案表显示为轻量提示。commandId 由 Flutter 生成并在同一
  /// 请求重发时复用；旧控制代次/旧 home 会话的迟到回包一律丢弃。
  Future<void> _interactFromPage(Street3DInteract request) async {
    final home = _home;
    if (home == null || !_homeOnline) {
      _showInteractNotice(street3dReasonText('offline'));
      return;
    }
    final commandId = _commandIdFor(request);
    if (!_interactEnabled) {
      final reason = _homeFrozen || _paused
          ? 'disconnect'
          : (_sourceSupportsInteract ? 'pause' : 'offline');
      _rejectInteract(request, commandId, reason);
      return;
    }
    if (request.controlGen != null && request.controlGen != _controlGen) {
      // 旧控制代次的迟到请求：页面已进入新会话，静默丢弃。
      return;
    }
    if (request.generation != null && request.generation! < _homeGeneration) {
      _rejectInteract(request, commandId, 'stale_object_revision');
      return;
    }
    final source = widget.source;
    if (source is! Street3DInteractSource) return;
    final spaceId = home.layout.spaceId;
    final session = _homeRequests;
    final controlGen = _controlGen;
    try {
      final receipt = await source.interact(
        spaceId: spaceId,
        commandId: commandId,
        action: request.action,
        objectId: request.objectId,
        slotId: request.slotId,
        expectedObjectRevision: request.expectedObjectRevision,
        layoutVersion: request.layoutVersion,
        target: request.target,
      );
      if (!mounted) return;
      // 离开/重入/切号，或页面重载/重发 home 后的迟到回包：丢弃。
      if (_home == null ||
          _home!.layout.spaceId != spaceId ||
          !_homeOnline ||
          _homeRequests != session ||
          controlGen != _controlGen) {
        return;
      }
      if (!receipt.completed) {
        final reason = receipt.reason ?? 'forbidden';
        _sendInteractState(
          request: request,
          commandId: commandId,
          status: 'rejected',
          reason: reason,
          state: receipt.state,
          objectRevision:
              receipt.objectRevision ?? _revisionOf(request.objectId),
          claimId: receipt.claimId,
          landing: receipt.landing,
          layoutVersion: receipt.layoutVersion ?? _homeLayoutVersion,
          controlGen: controlGen,
        );
        _showInteractNotice(street3dReasonText(reason));
        return;
      }
      _sendInteractState(
        request: request,
        commandId: commandId,
        status: 'completed',
        state: receipt.state,
        objectRevision: receipt.objectRevision ?? _revisionOf(request.objectId),
        claimId: receipt.claimId,
        landing: receipt.landing,
        layoutVersion: receipt.layoutVersion ?? _homeLayoutVersion,
        controlGen: controlGen,
      );
      final claimId = receipt.claimId;
      if (claimId != null) {
        // 新 claim 取代该物件此前的 claim 记录，并纳入 2s 续租。
        _activeClaims.removeWhere(
          (_, objectId) => objectId == request.objectId,
        );
        _activeClaims[claimId] = request.objectId;
        _claimsSynced = true;
      } else if (receipt.action == 'seat.stand' ||
          receipt.action == 'item.place') {
        _activeClaims.removeWhere(
          (_, objectId) => objectId == request.objectId,
        );
      }
    } on HostRequestException catch (error) {
      if (!mounted) return;
      if (_home == null ||
          _home!.layout.spaceId != spaceId ||
          !_homeOnline ||
          _homeRequests != session ||
          controlGen != _controlGen) {
        return;
      }
      final detailReason = error.failure.details['reason'];
      final reason =
          detailReason is String &&
              street3dInteractReasons.contains(detailReason)
          ? detailReason
          : switch (error.failure.code) {
              FailureCode.unavailable => 'timeout',
              FailureCode.rateLimited => 'rate_limited',
              FailureCode.forbidden => 'forbidden',
              FailureCode.conflict => 'stale_object_revision',
              FailureCode.invalidArgument => 'forbidden',
              FailureCode.notFound => 'object_not_found',
              _ => 'timeout',
            };
      _sendInteractState(
        request: request,
        commandId: commandId,
        status: 'rejected',
        reason: reason,
        objectRevision: _revisionOf(request.objectId),
        controlGen: controlGen,
      );
      _showInteractNotice(street3dReasonText(reason));
    } catch (_) {
      if (!mounted) return;
      if (_home == null ||
          _home!.layout.spaceId != spaceId ||
          !_homeOnline ||
          _homeRequests != session ||
          controlGen != _controlGen) {
        return;
      }
      _sendInteractState(
        request: request,
        commandId: commandId,
        status: 'rejected',
        reason: 'timeout',
        objectRevision: _revisionOf(request.objectId),
        controlGen: controlGen,
      );
      _showInteractNotice(street3dReasonText('timeout'));
    }
  }

  Future<void> _interactDoorFromPage(Street3DDoorInteract intent) async {
    final source = widget.source;
    if (source is! Street3DDoorSource || !source.doorAvailable) return;
    final spaceId = _home?.layout.spaceId ?? _selfSpaceId;
    if (spaceId == null) return;
    try {
      final state = await source.doorInteract(
        spaceId: spaceId,
        doorId: intent.doorId,
        open: intent.open,
      );
      if (!mounted) return;
      // 403 门拒绝的 `doorState:{locked}` 不带 revision（门对象未改变）。它是
      // 拒绝语义而非旧回显：沿用该门已知 revision，避免被 revision 排序丢掉。
      final revision = state.state == 'locked' && state.revision == 0
          ? (_doorEchoes[state.doorId]?.revision ?? 0)
          : state.revision;
      _sendDoorState(
        state.doorId,
        state.state,
        revision: revision,
        pendingClose: state.pendingClose,
        reason: state.reason,
      );
      // 真实门对象变化（含延迟关门 pendingClose）同步进 home.doors，供页面
      // 重载/重入时原子恢复；locked(rev 0) 拒绝提示由 _rememberHomeDoor 忽略。
      _rememberHomeDoor(
        WorldDoorState(
          doorId: state.doorId,
          state: state.state,
          revision: state.revision,
          pendingClose: state.pendingClose,
          reason: state.reason,
        ),
      );
    } on HostRequestException {
      // 旧宿主没有门路由：页面保持本地动画，不伪造宿主确认。
    }
  }

  /// 房间切换被拒/失败：宿主没有移动玩家，用旧 cell/位置回 `player`，把页面
  /// 从本地跨门预测拉回原房间；绝不切 Flutter 侧房间 UI。
  void _sendIndoorCorrectionBack({required int fallbackSeq}) {
    final home = _home;
    if (home == null || !_acked) return;
    final cell = _homeRoom?.roomId ?? _indoorPose?.cellId;
    if (cell == null) return;
    final pose = _indoorPose;
    var x = 0.0;
    var z = 0.0;
    double? yaw;
    if (pose != null && (pose.cellId == null || pose.cellId == cell)) {
      x = pose.x;
      z = pose.z;
      yaw = pose.yaw;
    }
    // 页面只接受 seq ≥ 上次已应用的校正：复用上次已应用 seq；还没发过校正时
    // 用本次 roomChange 之前的水位（不小于页面已发出的 input seq）。
    final seq = _lastAppliedPlayerSeq >= 0
        ? _lastAppliedPlayerSeq
        : fallbackSeq;
    _lastAppliedPlayerSeq = seq;
    _send(
      _host.player(seq: seq, x: x, z: z, yaw: yaw, indoor: true, cellId: cell),
    );
  }

  Future<void> _changeRoomFromPage(Street3DRoomChange intent) async {
    final home = _home;
    if (home == null) return;
    final source = widget.source;
    if (source is! Street3DDoorSource || !source.doorAvailable) {
      final index = home.layout.rooms.indexWhere(
        (room) => room.roomId == intent.roomId,
      );
      if (index >= 0) _selectHomeRoom(index);
      return;
    }
    // 新的切房意图取代尚未完成重试的旧意图。
    _cancelRoomChangeRetry();
    _pendingRoomChangeRoomId = intent.roomId;
    _roomChangeAttempt = 1;
    await _submitPendingRoomChange();
  }

  /// 提交（或重试）当前挂起的房间切换。
  ///
  /// * 429 rateLimited 不是拒绝：宿主每 200ms 才受理一次行走意图；保留挂起目标，
  ///   在下一个合法时隙用新的（更大的）seq 重试，绝不把页面拉回旧房间。
  /// * 403 door_closed / 400 room_not_adjacent / 404 / 409 stale seq / 传输失败
  ///   才是拒绝：不切房间 UI，回旧 cell/位置的 player 校正。
  Future<void> _submitPendingRoomChange() async {
    final roomId = _pendingRoomChangeRoomId;
    final home = _home;
    if (roomId == null || home == null) return;
    // 暂停时保留挂起目标，恢复（_resume）时再提交；离线内景不提交。
    if (_paused || !_homeOnline) return;
    final source = widget.source;
    if (source is! Street3DDoorSource || !source.doorAvailable) return;
    final spaceId = home.layout.spaceId;
    final epoch = _playerEpoch;
    // 宿主按居民拒绝低于上次已受理 seq 的意图：roomChange 与页面 input 共用
    // 一条单调水位，取 max(水位, 上次 roomChange) + 1。
    final beforeWatermark = _walkWatermark;
    final seq = _nextRoomWalkSeq();
    // 跨门前排队中的旧方向意图不再补发（其 seq 已落后于本次 roomChange）。
    _clearWalkInput();
    final WorldWalkSnapshot snapshot;
    try {
      snapshot = await source.roomChange(
        spaceId: spaceId,
        roomId: roomId,
        seq: seq,
      );
    } on HostRequestException catch (error) {
      if (!_stillInHome(spaceId)) return;
      if (error.failure.code == FailureCode.rateLimited) {
        // 下一个合法时隙重试；有界，耗尽后才按失败回滚，避免页面永远停在
        // 本地跨门预测里。
        if (_roomChangeAttempt < _maxRoomChangeAttempts &&
            _pendingRoomChangeRoomId == roomId) {
          _roomChangeAttempt += 1;
          _scheduleRoomChangeRetry();
        } else {
          _cancelRoomChangeRetry();
          _sendIndoorCorrectionBack(fallbackSeq: beforeWatermark);
        }
        return;
      }
      _cancelRoomChangeRetry();
      _sendIndoorCorrectionBack(fallbackSeq: beforeWatermark);
      return;
    } catch (_) {
      if (!_stillInHome(spaceId)) return;
      _cancelRoomChangeRetry();
      _sendIndoorCorrectionBack(fallbackSeq: beforeWatermark);
      return;
    }
    _noteWalkSeq(snapshot.seq);
    if (!_stillInHome(spaceId)) return;
    // 已被更新的切房意图取代：不采用旧响应。
    if (_pendingRoomChangeRoomId != roomId) return;
    _cancelRoomChangeRetry();
    // 宿主响应权威：切房后的位置/朝向/所在 cell 以宿主为准，先回 player
    // 校正再切 Flutter 侧房间 UI；不属于当前家或更旧的响应不采用。
    final record = snapshot.record;
    if (record.spaceId == spaceId) {
      final cellId = record.cellId ?? roomId;
      _rememberIndoorPose(record, fallbackCell: cellId);
      // 页面重载前发出的请求（epoch 已变）不回写 player，但宿主已受理切房，
      // 下面仍切 Flutter 房间并借 home-room 把重载后的页面同步到新房间。
      if (epoch == _playerEpoch && snapshot.seq >= _lastAppliedPlayerSeq) {
        _lastAppliedPlayerSeq = snapshot.seq;
        _send(
          _host.player(
            seq: snapshot.seq,
            x: record.x,
            z: record.z,
            yaw: record.yaw,
            indoor: true,
            cellId: cellId,
          ),
        );
      }
    }
    final index = home.layout.rooms.indexWhere((room) => room.roomId == roomId);
    if (index >= 0) _selectHomeRoom(index);
  }

  void _scheduleRoomChangeRetry() {
    _roomRetryTimer?.cancel();
    _roomRetryTimer = Timer(_roomChangeRetryDelay, () {
      _roomRetryTimer = null;
      if (!mounted || _paused) return; // 恢复时由 _resume 补发挂起目标
      unawaited(_submitPendingRoomChange());
    });
  }

  Future<void> _enterHome() async {
    final repository = widget.homeRepository;
    if (repository == null) return;
    final request = ++_homeRequests;
    try {
      final home = await repository.enter();
      if (!mounted || request != _homeRequests) return;
      _stopPolling();
      _stopHomeSync();
      _resetInteractSession();
      _resetHomeEchoes();
      _clearWalkInput();
      _cancelRoomChangeRetry();
      _playerEpoch += 1;
      _walkRequestSerial += 1;
      _indoorPose = null;
      _homeDoors = const <WorldDoorState>[];
      setState(() {
        _home = home;
        _homeOnline = false;
        _homeFrozen = false;
        _homeRoomIndex = 0;
        _ready = false;
      });
      _sendHome();
    } catch (error) {
      if (!mounted || request != _homeRequests) return;
      _fail(_Problem.forLoadError(error));
    }
  }

  WorldRoomLayout? get _homeRoom {
    final rooms = _home?.layout.rooms;
    if (rooms == null || rooms.isEmpty) return null;
    return rooms[_homeRoomIndex.clamp(0, rooms.length - 1)];
  }

  void _sendHome() {
    final home = _home;
    if (!_acked || home == null) return;
    _stopPolling();
    final selfId =
        _selfSpaceId ?? widget.homeRepository?.selfId ?? home.layout.spaceId;
    final hostSpaceId = home.layout.spaceId;
    final visitor = _homeVisitor || hostSpaceId != selfId;
    // 每次重发 home 都是新的控制代次：旧会话的在途交互回包由页面/本端丢弃。
    _controlGen += 1;
    _homeEpoch += 1;
    _send(
      _host.home(
        selfId: selfId,
        layout: home.layout,
        residents: home.residents,
        readyOwners: _registeredOwners,
        localDefault: home.localDefault,
        roomId: _homeRoom?.roomId,
        doors: _homeDoors,
        objects: _homeObjects,
        safePoint: _safePointForHome(),
        layoutVersion: _homeOnline ? _homeLayoutVersion : null,
        generation: _homeOnline ? _homeGeneration : null,
        epoch: _homeEpoch,
        controlGen: _controlGen,
        // 只有在线访客内景带授权访客字段；离线缓存自宅保持原自宅校验形状。
        hostSpaceId: visitor && _homeOnline ? hostSpaceId : null,
        viewerId: visitor && _homeOnline ? selfId : null,
        allowedInteractions: visitor && _homeOnline
            ? street3dVisitorInteractions
            : null,
        hostLabel: visitor && _homeOnline ? _homeHostLabel : null,
      ),
    );
  }

  void _selectHomeRoom(int index) {
    final room = _home?.layout.rooms[index];
    if (room == null || index == _homeRoomIndex) return;
    setState(() => _homeRoomIndex = index);
    _send(_host.homeRoom(room.roomId));
  }

  void _exitHome() {
    if (_home == null) return;
    final wasFrozen = _homeFrozen;
    _homeRequests += 1;
    _stopHomeSync();
    _resetInteractSession();
    _resetHomeEchoes();
    _clearWalkInput();
    _cancelRoomChangeRetry();
    // 页面离开室内时会重置自己的 player 序号；宿主行走水位与已应用序号都
    // 不回退（新页面被受理的响应 seq ≥ 已应用值，持久门禁挡住旧会话迟到响应）。
    _playerEpoch += 1;
    _walkRequestSerial += 1;
    _indoorPose = null;
    _homeDoors = const <WorldDoorState>[];
    setState(() {
      _home = null;
      _homeOnline = false;
      _homeFrozen = false;
      _homeRoomIndex = 0;
      _ready = false;
    });
    _send(_host.homeExit());
    _laidOut = false;
    _sendLayout();
    // 室内冻结时页面被 pause 挂起（互动/渲染冻结）；离开后恢复街区画面。
    if (wasFrozen && !_paused) _send(_host.resume());
    // Interior orbit mode has no meaningful street framing to restore. An
    // explicit overview focus moves the same camera back to the street.
    _send(_host.focusOverview());
  }

  // ---- R3/W3 home sync wiring -------------------------------------------------

  void _resetHomeEchoes() {
    _doorEchoes.clear();
    _clearRoomFiles();
    _homePresenceSignature = '';
  }

  /// 进入在线内景：喂回执（解除撤权锁/校对 epoch+seq）、转发回执里的每扇门，
  /// 并订阅后续首页快照。门回执先于后续快照转发，二者都受 revision 排序约束。
  void _applyHomeEntry(WorldHomeEntry entry) {
    _resetHomeEchoes();
    final spaceId = entry.layout.spaceId;
    // 回执里的自身位置是进入室内后最初的宿主权威位置；房间切换被拒时用它
    // （或之后的 walk/roomChange 权威记录）把页面拉回原处。
    for (final record in entry.positions) {
      if (record.residentId != spaceId) continue;
      _rememberIndoorPose(record, fallbackCell: _homeRoom?.roomId);
      break;
    }
    final controller = _homeSync;
    final epoch = entry.epoch;
    final seq = entry.seq;
    if (controller != null && epoch != null && seq != null) {
      controller.acceptReceipt(
        WorldSubscriptionReceipt(
          spaceId: spaceId,
          epoch: epoch,
          seq: seq,
          tServer: entry.tServer ?? 0,
          full: true,
          reset: true,
          replayed: 0,
          gap: false,
          frozen: entry.frozen,
          frozenSince: entry.frozenSince,
        ),
      );
    }
    for (final door in entry.doors) {
      _sendDoorState(
        door.doorId,
        door.state,
        revision: door.revision,
        pendingClose: door.pendingClose,
        reason: door.reason,
      );
    }
    _startHomeSync();
    _syncHomeFromController();
  }

  void _startHomeSync() {
    _stopHomeSync();
    final controller = _homeSync;
    if (controller == null || !_homeOnline) return;
    _homeStates = controller.states.listen(_onHomeState);
    _homeRevocations = controller.revocations.listen(_onHomeRevocation);
    // 无新帧超过 HomeSyncController.staleAfter 即本地判定冻结（2–5Hz 帧间隔）。
    _homeTick = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (_paused) return;
      controller.tick();
      // 断连冻结后的重连恢复有界重试：按退避计数在 tick 上检查是否仍因断连冻结。
      if (_homeResubscribeWaitTicks > 0) _homeResubscribeWaitTicks -= 1;
      final home = _home;
      if (!_homeOnline || home == null) return;
      final state = controller.stateFor(home.layout.spaceId);
      if (state != null && state.frozen) _maybeResubscribeHome(state);
    });
  }

  void _stopHomeSync() {
    _homeStates?.cancel();
    _homeStates = null;
    _homeRevocations?.cancel();
    _homeRevocations = null;
    _homeTick?.cancel();
    _homeTick = null;
    // 作废在途的重连恢复尝试并清空计数（离开/重入/失败）。
    _homeResubscribeToken += 1;
    _homeResubscribeAttempts = 0;
    _homeResubscribeWaitTicks = 0;
    _homeResubscribing = false;
  }

  /// R3/W3 重连恢复：宿主在流关闭时清空本设备的室内订阅。HomeSync 因本地超时/
  /// 断连冻结时（不是宿主快照自带的 frozen 标记），用可选能力重新订阅当前室内
  /// （带 afterSeq/epoch 续传）并把回执喂回控制器；离线/无能力/旧宿主保持冻结。
  ///
  /// 有界且非阻塞：立即尝试一次，之后每次失败/未收到快照都按 1s/2s/4s/8s 退避
  /// 再试，最多 [_maxHomeResubscribeAttempts] 次；收到非冻结快照即清零计数。
  void _maybeResubscribeHome(HomeViewState state) {
    if (!mounted || _paused || !_acked || !_homeOnline) return;
    final home = _home;
    if (home == null || state.spaceId != home.layout.spaceId) return;
    if (!state.frozen) return;
    final controller = _homeSync;
    if (controller == null || !controller.isFrozenByConnection(state.spaceId)) {
      return;
    }
    final source = widget.source;
    if (source is! Street3DHomeResubscribeSource ||
        !source.homeResubscribeAvailable) {
      return;
    }
    if (_homeResubscribing ||
        _homeResubscribeWaitTicks > 0 ||
        _homeResubscribeAttempts >= _maxHomeResubscribeAttempts) {
      return;
    }
    _homeResubscribing = true;
    _homeResubscribeAttempts += 1;
    // 本次尝试后的退避：1s/2s/4s/8s（每次 500ms tick）。
    _homeResubscribeWaitTicks = 1 << _homeResubscribeAttempts;
    final token = _homeResubscribeToken;
    final spaceId = home.layout.spaceId;
    final afterSeq = state.seq;
    final epoch = state.epoch;
    unawaited(() async {
      try {
        final receipt = await source.resubscribeHome(
          spaceId: spaceId,
          afterSeq: afterSeq,
          epoch: epoch,
        );
        if (!mounted || token != _homeResubscribeToken) return;
        if (!_stillInHome(spaceId)) return;
        if (receipt.spaceId != spaceId) return;
        // 同 epoch 下回执 seq 不应落后于续传起点（乱序/旧回执）。
        if (receipt.epoch == epoch && receipt.seq < afterSeq) return;
        controller.acceptReceipt(receipt);
        _syncHomeFromController();
      } catch (_) {
        // 失败由下一次 tick 重试（有界）；不打断冻结画面。
      } finally {
        if (token == _homeResubscribeToken) _homeResubscribing = false;
      }
    }());
  }

  /// 把控制器里当前的室内状态补投给页面（重连/恢复/重载后追平）。
  void _syncHomeFromController() {
    final controller = _homeSync;
    final home = _home;
    if (controller == null || home == null || !_homeOnline) return;
    final state = controller.stateFor(home.layout.spaceId);
    if (state != null) _onHomeState(state);
  }

  void _onHomeState(HomeViewState state) {
    if (!mounted || _paused || !_acked) return;
    final home = _home;
    if (home == null || !_homeOnline) return;
    if (state.spaceId != home.layout.spaceId) return;
    // 撤权清场由 revocations 流统一处理，避免在状态回调里重复退出。
    if (state.revoked) return;
    final wasFrozen = _homeFrozen;
    if (state.frozen != wasFrozen) {
      setState(() => _homeFrozen = state.frozen);
      if (state.frozen) {
        // 断线/宿主冻结：立即清本地座位/持物预测、停止续租并让页面挂起互动。
        _suspendInteractionsForFreeze();
      }
    }
    if (wasFrozen && !state.frozen) {
      // 从断连/冻结恢复：冻结期间可能离线过，已就绪的模型需要重新向宿主
      // 逐块鉴权才可继续显示（撤权/拉黑后不得复显）。
      _invalidateRoomReadyForReauth();
    }
    if (state.frozen) {
      // 只有「本地判定」的冻结（断连/超时）才尝试重连订阅；宿主快照自带
      // frozen:true 说明宿主在线，重新订阅只会打断冻结快照。
      _maybeResubscribeHome(state);
    } else {
      // 收到非冻结快照：恢复成功，下一轮断连重新计数。
      _homeResubscribeAttempts = 0;
      _homeResubscribeWaitTicks = 0;
    }
    // 门对象以最新快照为准（revision 排序），并作为 home.doors 的来源供页面
    // 重载/重入时原子恢复；逐条 door-state 仍用于后续变化与旧页面兼容。
    _rememberHomeDoors([
      for (final door in state.doors)
        WorldDoorState(
          doorId: door.doorId,
          state: door.state,
          revision: door.revision,
          pendingClose: door.pendingClose,
        ),
    ]);
    for (final door in state.doors) {
      _sendDoorState(
        door.doorId,
        door.state,
        revision: door.revision,
        pendingClose: door.pendingClose,
      );
    }
    // R3/W5：对象全量变化/恢复 → `object-state`（页面按 generation/layoutVersion
    // 与每个对象 revision 应用；旧代次整帧丢弃）。
    _syncHomeObjects(state);
    if (wasFrozen && !state.frozen) {
      // 解冻：恢复页面互动并整份重发 home（对象/安全点以宿主为准；座位不自动恢复）。
      _resumeInteractionsFromFreeze();
      _sendHome();
    }
    _syncHomeResidents(state);
  }

  /// R3/W5：把控制器收敛出的对象全量转发为 `object-state`（内容不变不重发）。
  void _syncHomeObjects(HomeViewState state) {
    if (state.generation > _homeGeneration) {
      _homeGeneration = state.generation;
    }
    if (!state.objectsKnown) {
      // 旧宿主/旧测试帧没有 objects：保留当前对象，不发 proto 不支持的消息。
      return;
    }
    final objects = List<WorldObjectState>.unmodifiable(state.objects);
    final signature = jsonEncode([
      _homeGeneration,
      _homeLayoutVersion,
      for (final object in objects) object.toJson(),
    ]);
    if (signature == _objectStateSignature) return;
    _homeObjects = objects;
    _objectStateSignature = signature;
    _send(
      _host.objectState(
        objects: objects,
        layoutVersion: _homeLayoutVersion,
        generation: _homeGeneration,
      ),
    );
  }

  /// 室内居民更新：只推送内容真正变化的帧，避免 2–5Hz 重复消息。
  ///
  /// 同模型引用的后续帧即使居民内容签名相同，也可能需要把仍被引用但尚未
  /// 就绪的 owner 重新鉴权（离线恢复后同一引用重新到达），因此在这种情况下
  /// 仍调用 [_publishRoom]（不会重复注册已就绪模型）。
  void _syncHomeResidents(HomeViewState state) {
    final street = _street;
    final home = _home;
    if (street == null || home == null) return;
    final residents = <Street3DResident>[
      for (final record in state.residents) street.interiorResident(record),
    ];
    final signature = jsonEncode([
      for (final resident in residents) resident.toJson(),
    ]);
    final changed = signature != _homePresenceSignature;
    _homePresenceSignature = signature;
    if (changed) {
      _home = OfflineHomeSnapshot(
        layout: home.layout,
        residents: residents,
        localDefault: home.localDefault,
        pendingSync: home.pendingSync,
      );
    }
    // 预算按 owner+引用保留：同签名重发、其他居民/门状态变化不重置计数。
    // 只有引用变化（_publishRoom 的 refsChanged 分支）或有效重连
    // （_invalidateRoomReadyForReauth）才重置。
    final service = widget.publicVrm;
    // 居民内容未变时，仅当仍有被引用但未就绪/处于退避窗口/服务层已拉黑的
    // 好友模型才重发（同引用集合的新帧是"同一引用重新到达"的重新鉴权时机）；
    // 内容变化的帧总是重发。已用尽预算的 owner 不会因帧重发而被重置。
    final hasPending = residents.any((r) {
      final id = r.record.residentId;
      return r.role == Street3DRole.friend &&
          r.record.publicVrm != null &&
          (!_roomReady.containsKey(id) ||
              _roomRetryAt.containsKey(id) ||
              (service != null && service.isDenied(id)));
    });
    if (changed || hasPending) _publishRoom(residents);
  }

  void _onHomeRevocation(HomeRevocation revocation) {
    if (!mounted) return;
    final home = _home;
    if (home == null || revocation.spaceId != home.layout.spaceId) return;
    final notice = switch (revocation.reason) {
      'visit_ended' => '拜访已结束，已返回街区。',
      'visit_timed_out' => '室内拜访超时，已返回街区。',
      'invitation_revoked' || 'access_revoked' => '室内访问权限已被撤销，已返回街区。',
      'blocked' => '已被主人拉黑，已离开好友的家。',
      'host_restart' => '宿主已重启，已回到安全点。',
      _ => '室内访问已结束，已返回街区。',
    };
    setState(() => _visitNotice = notice);
    _exitHome();
  }

  /// 转发一扇门的宿主权威状态。
  ///
  /// revision 低于已转发值的旧回显（例如更慢的门交互响应/旧快照）直接丢弃，
  /// 绝不把页面上的门状态倒退；同 revision 同内容不重复发送。pendingClose
  /// 仅在为 true 时写出，保持旧页面的 {doorId,state,revision} 形状。
  void _sendDoorState(
    String doorId,
    String state, {
    int revision = 0,
    bool pendingClose = false,
    String? reason,
  }) {
    final previous = _doorEchoes[doorId];
    if (previous != null && revision < previous.revision) return;
    if (previous != null &&
        revision == previous.revision &&
        previous.state == state &&
        previous.pendingClose == pendingClose &&
        previous.reason == reason) {
      return;
    }
    _doorEchoes[doorId] = (
      revision: revision,
      state: state,
      pendingClose: pendingClose,
      reason: reason,
    );
    _send(
      _host.doorState(
        doorId: doorId,
        state: state,
        reason: reason,
        revision: revision,
        pendingClose: pendingClose ? true : null,
      ),
    );
  }

  void _sendLayout() {
    final street = _street;
    if (!_acked || _laidOut || street == null) return;
    _laidOut = true;
    _send(_host.layout(_stampForPage(street.spaces)));
    _startPolling();
  }

  /// The page only rebuilds a villa when its version strictly increases. Use a
  /// per-space monotonic display version on every send, including re-sends
  /// after an edit where the host receipt may equal the draft version.
  List<Street3DSpace> _stampForPage(List<Street3DSpace> spaces) => [
    for (final space in spaces) _withMonotonicVersion(space),
  ];

  Street3DSpace _withMonotonicVersion(Street3DSpace space) {
    final id = space.layout.spaceId;
    final display = space.displayVersion ?? 0;
    final base = space.layout.version > display
        ? space.layout.version
        : display;
    final last = _sentVersions[id] ?? 0;
    final version = last >= base ? last + 1 : base;
    _sentVersions[id] = version;
    return Street3DSpace(
      layout: space.layout,
      slot: space.slot,
      label: space.label,
      relation: space.relation,
      displayVersion: version,
    );
  }

  void _startPolling() {
    _stopPolling();
    final street = _street;
    if (_paused || !_laidOut || _problem != null || _home != null) return;
    if (street == null || street.spaces.isEmpty) return;
    // Keep the first (or last cached) presence frame, but an offline street has
    // no live position authority to poll.
    unawaited(_poll());
    if (street.offline) return;
    _timer = Timer.periodic(widget.presenceInterval, (_) => unawaited(_poll()));
    _startWorldPush();
  }

  void _stopPolling() {
    _timer?.cancel();
    _timer = null;
    _stopWorldPush();
  }

  /// v2.1 §5.6：在线时订阅 world 推送，把快照居民喂进既有 presence 桥接。
  ///
  /// 推送**补充**轮询（latest-wins 收敛）；旧宿主/离线/无控制器时静默回退轮询。
  void _startWorldPush() {
    _stopWorldPush();
    final street = _street;
    final source = widget.source;
    if (_paused || !_laidOut || _problem != null || _home != null) return;
    if (street == null || street.offline) return;
    if (source is! Street3DWorldSyncSource) return;
    final controller = source.worldSync;
    if (controller == null) return;
    unawaited(source.watchSpaces([...street.spaceIds, 'street']));
    _worldPush = controller.snapshots.listen((_) => _pushPresence());
  }

  void _stopWorldPush() {
    _worldPush?.cancel();
    _worldPush = null;
  }

  void _pushPresence() {
    final street = _street;
    final source = widget.source;
    if (!mounted ||
        _paused ||
        street == null ||
        _home != null ||
        _surface == null) {
      return;
    }
    if (source is! Street3DWorldSyncSource) return;
    final controller = source.worldSync;
    if (controller == null) return;
    final records = <WorldPresenceRecord>[];
    final seen = <String>{};
    for (final spaceId in [...street.spaceIds, 'street']) {
      final snap = controller.latest(spaceId);
      if (snap == null) continue;
      for (final record in snap.residents) {
        if (seen.add(record.residentId)) records.add(record);
      }
    }
    _send(
      _host.presence(_nextT(), [
        for (final record in records) street.resident(record),
      ]),
    );
  }

  Future<void> _poll() async {
    final street = _street;
    final source = widget.source;
    if (_polling || _paused || street == null || source == null) return;
    if (street.spaces.isEmpty || _home != null) return;
    final homeRequest = _homeRequests;
    _polling = true;
    try {
      final records = await source.presence(street.spaceIds);
      if (!mounted ||
          _paused ||
          _home != null ||
          _homeRequests != homeRequest ||
          !identical(_street, street) ||
          _surface == null) {
        return;
      }
      _send(
        _host.presence(_nextT(), [
          for (final record in records) street.resident(record),
        ]),
      );
      _updateHerStatus(street, records);
      await _refreshJourney(street, source);
      if (_failedPolls >= _quietFailures) {
        setState(() => _failedPolls = 0);
      } else {
        _failedPolls = 0;
      }
    } catch (_) {
      if (!mounted) return;
      _failedPolls += 1;
      if (_failedPolls == _quietFailures) setState(() {});
    } finally {
      _polling = false;
    }
  }

  /// Keeps the on-screen status of the owner's AI residents in step with the
  /// host's optional life fields without rebuilding the page every 500 ms.
  void _updateHerStatus(
    Street3DStreet street,
    List<WorldPresenceRecord> records,
  ) {
    final own = <String>{
      for (final entry in street.people.entries)
        if (entry.value.role == Street3DRole.ownAi) entry.key,
    };
    if (own.isEmpty) return;
    final relevant = records
        .where((record) => own.contains(record.residentId))
        .toList(growable: false);
    final signature = [
      for (final record in relevant)
        '${record.residentId}|${record.spaceId}|${record.status?.wire ?? ''}'
            '|${record.label ?? ''}',
    ].join(';');
    if (signature == _herSignature) return;
    setState(() {
      _herSignature = signature;
      _records = List<WorldPresenceRecord>.unmodifiable(relevant);
    });
  }

  /// Where and how she is, from the presence runtime the host already sends.
  ///
  /// Returns one row per active own AI. A recorded resident with the optional
  /// life fields shows the host's status tag; offline/away shows 「离开」. When
  /// the host is unreachable nothing is invented: the row says she is away.
  List<_HerStatus> _herStatuses() {
    final street = _street;
    if (street == null || !_ready || _home != null) {
      return const <_HerStatus>[];
    }
    final ais = <(String, String?)>[
      for (final entry in street.people.entries)
        if (entry.value.role == Street3DRole.ownAi)
          (entry.key, entry.value.label),
    ];
    if (ais.isEmpty) return const <_HerStatus>[];
    final unreachable = _problem != null || _failedPolls >= _quietFailures;
    if (unreachable) {
      return [
        for (final (id, name) in ais)
          _HerStatus(
            accountId: id,
            name: name ?? id,
            status: '离开',
            detail: '宿主不在线，她暂停了',
          ),
      ];
    }
    final byId = <String, WorldPresenceRecord>{
      for (final record in _records) record.residentId: record,
    };
    final spaces = <String, Street3DSpace>{
      for (final space in street.spaces) space.layout.spaceId: space,
    };
    return [
      for (final (id, name) in ais)
        if (byId[id] case final record?)
          _HerStatus(
            accountId: id,
            name: name ?? id,
            status: _statusOf(record),
            place: spaces[record.spaceId]?.label,
          )
        else
          _HerStatus(accountId: id, name: name ?? id, detail: '不在已显示的街区里'),
    ];
  }

  static String? _statusOf(WorldPresenceRecord record) {
    final status = record.status;
    if (status == WorldPresenceStatus.offline ||
        status == WorldPresenceStatus.away) {
      return '离开';
    }
    final label = record.label?.trim();
    if (label != null && label.isNotEmpty) return label;
    return switch (status) {
      WorldPresenceStatus.online => '在线',
      WorldPresenceStatus.busy => '忙碌',
      _ => null,
    };
  }

  /// Presence times must increase strictly within one page session.
  int _nextT() {
    final now = _clock.elapsedMilliseconds;
    _lastT = now > _lastT ? now : _lastT + 1;
    return _lastT;
  }

  void _pause() {
    if (_paused) return;
    _paused = true;
    // 失焦/切后台时丢弃未提交的移动意图，恢复后不补发旧方向。
    _clearWalkInput();
    _stopPolling();
    // R3/W5：页面 pause 会取消本地座位/持物预测；对应 claim 不再续租。
    if (_home != null && _homeOnline) {
      _activeClaims.clear();
      _claimsSynced = false;
      _stopHeartbeat();
    }
    if (_acked) _send(_host.pause());
    final surface = _surface;
    if (surface != null) unawaited(surface.pause());
    // 后台期间不跑模型重试：取消在途读取并递增代次（旧回调作废），停止
    // 定时器；被取消的在途尝试计入已用预算；恢复后按剩余预算与退避继续。
    _roomGen += 1;
    for (final id in _roomReads.keys.toList()) {
      _roomReads.remove(id)?.cancel();
      _roomReadGen.remove(id);
      final attempts = (_roomAttempts[id] ?? 0) + 1;
      _roomAttempts[id] = attempts;
      _roomAttemptRef[id] = _roomKeys[id] ?? _roomAttemptRef[id] ?? '';
      if (attempts >= _maxRoomModelAttempts) {
        _roomGaveUp.add(id);
      } else {
        _roomRetryAt[id] = DateTime.now().add(
          Duration(milliseconds: 500 * (1 << (attempts - 1))),
        );
      }
    }
    _roomReads.clear();
    _roomReadGen.clear();
    _roomModelRetryTimer?.cancel();
    _roomModelRetryTimer = null;
  }

  void _resume() {
    if (!_paused) return;
    _paused = false;
    final surface = _surface;
    if (surface != null) unawaited(surface.resume());
    // 宿主冻结中的室内保持页面挂起；解冻由 _onHomeState 负责 resume + 重发 home。
    final frozenHome = _home != null && _homeOnline && _homeFrozen;
    if (_acked && !frozenHome) _send(_host.resume());
    _startPolling();
    // 暂停期间到达的室内首页帧被跳过；恢复时从控制器补投最新状态（断连冻结
    // 也会在这里触发有界的重连订阅）。
    if (_homeOnline) _syncHomeFromController();
    // 前台恢复：按剩余预算继续——重新按剩余退避重新装定时器，并对仍被引用
    // 但未就绪、未在退避窗口、未用尽预算的模型重新鉴权（不重置已用次数）。
    if (_homeOnline) {
      _armRoomModelRetry();
      final home = _home;
      if (home != null) _publishRoom(home.residents);
    }
    // R3/W5：页面 onResume 不会清除互动挂起（onPause 置位）；恢复后整份重发
    // home（对象/安全点以宿主为准，座位不自动恢复）并重新发现/续租 claim。
    if (_homeOnline && _acked && !frozenHome) {
      _sendHome();
      _startHeartbeat();
    }
    // 429 重试在暂停时被推迟：恢复后立刻在合法时隙补发挂起的切房。
    if (_homeOnline &&
        _pendingRoomChangeRoomId != null &&
        _roomRetryTimer == null) {
      unawaited(_submitPendingRoomChange());
    }
  }

  void _fail(_Problem problem) {
    _stopPolling();
    _stopHomeSync();
    _resetInteractSession();
    _resetHomeEchoes();
    _clearWalkInput();
    _cancelRoomChangeRetry();
    _playerEpoch += 1;
    _walkRequestSerial += 1;
    _indoorPose = null;
    _homeDoors = const <WorldDoorState>[];
    _detach();
    setState(() {
      _problem = problem;
      _acked = false;
      _laidOut = false;
      _ready = false;
      _home = null;
      _homeOnline = false;
      _homeFrozen = false;
      _homeRequests += 1;
    });
  }

  void _retry() {
    setState(() {
      _problem = null;
      _failedPolls = 0;
      _surfaceKey = UniqueKey();
    });
    // A cached street can become live after reconnecting: reload it instead of
    // rendering the frozen copy forever.
    final street = _street;
    if (street == null || street.offline) _load();
  }

  String? _bannerText() {
    final street = _street;
    final notes = <String>[];
    final visitNotice = _visitNotice;
    if (visitNotice != null && visitNotice.isNotEmpty) notes.add(visitNotice);
    if (street?.offline == true) {
      final cachedAt = street!.cachedAt;
      notes.add(
        cachedAt == null
            ? '离线：显示本机加密缓存。'
            : '离线：显示本机加密缓存（上次同步 ${_clockLabel(cachedAt)}）。',
      );
      notes.add('居民位置已冻结，联网后恢复实时更新。');
    } else if (_failedPolls >= _quietFailures) {
      notes.add('暂时读不到居民的位置，正在重试。');
    }
    if (street == null) return notes.isEmpty ? null : notes.join('\n');
    if (street.pendingVillaSync) notes.add('你的别墅改动待联网同步。');
    final syncNotice = street.syncNotice;
    if (syncNotice != null && syncNotice.isNotEmpty) notes.add(syncNotice);
    if (!street.offline) {
      if (street.spaces.isEmpty) {
        notes.add('街区里还没有别墅：自己、自己的 AI 或好友保存房间布局后，别墅会出现在这条街上。');
      }
      if (street.failedSpaces > 0) {
        notes.add('有 ${street.failedSpaces} 栋别墅暂时读取失败，没有显示。');
      }
      if (street.friendsFailed) {
        notes.add('好友列表暂时读取失败，好友的别墅没有显示。');
      }
    }
    return notes.isEmpty ? null : notes.join('\n');
  }

  static String _clockLabel(DateTime at) {
    final local = at.toLocal();
    String two(int value) => value.toString().padLeft(2, '0');
    return '${two(local.hour)}:${two(local.minute)}';
  }

  @override
  Widget build(BuildContext context) {
    final problem = _problem;
    final builder = widget.surfaceBuilder;
    final Widget body;
    if (problem != null || builder == null) {
      final shown = problem ?? _Problem.unsupported;
      body = StatusPanel(
        key: const Key('street3d-problem'),
        icon: shown.icon,
        title: shown.title,
        detail: shown.detail,
        tone: shown.tone,
        fill: true,
        action: shown.canRetry
            ? FilledButton(
                key: const Key('street3d-retry'),
                onPressed: _retry,
                child: const Text('重试'),
              )
            : null,
      );
    } else {
      final home = _home;
      final banner = home == null ? _bannerText() : null;
      String? homeBanner;
      if (home != null) {
        final lines = <String>[];
        if (home.localDefault) {
          lines.add('本机默认自宅（未保存）\n仅在本机内存生成，不会自动同步。');
          lines.add('离线只读：物件互动已停用。');
        } else if (!_homeOnline) {
          // R3/W5 离线只读：缓存内景不提供物件互动，明确提示且不本地假装占用。
          if (_homeFrozen) {
            lines.add('宿主连接已断开，室内画面已冻结；恢复后继续同步。');
          }
          lines.add('离线：自己的家来自本机加密缓存，居民位置已冻结。');
          lines.add('离线只读：物件互动已停用。');
        } else {
          if (_homeFrozen) {
            lines.add('宿主连接已断开，室内画面已冻结；恢复后继续同步。');
          }
          if (_homeVisitor) {
            lines.add('受邀进入 ${_homeHostLabel ?? '好友'} 的家：可以开关门、灯和坐座椅，不能拿放物件。');
          }
        }
        if (lines.isNotEmpty) homeBanner = lines.join('\n');
      }
      final interactNotice = home == null ? null : _interactNotice;
      final her = _herStatuses();
      body = Stack(
        children: [
          Positioned.fill(
            child: KeyedSubtree(
              key: _surfaceKey,
              child: builder(context, _attach),
            ),
          ),
          if (!_ready)
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(key: Key('street3d-loading')),
            ),
          // R3/U1 W5: overlays share one column instead of independently pinned
          // boxes. Her status card and a top banner can no longer occupy the
          // same top:12 slot, and the interact notice sits directly above the
          // home controls instead of a fixed bottom:116 that the controls grow
          // into at large text. The empty middle stays pointer-transparent so
          // the page keeps its gestures; when 200% text needs more room than
          // the screen has, the bottom group scrolls rather than covering the
          // status card or clipping the reason.
          Positioned.fill(
            child: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (her.isNotEmpty)
                      IgnorePointer(child: _HerStatusCard(statuses: her)),
                    if (her.isNotEmpty && homeBanner != null)
                      const SizedBox(height: 8),
                    if (homeBanner != null) _Banner(homeBanner),
                    Expanded(
                      child: Align(
                        alignment: Alignment.bottomCenter,
                        child: SingleChildScrollView(
                          reverse: true,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (interactNotice != null) ...[
                                _InteractNotice(text: interactNotice),
                                const SizedBox(height: 8),
                              ],
                              if (home != null)
                                _HomeControls(
                                  home: home,
                                  room: _homeRoom,
                                  roomIndex: _homeRoomIndex,
                                  onSelect: _selectHomeRoom,
                                  hostLabel: _homeVisitor
                                      ? _homeHostLabel
                                      : null,
                                )
                              else if (banner != null)
                                _Banner(banner),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        leading: _home == null
            ? null
            : IconButton(
                key: const Key('street3d-exit-home'),
                tooltip: '返回街区',
                icon: const Icon(Icons.arrow_back),
                onPressed: _exitHome,
              ),
        title: Text(
          _home == null
              ? '3D 街区'
              : _homeOnline
              ? (_homeVisitor ? '${_homeHostLabel ?? '好友'}的家' : '我的家')
              : '我的家（离线）',
        ),
      ),
      body: body,
    );
  }
}

/// R3/W5 轻量交互提示（拒绝原因/冻结/恢复）：不是底部大面板，不遮挡房间条。
class _InteractNotice extends StatelessWidget {
  const _InteractNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
    return Semantics(
      liveRegion: true,
      child: Material(
        key: const Key('street3d-interact-notice'),
        color: palette.surfaceContainerHigh.withValues(alpha: 0.96),
        borderRadius: BorderRadius.circular(12),
        elevation: 3,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            children: [
              Icon(
                Icons.info_outline,
                size: 18,
                color: palette.onSurfaceVariant,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  text,
                  style: theme.textTheme.bodyMedium,
                  // R3/U1 W5: the reason must stay readable at 200% text; the
                  // overlay column gives it room instead of ellipsizing it.
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Semantics(
      liveRegion: true,
      child: Material(
        key: const Key('street3d-banner'),
        color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: 0.94),
        borderRadius: BorderRadius.circular(12),
        elevation: 2,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Text(text, style: theme.textTheme.bodyMedium),
        ),
      ),
    );
  }
}

class _HomeControls extends StatelessWidget {
  const _HomeControls({
    required this.home,
    required this.room,
    required this.roomIndex,
    required this.onSelect,
    this.hostLabel,
  });

  final OfflineHomeSnapshot home;
  final WorldRoomLayout? room;
  final int roomIndex;
  final ValueChanged<int> onSelect;

  /// R3/W5 访客内景：主人家的显示名；null 表示自己的家。
  final String? hostLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
    final host = hostLabel;
    return Material(
      key: const Key('street3d-home-interior'),
      color: palette.surfaceContainerHigh.withValues(alpha: 0.96),
      borderRadius: BorderRadius.circular(12),
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              host == null
                  ? '已进入室内 · ${room?.name ?? '空房间'}'
                  : '在 $host 的家 · ${room?.name ?? '空房间'}',
              key: const Key('street3d-home-room-title'),
              style: theme.textTheme.titleSmall,
            ),
            if (host != null)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  '受邀访客 · 可开关门、灯和坐座椅',
                  key: const Key('street3d-visitor-hint'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.onSurfaceVariant,
                  ),
                ),
              ),
            if (home.layout.rooms.length > 1)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < home.layout.rooms.length; i++) ...[
                      if (i > 0) const SizedBox(width: 8),
                      ChoiceChip(
                        key: Key(
                          'street3d-home-room-${home.layout.rooms[i].roomId}',
                        ),
                        label: Text(home.layout.rooms[i].name),
                        selected: i == roomIndex,
                        onSelected: (_) => onSelect(i),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// One own-AI row above the street: who she is, how she is and where she is.
class _HerStatus {
  const _HerStatus({
    required this.accountId,
    required this.name,
    this.status,
    this.place,
    this.detail,
  });

  final String accountId;
  final String name;

  /// 宿主给的短状态（如「在线」「在家看书」）；没有来源时为 null，不编造。
  final String? status;

  /// 她所在别墅的显示名；未知时为 null。
  final String? place;

  /// 一句诚实的补充：宿主离线或她不在已显示的街区里。
  final String? detail;
}

/// The owner's AI residents' current status, read from the same presence
/// snapshots the street already polls; it never adds a position of its own.
class _HerStatusCard extends StatelessWidget {
  const _HerStatusCard({required this.statuses});

  final List<_HerStatus> statuses;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
    return Material(
      key: const Key('street3d-her-status'),
      color: palette.surfaceContainerHigh.withValues(alpha: 0.94),
      borderRadius: BorderRadius.circular(12),
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < statuses.length; i++) ...[
              if (i > 0) const SizedBox(height: 8),
              _HerStatusRow(status: statuses[i]),
            ],
          ],
        ),
      ),
    );
  }
}

class _HerStatusRow extends StatelessWidget {
  const _HerStatusRow({required this.status});

  final _HerStatus status;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
    final statusLabel = status.status;
    final place = status.place;
    final detail = status.detail;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          Icons.person_pin_circle_outlined,
          size: 20,
          color: palette.onSurfaceVariant,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Text(
                      status.name,
                      style: theme.textTheme.titleSmall,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (statusLabel != null) ...[
                    const SizedBox(width: 8),
                    DecoratedBox(
                      decoration: ShapeDecoration(
                        color: statusLabel == '离开'
                            ? palette.surfaceContainerHighest
                            : palette.secondaryContainer,
                        shape: const StadiumBorder(),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        child: Text(
                          statusLabel,
                          key: Key('street3d-her-status-${status.accountId}'),
                          style: theme.textTheme.labelSmall?.copyWith(
                            color: palette.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
              if (place != null)
                Text('在 $place', style: theme.textTheme.bodySmall),
              if (detail != null)
                Text(
                  detail,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: palette.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
