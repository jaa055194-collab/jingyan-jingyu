import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../app/status_panel.dart';
import '../../net/world_api.dart';
import '../../ui/ui.dart';
import 'offline_home.dart';
import 'street3d_protocol.dart';
import 'street3d_quality.dart';
import 'street3d_screen.dart';
import 'street3d_telemetry.dart';

/// Standalone cache-only entry to the signed-in account's own 3D interior.
///
/// The shell can also let [Street3DScreen] perform the same transition in its
/// existing WebView. This widget is useful when the caller already has an
/// [OfflineHomeRepository] and wants a dedicated route. It adds no network,
/// avatar or storage integration of its own.
class OfflineHomeScreen extends StatefulWidget {
  const OfflineHomeScreen({
    super.key,
    required this.repository,
    required this.surfaceBuilder,
    this.spaceId,
    this.onExit,
    this.quality = street3dDefaultQuality,
    this.captureStats = false,
    this.telemetry,
  });

  final OfflineHomeRepository repository;
  final Street3DSurfaceBuilder? surfaceBuilder;
  final String? spaceId;
  final VoidCallback? onExit;

  /// Explicit W6 quality tier sent in hello-ack (same tiers as the online
  /// street entry).
  final Street3DQuality quality;

  /// W6 capture mode: when true, hello-ack asks for `statsIntervalMs = 1000`.
  final bool captureStats;

  /// Where stats windows go; null uses [Street3DTelemetryController.instance].
  final Street3DTelemetryController? telemetry;

  @override
  State<OfflineHomeScreen> createState() => _OfflineHomeScreenState();
}

