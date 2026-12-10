import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/host_connection.dart';
import '../../net/world_api.dart';
import 'offline_home.dart';
import 'street3d_protocol.dart';
import 'street3d_source.dart';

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
    super.key,
    required this.source,
    required this.surfaceBuilder,
    this.homeRepository,
    this.presenceInterval = const Duration(milliseconds: 500),
  });

  /// Null when there is no host connection.
  final Street3DDataSource? source;

  /// Null when the current test or host environment has no 3D surface.
  final Street3DSurfaceBuilder? surfaceBuilder;

  /// Optional cache-only own-home entry. Supplying this enables the street ↔
  /// interior transition without changing the existing source or host APIs.
  final OfflineHomeRepository? homeRepository;

  final Duration presenceInterval;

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
  int _roomSeq = 0;

  /// v1.4 local-player intent in flight; the newest pending intent wins.
  bool _walkInFlight = false;
  Street3DInput? _pendingWalk;

  /// Whether the page should report joystick input (v1.4 `config.walk`).
  ///
  /// Requires an online host walk source; the interior is a local scene and
  /// offline streets have no position authority, so both stay local-only.
  bool get _walkEnabled {
    final source = widget.source;
    if (source is! Street3DWalkSource || !source.walkAvailable) return false;
    if (_paused || _home != null) return false;
    final street = _street;
    return street != null && !street.offline;
  }

  /// Forwards one bounded move intent to the host and echoes the authoritative
  /// position back to the page as `player`. Never invents a position itself.
  void _submitWalk(Street3DInput input) {
    final source = widget.source;
    if (source is! Street3DWalkSource || !_walkEnabled) return;
    if (_walkInFlight) {
      _pendingWalk = input;
      return;
    }
    _walkInFlight = true;
    unawaited(() async {
      try {
        final snapshot = await source.walk(
          dx: input.dx,
          dz: input.dz,
          seq: input.seq,
        );
        if (!mounted || !_acked) return;
        final record = snapshot.record;
        if (record.spaceId == 'street') {
          _send(
            _host.player(
              seq: snapshot.seq,
              x: record.x,
              z: record.z,
              yaw: record.yaw,
            ),
          );
        }
      } on HostRequestException {
        // Old host without the walk route: the page keeps its local prediction.
      } catch (_) {
        // Transient failures are honest silence: the page keeps predicting.
      } finally {
        _walkInFlight = false;
        final pending = _pendingWalk;
        _pendingWalk = null;
        if (pending != null && mounted) _submitWalk(pending);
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
    WidgetsBinding.instance.removeObserver(this);
    _stopPolling();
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
      setState(() {
        _street = street;
        _home = null;
        _homeRequests += 1;
        _records = const <WorldPresenceRecord>[];
        _herSignature = '';
      });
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
    _pageMessages?.cancel();
    _surfaceFailures?.cancel();
    _pageMessages = null;
    _surfaceFailures = null;
    _surface?.dispose();
    _surface = null;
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
        _send(_host.helloAck(theme: theme, walk: _walkEnabled));
        if (_paused) _send(_host.pause());
        _sendLayout();
        if (_home != null) _sendHome();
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

  Future<void> _startVisit(Street3DSpace target) async {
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
    if (journey == null ||
        street.offline ||
        source is! Street3DVisitSource ||
        !source.visitAvailable) {
      return;
    }
    try {
      final current = await source.currentVisit();
      if (!mounted || current == null || !identical(_street, street)) return;
      final target = street.spaces
          .where((space) => space.layout.spaceId == current.hostOwnerId)
          .firstOrNull;
      setState(() {
        _journey = current;
        _visitNotice = _journeyNotice(
          current,
          target?.label ?? current.hostOwnerId,
        );
      });
    } catch (_) {
      // Presence polling already has its own honest failure banner. Keep the
      // last accepted journey state rather than inventing arrival or failure.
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
    final request = ++_homeRequests;
    try {
      final entry = await source.enterHome(
        spaceId: requested,
        doorId: intent.doorId,
      );
      if (!mounted || request != _homeRequests) return;
      final street = _street;
      if (street == null) return;
      // 页面 v1.6 的 home 仍是 self 室内；好友授权记录/门权限已在宿主判定，
      // 不伪造一个好友内景（页面协议 relation 必须是 self）。
      if (requested != _selfSpaceId) {
        setState(() {
          _visitNotice = '已进入好友室内授权范围；好友内景渲染将在后续接入。';
        });
        return;
      }
      final residents = <Street3DResident>[
        for (final record in entry.positions) street.interiorResident(record),
      ];
      setState(() {
        _home = OfflineHomeSnapshot(
          layout: entry.layout,
          residents: residents,
          localDefault: false,
          pendingSync: false,
        );
        _homeRoomIndex = 0;
        _ready = false;
      });
      _stopPolling();
      _sendHome();
    } on HostRequestException catch (error) {
      if (!mounted || request != _homeRequests) return;
      if (repository != null &&
          requested == repository.selfId &&
          error.failure.code == FailureCode.notFound) {
        await _enterHome();
        return;
      }
      setState(() => _visitNotice = '当前不能进入室内（需要主人或有效室内邀请）。');
    } catch (_) {
      if (!mounted || request != _homeRequests) return;
      if (repository != null && requested == repository.selfId) {
        await _enterHome();
      }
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
      _send(
        _host.doorState(
          doorId: state.doorId,
          state: state.state,
          reason: state.reason,
        ),
      );
    } on HostRequestException {
      // 旧宿主没有门路由：页面保持本地动画，不伪造宿主确认。
    }
  }

  Future<void> _changeRoomFromPage(Street3DRoomChange intent) async {
    final home = _home;
    if (home == null) return;
    final source = widget.source;
    if (source is Street3DDoorSource && source.doorAvailable) {
      try {
        await source.roomChange(
          spaceId: home.layout.spaceId,
          roomId: intent.roomId,
          seq: ++_roomSeq,
        );
      } on HostRequestException {
        return;
      }
    }
    final index = home.layout.rooms.indexWhere(
      (room) => room.roomId == intent.roomId,
    );
    if (index >= 0) _selectHomeRoom(index);
  }

  Future<void> _enterHome() async {
    final repository = widget.homeRepository;
    if (repository == null) return;
    final request = ++_homeRequests;
    try {
      final home = await repository.enter();
      if (!mounted || request != _homeRequests) return;
      _stopPolling();
      setState(() {
        _home = home;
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
    final repository = widget.homeRepository;
    if (!_acked || home == null) return;
    _stopPolling();
    _send(
      _host.home(
        selfId: repository?.selfId ?? home.layout.spaceId,
        layout: home.layout,
        residents: home.residents,
        localDefault: home.localDefault,
        roomId: _homeRoom?.roomId,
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
    _homeRequests += 1;
    setState(() {
      _home = null;
      _homeRoomIndex = 0;
      _ready = false;
    });
    _send(_host.homeExit());
    _laidOut = false;
    _sendLayout();
    // Interior orbit mode has no meaningful street framing to restore. An
    // explicit overview focus moves the same camera back to the street.
    _send(_host.focusOverview());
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
    _stopPolling();
    if (_acked) _send(_host.pause());
    final surface = _surface;
    if (surface != null) unawaited(surface.pause());
  }

  void _resume() {
    if (!_paused) return;
    _paused = false;
    final surface = _surface;
    if (surface != null) unawaited(surface.resume());
    if (_acked) _send(_host.resume());
    _startPolling();
  }

  void _fail(_Problem problem) {
    _stopPolling();
    _detach();
    setState(() {
      _problem = problem;
      _acked = false;
      _laidOut = false;
      _ready = false;
      _home = null;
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
          if (her.isNotEmpty)
            Positioned(
              top: 12,
              left: 12,
              right: 12,
              child: IgnorePointer(child: _HerStatusCard(statuses: her)),
            ),
          if (home != null)
            Positioned(
              top: 12,
              left: 12,
              right: 12,
              child: SafeArea(
                child: _Banner(
                  home.localDefault
                      ? '本机默认自宅（未保存）\n仅在本机内存生成，不会自动同步。'
                      : '离线：自己的家来自本机加密缓存，居民位置已冻结。',
                ),
              ),
            ),
          if (home != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: 12,
              child: SafeArea(
                child: _HomeControls(
                  home: home,
                  room: _homeRoom,
                  roomIndex: _homeRoomIndex,
                  onSelect: _selectHomeRoom,
                ),
              ),
            )
          else if (banner != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: 12,
              child: SafeArea(child: _Banner(banner)),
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
        title: Text(_home == null ? '3D 街区' : '我的家（离线）'),
      ),
      body: body,
    );
  }
}

class _Banner extends StatelessWidget {
  const _Banner(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      key: const Key('street3d-banner'),
      color: theme.colorScheme.surfaceContainerHigh.withValues(alpha: 0.94),
      borderRadius: BorderRadius.circular(12),
      elevation: 2,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Text(text, style: theme.textTheme.bodyMedium),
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
  });

  final OfflineHomeSnapshot home;
  final WorldRoomLayout? room;
  final int roomIndex;
  final ValueChanged<int> onSelect;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final palette = theme.colorScheme;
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
              '已进入室内 · ${room?.name ?? '空房间'}',
              style: theme.textTheme.titleSmall,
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