class _OfflineHomeScreenState extends State<OfflineHomeScreen>
    with WidgetsBindingObserver {
  final _host = Street3DHostMessages();
  Street3DSurface? _surface;
  StreamSubscription<String>? _messages;
  StreamSubscription<Street3DSurfaceFailure>? _failures;
  OfflineHomeSnapshot? _home;
  Object? _problem;
  bool _loading = true;
  bool _acked = false;
  bool _ready = false;
  bool _paused = false;
  var _roomIndex = 0;

  /// R3/W5：离线只读提示（页面误发互动请求时显示；常驻只读说明在 banner 中）。
  String? _offlineNotice;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _load();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _detach();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_paused) {
        _paused = false;
        unawaited(_surface?.resume());
        _send(_host.resume());
      }
    } else if (state != AppLifecycleState.inactive && !_paused) {
      _paused = true;
      unawaited(_surface?.pause());
      _send(_host.pause());
    }
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _problem = null;
      _ready = false;
      _acked = false;
    });
    _detach();
    try {
      final home = await widget.repository.enter(spaceId: widget.spaceId);
      if (!mounted) return;
      setState(() {
        _home = home;
        _loading = false;
        _roomIndex = 0;
        _offlineNotice = null;
      });
      _sendHome();
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _problem = error;
        _loading = false;
        _home = null;
      });
    }
  }

  void _attach(Street3DSurface surface) {
    if (!mounted || _home == null || _problem != null) {
      surface.dispose();
      return;
    }
    _detach();
    _surface = surface;
    _messages = surface.messages.listen(_onMessage);
    _failures = surface.failures.listen((failure) {
      if (mounted) setState(() => _problem = failure);
    });
    if (_paused) unawaited(surface.pause());
  }

  void _detach() {
    _messages?.cancel();
    _failures?.cancel();
    _messages = null;
    _failures = null;
    _surface?.dispose();
    _surface = null;
  }

  void _send(String json) {
    final surface = _surface;
    if (surface != null) unawaited(surface.send(json));
  }

  void _onMessage(String raw) {
    if (!mounted) return;
    switch (Street3DPageMessage.parse(raw)) {
      case final Street3DHello hello:
        if (!hello.compatible) {
          setState(() => _problem = const FormatException('protocol mismatch'));
          _detach();
          return;
        }
        _acked = true;
        _ready = false;
        _send(
          _host.helloAck(
            theme: _themeOf(context),
            quality: widget.quality.wire,
            adaptiveResolution: false,
            statsIntervalMs: widget.captureStats
                ? street3dTelemetryIntervalMs
                : 0,
          ),
        );
        if (_paused) _send(_host.pause());
        _sendHome();
      case Street3DReady():
        if (!_ready) setState(() => _ready = true);
      case final Street3DStats stats:
        (widget.telemetry ?? Street3DTelemetryController.instance)
            .record(stats);
      case Street3DInteract():
        // R3/W5：离线内景只读。页面在 hello-ack.config.interactions=false 时
        // 已禁用互动；即使收到请求也绝不本地假装占用/移动，只提示离线只读。
        if (mounted) {
          setState(() => _offlineNotice = street3dReasonText('offline'));
        }
      case final Street3DPageError error:
        if (error.fatal) {
          setState(() => _problem = error);
          _detach();
        }
      default:
        break;
    }
  }

  String _themeOf(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark ? 'dark' : 'light';

  WorldRoomLayout? get _room {
    final rooms = _home?.layout.rooms;
    if (rooms == null || rooms.isEmpty) return null;
    return rooms[_roomIndex.clamp(0, rooms.length - 1)];
  }

  void _sendHome() {
    final home = _home;
    if (!_acked || home == null) return;
    _send(
      _host.home(
        selfId: widget.repository.selfId,
        layout: home.layout,
        residents: home.residents,
        localDefault: home.localDefault,
        roomId: _room?.roomId,
      ),
    );
  }

  void _selectRoom(int index) {
    final room = _home?.layout.rooms[index];
    if (room == null || index == _roomIndex) return;
    setState(() => _roomIndex = index);
    _send(_host.homeRoom(room.roomId));
  }

  void _exit() {
    final onExit = widget.onExit;
    if (onExit != null) {
      onExit();
    } else {
      Navigator.of(context).maybePop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final home = _home;
    final denied = _problem is OfflineHomeAccessDeniedException;
    final title = home?.localDefault == true ? home!.displayLabel : '我的家（离线）';
    final Widget body;
    if (denied) {
      body = const StatusPanel(
        key: Key('offline-home-denied'),
        icon: Icons.lock_outline,
        title: '离线时只能进入自己的家',
        detail: '其他用户的家仍需联网并由宿主校验拜访权限。',
        tone: StatusTone.offline,
        fill: true,
      );
    } else if (_problem != null) {
      body = StatusPanel(
        key: const Key('offline-home-problem'),
        icon: Icons.error_outline,
        title: '本机住宅没有打开',
        detail: '加密缓存或 3D 画面暂时不可用。',
        action: FilledButton(
          key: const Key('offline-home-retry'),
          onPressed: _load,
          child: const Text('重试'),
        ),
        fill: true,
      );
    } else if (_loading || home == null) {
      body = const Center(
        child: CircularProgressIndicator(key: Key('offline-home-loading')),
      );
    } else if (widget.surfaceBuilder == null) {
      body = const StatusPanel(
        icon: Icons.view_in_ar_outlined,
        title: '这个平台还不能显示 3D 住宅',
        detail: '请在已接入 three.js WebView 的 Android 端打开。',
        fill: true,
      );
    } else {
      body = Stack(
        key: const Key('offline-home-interior'),
        children: [
          Positioned.fill(child: widget.surfaceBuilder!(context, _attach)),
          if (!_ready)
            const Positioned(
              left: 0,
              right: 0,
              top: 0,
              child: LinearProgressIndicator(
                key: Key('offline-home-rendering'),
              ),
            ),
          Positioned(
            top: JySpace.sm,
            left: JySpace.sm,
            right: JySpace.sm,
            child: SafeArea(child: _OfflineBanner(home: home)),
          ),
          if (_offlineNotice != null)
            Positioned(
              left: JySpace.sm,
              right: JySpace.sm,
              bottom: 128,
              child: SafeArea(
                child: Material(
                  key: const Key('offline-home-notice'),
                  color: JyPalette.of(context).overlay.withValues(alpha: 0.96),
                  borderRadius: BorderRadius.circular(JyRadius.md),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: JySpace.lg,
                      vertical: JySpace.sm,
                    ),
                    child: Text(
                      _offlineNotice!,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                ),
              ),
            ),
          Positioned(
            left: JySpace.sm,
            right: JySpace.sm,
            bottom: JySpace.sm,
            child: SafeArea(
              child: _RoomControls(
                home: home,
                room: _room,
                roomIndex: _roomIndex,
                onSelect: _selectRoom,
              ),
            ),
          ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          key: const Key('offline-home-exit'),
          tooltip: '返回街区',
          icon: const Icon(Icons.arrow_back),
          onPressed: _exit,
        ),
        title: Text(title),
      ),
      body: body,
    );
  }
}

class _OfflineBanner extends StatelessWidget {
  const _OfflineBanner({required this.home});

  final OfflineHomeSnapshot home;

  @override
  Widget build(BuildContext context) {
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final lines = <String>[
      if (home.localDefault)
        '仅在本机内存生成，未写入加密缓存，也不会自动同步。'
      else ...[
        '离线：显示本机加密缓存，居民位置已冻结。',
        if (home.pendingSync) '你的别墅改动待联网同步。',
        if (home.syncNotice case final String notice) notice,
      ],
    ];
    return Material(
      color: palette.overlay.withValues(alpha: 0.94),
      borderRadius: BorderRadius.circular(JyRadius.md),
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: JySpace.lg,
          vertical: JySpace.sm,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              home.displayLabel,
              style: text.titleSmall?.copyWith(color: palette.text1),
            ),
            for (final line in lines)
              Text(line, style: text.bodySmall?.copyWith(color: palette.text2)),
            // R3/W5：离线内景只读——不提供物件互动，也不本地假装占用/搬动。
            Text(
              '离线只读：物件互动已停用，联网进入自己的家后可操作。',
              key: const Key('offline-home-readonly'),
              style: text.bodySmall?.copyWith(color: palette.text2),
            ),
          ],
        ),
      ),
    );
  }
}

class _RoomControls extends StatelessWidget {
  const _RoomControls({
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
    final palette = JyPalette.of(context);
    final text = Theme.of(context).textTheme;
    final current = room;
    return Material(
      color: palette.overlay.withValues(alpha: 0.96),
      borderRadius: BorderRadius.circular(JyRadius.md),
      child: Padding(
        padding: const EdgeInsets.all(JySpace.md),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '已进入室内 · ${current?.name ?? '空房间'}',
              key: const Key('offline-home-current-room'),
              style: text.titleSmall?.copyWith(color: palette.text1),
            ),
            if (home.residents.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: JySpace.xs),
                child: Wrap(
                  spacing: JySpace.sm,
                  children: [
                    for (final resident in home.residents)
                      if (resident.role == Street3DRole.ownAi)
                        Text(
                          resident.label ?? resident.record.residentId,
                          style: text.bodySmall?.copyWith(color: palette.text2),
                        ),
                  ],
                ),
              ),
            if (home.layout.rooms.isNotEmpty)
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < home.layout.rooms.length; i++) ...[
                      if (i > 0) const SizedBox(width: JySpace.sm),
                      ChoiceChip(
                        key: Key(
                          'offline-home-room-${home.layout.rooms[i].roomId}',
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
