import 'dart:math' as math;

import 'package:flutter/foundation.dart' show Listenable, defaultTargetPlatform;

import 'dart:async' show Completer, unawaited;

import 'package:material_ui/material_ui.dart';

import '../ui/jy_motion.dart';
import '../ui/jy_dock.dart';
import '../ui/jy_error_guard.dart';
import '../ui/jy_palette.dart';
import '../ui/jy_presence.dart';
import '../ui/jy_session_dismiss.dart';
import '../ui/jy_surfaces.dart';
import '../ui/jy_tokens.dart';
import '../net/host_connection.dart';
import '../net/moments_api.dart';
import '../net/notification_api.dart';
import 'notifications/notification_tap.dart';
import 'runtime.dart';
import 'android_private_ai_route.dart';
import 'shell_view_model.dart';
import 'voice_media.dart';
import '../features/onboarding/onboarding_screen.dart';
import '../features/splash/splash_video_screen.dart';
import '../features/plugins/plugin_controller.dart';
import '../features/plugins/plugin_slot_view.dart';
import '../features/official_agent/official_local_provider.dart';
import '../features/official_agent/official_session_sync.dart';
import '../features/official_agent/official_turn_writeback_coordinator.dart';
import '../features/official_agent/official_agent_host.dart';
import '../features/official_agent/official_web_entry.dart';
import '../features/chat/chat_pane.dart';
import '../features/ai_hub/ai_hub_screen.dart';
import '../features/favorites/favorites_screen.dart';
import '../features/space/space_screen.dart';
import '../features/my/my_screen.dart';
import '../features/profile/profile_avatar.dart';
import '../features/profile/profile_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/settings/companion_route.dart';
import '../features/world/offline_home.dart';
import '../features/world/street3d_android_surface.dart';
import '../features/world/street3d_quality.dart';
import '../features/world/street3d_screen.dart';
import '../features/world/street3d_source.dart';
import '../features/world/world_screen.dart';
import '../features/world/avatar_swap_gate.dart';
import '../features/world/live2d_avatar_card.dart';
import '../features/world/live2d_kept_models.dart';
import '../features/contacts/contacts_screen.dart';
import '../net/friends_api.dart';
import '../features/moments/moments_screen.dart';
import '../features/inbox/inbox_screen.dart';
import '../features/share/shared_text_panel.dart';
import 'app_theme.dart';

class WhaleChatApp extends StatefulWidget {
  const WhaleChatApp({
    super.key,
    required this.model,
    this.showSplashFilm = false,
    this.splashBuilder,
    this.officialAgent,
  });
  final ShellViewModel model;

  /// Test/evidence injection point for the R3/G2 「本机 Agent」 host. The app
  /// creates its own from [ClientRuntime] when this is null; an injected
  /// controller stays owned (and disposed) by the caller.
  final OfficialAgentController? officialAgent;

  /// The first-launch film is an app-entry feature: only the real entry point
  /// (main.dart) turns it on, so every test that pumps the shell with a real
  /// runtime keeps the start-up it asserts on.
  final bool showSplashFilm;

  /// Stands in for the first-launch film in tests; the app shows the real
  /// film when this is null.
  final Widget Function(VoidCallback onEnter)? splashBuilder;

  @override
  State<WhaleChatApp> createState() => _WhaleChatAppState();
}

class _WhaleChatAppState extends State<WhaleChatApp>
    with WidgetsBindingObserver {
  final _navigation = _NavigationIntentObserver();
  ShellViewModel get model => widget.model;

  /// False while a system dialog (the notification permission request, for
  /// example) or another app is in front. The film waits for the app to be
  /// resumed so that nothing covers it.
  bool _resumed = true;

  /// Set once the film has been shown; from then on it stays until the user
  /// taps, whatever happens to the lifecycle.
  bool _filmStarted = false;

  @override
  void initState() {
    super.initState();
    final state = WidgetsBinding.instance.lifecycleState;
    _resumed = state == null || state == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _resumed) return;
    setState(() => _resumed = resumed);
  }

  /// The start-up chain. The first-launch film plays once, after start-up has
  /// loaded the device-level "film played" flag (until then the wordmark
  /// start-up screen shows).
  Widget _home() {
    final film =
        widget.showSplashFilm &&
        !model.splashVideoSeen &&
        (_filmStarted || (model.ready && _resumed));
    if (film) {
      _filmStarted = true;
      return widget.splashBuilder?.call(model.markSplashVideoSeen) ??
          SplashVideoScreen(onEnter: model.markSplashVideoSeen);
    }
    if (!model.ready) return const ShellSplash();
    if (model.locked) return UnlockScreen(model: model);
    if (!model.onboarded && !(model.authenticated && model.chatEntered)) {
      return OnboardingScreen(
        model: model,
        initialStep: model.authenticated ? 1 : 0,
      );
    }
    return _ShellHome(
      model: model,
      navigation: _navigation,
      officialAgent: widget.officialAgent,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      return MaterialApp(
        title: '鲸言鲸语',
        navigatorObservers: [_navigation],
        debugShowCheckedModeBanner: false,
        theme: buildPresetAppTheme(
          Brightness.light,
          model.palettePreset,
          customAccent: model.customAccent,
        ),
        darkTheme: buildPresetAppTheme(
          Brightness.dark,
          model.palettePreset,
          customAccent: model.customAccent,
        ),
        themeMode: model.themeMode,
        // The default 200 ms cross-fade rebuilds every Theme-dependent widget on
        // each of its frames; on a mid-range phone that showed up as dropped
        // frames when switching the light/dark background. The palette switch is
        // instant instead, so the shell rebuilds once.
        themeAnimationDuration: Duration.zero,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(
              MediaQuery.textScalerOf(context).scale(1) * model.fontScale,
            ),
            disableAnimations:
                MediaQuery.maybeDisableAnimationsOf(context) == true ||
                model.reduceMotion,
          ),
          // Above the Navigator, so routes, dialogs and sheets also see it.
          child: JyMotionScope(reduce: model.reduceMotion, child: child!),
        ),
        home: _home(),
      );
    },
  );
}

// Observes route intent without altering any push, pop, or back behavior. A
// generation tracks transient dialogs/pages even if the source is current again.
/// Shown while the app starts: the app wordmark, Telegram style, with no soft
/// companion orb. The live region announces the start.
class ShellSplash extends StatelessWidget {
  /// Creates the start-up screen.
  const ShellSplash({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Semantics(
        label: '正在启动鲸言鲸语',
        liveRegion: true,
        child: ExcludeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('鲸言鲸语', style: Theme.of(context).textTheme.displaySmall),
              const SizedBox(height: JySpace.sm),
              Text(
                '正在启动',
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: JyPalette.of(context).text3),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _NavigationIntentObserver extends NavigatorObserver with ChangeNotifier {
  int generation = 0;
  // Lives above the lock screen. Unlocking must not replay a consumed tap.
  NotificationOpenRequest? handledNotification;
  bool get shortcutOnTop =>
      _routes.lastOrNull?.settings.name == '/shell/shortcut';
  final List<Route<dynamic>> _routes = [];

  /// True when a full-screen page route (profile, 3D street, private-AI page,
  /// onboarding…) sits above the shell's home route. M2: such a route really
  /// covers the chat surface. Dialogs, bottom sheets and popup menus opened from
  /// the chat are `PopupRoute`s and keep the chat surface visible for its own
  /// operations; they must not flip chat visibility off (that broke the pins /
  /// reactions sheets, whose view-current predicate reads the pane's visibility).
  bool get pageRouteCovering {
    for (var i = 1; i < _routes.length; i++) {
      if (_routes[i] is PageRoute<dynamic>) return true;
    }
    return false;
  }

  void advance() {
    // A throwing listener must not escape into the Navigator's locked history
    // update: that leaves the debug lock set and paints the whole app red on
    // the next build. Report the failure and keep the navigator usable.
    guardObserverCallback('navigation intent observer', () {
      generation++;
      notifyListeners();
    });
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.add(route);
    advance();
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    advance();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routes.remove(route);
    advance();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _routes.remove(oldRoute);
    if (newRoute != null) _routes.add(newRoute);
    advance();
  }

  @override
  void didStartUserGesture(
    Route<dynamic> route,
    Route<dynamic>? previousRoute,
  ) => advance();
}

class _ShellHome extends StatefulWidget {
  const _ShellHome({
    required this.model,
    required this.navigation,
    this.officialAgent,
  });
  final ShellViewModel model;
  final _NavigationIntentObserver navigation;
  final OfficialAgentController? officialAgent;
  @override
  State<_ShellHome> createState() => _ShellHomeState();
}

class _ShellHomeState extends State<_ShellHome> {
  int destination = 0;
  bool settings = false;
  bool mobileChat = false;
  int _chatOpenRevision = 0;
  int _avatarRevision = 0;
  bool _startupChecked = false;
  late final int _startupNavigation;

  /// Host of the R3/G2 「本机 Agent」 entry and the official web overlay. It
  /// exists only for the real client runtime; UI-only doubles keep the shell
  /// exactly as before with an honest "unsupported" settings row.
  OfficialAgentController? _officialAgent;

  /// Shared official-agent host (controller + material/session/writeback
  /// coordinators, settings policy and identity gate). Owned by this state
  /// only when it created the host; an injected controller is caller-owned.
  OfficialAgentHost? _officialAgentHost;

  /// G3a local material service that backs the real binding provider. Owned
  /// together with [_officialAgent] when the shell creates both.
  OfficialLocalAgentService? _officialLocalAgentService;

  /// G3b session mapping/generation coordinator: history preparation, durable
  /// mapping/source map, append/rebuild and the old-generation fence. Owned
  /// together with [_officialAgent] when the shell creates both.
  OfficialSessionCoordinator? _officialSessionCoordinator;

  /// G4b write-back coordinator: durable outbox/receipts, host delivery,
  /// reconciliation and the G3b mapping catch-up after a bound turn. Shares
  /// the mapping store with [_officialSessionCoordinator]; disposed with it.
  OfficialTurnWritebackCoordinator? _officialTurnWritebackCoordinator;

  /// Whether this state created (and therefore must dispose) [_officialAgent].
  /// An injected controller is owned by its caller.
  bool _ownsOfficialAgent = false;

  /// M2：被覆盖不算可见。个人页、3D 街区、私聊页等全屏路由盖在 shell 上时，
  /// 原来的 build 不会重跑，`_chatVisible` 会一直停留在 true；监听既有的
  /// 导航观察者，在路由压入/弹出时重建，让 build 按页面路由栈
  /// (`pageRouteCovering`) 重新判定聊天是否真的在屏幕上。
  @override
  void initState() {
    super.initState();
    _startupNavigation = widget.navigation.generation;
    widget.navigation.addListener(_onNavigationChanged);
    final ShellViewModel model = widget.model;
    OfficialAgentController? agent = widget.officialAgent;
    OfficialLocalAgentService? localService;
    OfficialSessionCoordinator? sessionCoordinator;
    OfficialTurnWritebackCoordinator? writebackCoordinator;
    if (agent == null &&
        model is ClientRuntime &&
        model.pluginControllerReady) {
      // R3/G7: share the exact same host construction as the standalone local
      // page. This includes local-only zero-history/zero-writeback plus the
      // settings allowlist and runtime identity gate for host-bound pages.
      final host = OfficialAgentHost.create(model);
      if (host != null) {
        _officialAgentHost = host;
        agent = host.controller;
        localService = host.localAgentService;
        sessionCoordinator = host.sessionCoordinator;
        writebackCoordinator = host.writebackCoordinator;
        _ownsOfficialAgent = true;
      }
    }
    if (agent != null) {
      _officialLocalAgentService = localService;
      _officialSessionCoordinator = sessionCoordinator;
      _officialTurnWritebackCoordinator = writebackCoordinator;
      _officialAgent = agent;
      agent.addListener(_onOfficialAgentChanged);
      final host = _officialAgentHost;
      if (host != null) {
        // Host initialization already initializes the local material service
        // and the controller (including the model-status snapshot).
        unawaited(host.initialize());
      } else {
        if (localService != null) unawaited(localService.initialize());
        unawaited(agent.initialize());
      }
    }
  }

  void _onOfficialAgentChanged() {
    if (mounted) setState(() {});
  }

  @override
  void didUpdateWidget(covariant _ShellHome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.navigation, widget.navigation)) {
      oldWidget.navigation.removeListener(_onNavigationChanged);
      widget.navigation.addListener(_onNavigationChanged);
    }
  }

  void _onNavigationChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.navigation.removeListener(_onNavigationChanged);
    _openingOwnAiAccount.dispose();
    final OfficialAgentController? agent = _officialAgent;
    _officialAgent = null;
    final OfficialLocalAgentService? localService = _officialLocalAgentService;
    _officialLocalAgentService = null;
    final OfficialSessionCoordinator? sessionCoordinator =
        _officialSessionCoordinator;
    _officialSessionCoordinator = null;
    final OfficialTurnWritebackCoordinator? writebackCoordinator =
        _officialTurnWritebackCoordinator;
    _officialTurnWritebackCoordinator = null;
    final OfficialAgentHost? host = _officialAgentHost;
    _officialAgentHost = null;
    if (agent != null) {
      agent.removeListener(_onOfficialAgentChanged);
      // A created host owns the controller and disposes it below; an injected
      // controller is caller-owned and never disposed here.
      if (_ownsOfficialAgent && host == null) agent.dispose();
    }
    if (host != null) {
      host.dispose();
    } else {
      writebackCoordinator?.dispose();
      sessionCoordinator?.dispose();
      if (localService != null) localService.dispose();
    }
    super.dispose();
  }

  // The shell has four durable entry points. Space and My are lightweight
  // overviews that open the existing feature pages as normal routes, so the
  // old AI/contact/moments/inbox capabilities remain reachable without making
  // the primary navigation compete with them.
  static const labels = ['聊天', '空间', '世界', '我的'];
  static const icons = [
    Icons.chat_bubble_outline,
    Icons.grid_view_outlined,
    Icons.public,
    Icons.person_outline,
  ];
  static const iconsSelected = [
    Icons.chat_bubble,
    Icons.grid_view,
    Icons.public,
    Icons.person,
  ];
  void select(String id) async {
    final model = widget.model;
    final account = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    await model.selectConversation(id);
    if (mounted &&
        identical(widget.model, model) &&
        model.connectedAccountId == account &&
        model.ownAiSessionContext == session &&
        model.selectedConversationId == id) {
      setState(() {
        mobileChat = true;
        _chatOpenRevision++;
      });
    }
  }

  final _openingOwnAiAccount = ValueNotifier<String?>(null);

  Future<void> openOwnAiChat(BuildContext source, String accountId) async {
    final route = ModalRoute.of(source);
    final navigation = widget.navigation;
    final intent = navigation.generation;
    final model = widget.model;
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    final epoch = model.ownAiDirectContext;
    final initial = model.ownAiDirectState(accountId);
    final id = initial.conversationId;
    if (_openingOwnAiAccount.value != null ||
        route == null ||
        !route.isCurrent ||
        owner == null ||
        session == null ||
        epoch == null ||
        initial.phase != ShellOwnAiDirectPhase.ready ||
        initial.enabled != true ||
        initial.profileId?.isNotEmpty != true ||
        initial.revision == null ||
        id == null ||
        id.isEmpty) {
      return;
    }

    bool current() {
      if (!mounted ||
          !source.mounted ||
          !route.isCurrent ||
          navigation.generation != intent ||
          !route.isActive ||
          !identical(widget.model, model) ||
          !model.authenticated ||
          model.locked ||
          model.connectedAccountId != owner ||
          model.ownAiSessionContext != session ||
          !identical(model.ownAiDirectContext, epoch) ||
          !model.ownAiAccounts.any(
            (ai) => ai.accountId == accountId && !ai.disabled,
          )) {
        return false;
      }
      final state = model.ownAiDirectState(accountId);
      return state.phase == ShellOwnAiDirectPhase.ready &&
          state.enabled == true &&
          state.profileId == initial.profileId &&
          state.revision == initial.revision &&
          state.conversationId == id;
    }

    if (!current() || !model.online) return;
    _openingOwnAiAccount.value = accountId;
    try {
      final result = await model.checkOwnAiChatEntry(accountId);
      if (!mounted || !current() || result == OwnAiChatEntry.cancelled) return;
      final notice = switch (result) {
        OwnAiChatEntry.busy => '正在更新会话，请稍后再试。',
        OwnAiChatEntry.unavailable => '暂时无法核对私聊，请检查连接或登录状态后再试。',
        OwnAiChatEntry.notVisible => '此私聊在当前会话列表中不可见。',
        OwnAiChatEntry.consentChanged => '宿主的私聊授权已变化，未打开会话。',
        OwnAiChatEntry.ready || OwnAiChatEntry.cancelled => null,
      };
      if (notice != null) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(notice)));
        return;
      }
      if (model.busy ||
          !model.online ||
          !model.conversations.any((c) => c.id == id && c.kind == 'direct')) {
        return;
      }
      await model.selectConversation(id);
      if (current() &&
          !model.busy &&
          model.online &&
          model.selectedConversationId == id) {
        if (!source.mounted) return;
        Navigator.of(source).pop();
        setState(() {
          _chatOpenRevision++;
          destination = 0;
          settings = false;
          mobileChat = true;
        });
      }
    } finally {
      if (mounted) _openingOwnAiAccount.value = null;
    }
  }

  /// Opens (or creates) the direct chat with a friend picked on the contacts
  /// tab, then reuses the same selection/navigation as the conversation list:
  /// select the conversation and switch to the chat destination. Returns the
  /// conversation id so the page can tell success from a stale attempt; the
  /// runtime's readable failures propagate to the page's own reporting.
  Future<String?> openFriendDirectChat(
    BuildContext source,
    String accountId,
  ) async {
    final route = ModalRoute.of(source);
    final intent = widget.navigation.generation;
    bool current() =>
        mounted &&
        source.mounted &&
        route?.isCurrent == true &&
        widget.navigation.generation == intent;
    if (!current()) return null;
    final model = widget.model;
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    if (!current() ||
        owner == null ||
        session == null ||
        !model.authenticated ||
        model.locked ||
        !model.online) {
      return null;
    }
    final id = await model.openDirectConversation(accountId);
    if (id == null) return null;
    // The conversation must still belong to the session that opened it before
    // the shell leaves the contacts tab.
    if (!current() ||
        !identical(widget.model, model) ||
        model.connectedAccountId != owner ||
        model.ownAiSessionContext != session ||
        !model.authenticated ||
        model.locked) {
      return null;
    }
    await model.selectConversation(id);
    if (current() &&
        identical(widget.model, model) &&
        model.connectedAccountId == owner &&
        model.ownAiSessionContext == session &&
        model.selectedConversationId == id) {
      if (!source.mounted) return null;
      Navigator.of(source).pop();
      setState(() {
        destination = 0;
        settings = false;
        mobileChat = true;
        _chatOpenRevision++;
      });
    }
    return id;
  }

  /// Opens the personal page (avatar, local name and signature) as a normal
  /// route above the shell, from the title-bar avatar or the settings card.
  void openProfile() {
    final model = widget.model;
    Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => ProfileScreen(model: model)),
    );
  }

  void openWorldSetup() {
    final model = widget.model;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (routeContext) => ListenableBuilder(
          listenable: model,
          builder: (_, _) {
            if (!model.ready) return const ShellSplash();
            if (model.locked) return UnlockScreen(model: model);
            if (!model.authenticated) {
              return OnboardingScreen(
                key: const ValueKey('route-login'),
                model: model,
              );
            }
            return OnboardingScreen(
              key: const ValueKey('route-world-setup'),
              model: model,
              initialStep: 1,
              onClose: () => Navigator.of(routeContext).pop(),
            );
          },
        ),
      ),
    );
  }

  /// The 3D street opens above the shell, so it follows the session itself:
  /// the unlock screen covers it while the app is locked, and another
  /// signed-in account or session gets a new street. A signed-in account now
  /// uses the account-scoped offline source, so cached villas still render
  /// while the host is unreachable; only a missing session keeps the honest
  /// "no host connection" problem.
  void openStreet3D() {
    final model = widget.model;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ListenableBuilder(
          listenable: model,
          builder: (_, _) {
            if (!model.ready) return const ShellSplash();
            if (model.locked) return UnlockScreen(model: model);
            final runtime = model is ClientRuntime ? model : null;
            final offlineWorld = runtime?.offlineWorld;
            final selfId = model.connectedAccountId;
            final connection = runtime?.connection;
            // Non-runtime test doubles keep the honest unconnected street; the
            // real client always reads through its offline source.
            final Street3DDataSource? source =
                offlineWorld != null && selfId != null && model.authenticated
                ? offlineWorld
                : null;
            return Street3DScreen(
              publicVrm: source == null ? null : runtime?.publicVrm,
              // 授权恢复的唯一外部依据：生产好友关系路由（GET /friends/{id}），
              // 不读取房间帧里的 publicVrm 是否存在来猜测授权。
              hostFriendState: connection == null
                  ? null
                  : (id) => FriendsApi(connection).state(id),
              // Session identity, not the transport object: an account or
              // session switch rebuilds the page, while reconnecting the same
              // session keeps the cached street visible.
              key: ValueKey((selfId, model.ownAiSessionContext, model.locked)),
              source: source,
              homeRepository:
                  source == null || runtime == null || selfId == null
                  ? null
                  : OfflineHomeRepository(
                      storage: runtime.storage,
                      selfId: selfId,
                      ownAis: model.ownAiAccounts,
                    ),
              surfaceBuilder: defaultTargetPlatform == TargetPlatform.android
                  ? Street3DAndroidSurface.build
                  : null,
              // W6: the same explicit tier and capture switch for both 3D
              // entries; changing the tier in Settings applies on the next
              // entry (a fresh page handshake, never a forged hello).
              quality: runtime?.street3dQuality ?? street3dDefaultQuality,
              captureStats: runtime?.street3dPerfCapture ?? false,
            );
          },
        ),
      ),
    );
  }

  /// Opens the Android local-direct chat for [ai]. This is the explicit offline
  /// mode path: it never writes owner-direct consent and never changes the
  /// canonical host conversation.
  void openLocalPrivateChat(ShellOwnedAi ai) {
    final model = widget.model;
    if (model is! ClientRuntime ||
        !mounted ||
        !model.authenticated ||
        model.locked ||
        !model.ownAiAccounts.any(
          (row) => row.accountId == ai.accountId && !row.disabled,
        )) {
      return;
    }
    final interaction = model.ownAiDirectContext;
    if (interaction == null) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AndroidPrivateAiRoute(
          runtime: model,
          ai: ai,
          interaction: interaction,
        ),
      ),
    );
  }

  /// The chat-page Live2D avatar card, only where the Live2D view is hosted.
  Widget? _chatAvatar({required bool active}) =>
      defaultTargetPlatform == TargetPlatform.android
      ? Live2DAvatarCard(
          openStore: openDeviceLive2DStore,
          supported: true,
          active: active,
          revision: _avatarRevision,
          vrmFallback: true,
          playback: _avatarPlaybackSource(),
          onOpenWorld: _openWorldDestination,
        )
      : null;

  /// Switches to the world entry from either the shell or an overview route.
  /// The latter must close its route first so that the selected shell page is
  /// visible immediately after the action.
  void _openWorldDestination() {
    if (widget.navigation.pageRouteCovering && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
    if (!mounted) return;
    setState(() {
      destination = 2;
      settings = false;
      mobileChat = false;
    });
  }

  /// FR-39: hand the card the runtime's existing read-only playback phase.
  ///
  /// The client chain exposes only phase (loading/playing); it has no per
  /// sentence boundary and no lip-sync amplitude, so the gate's
  /// `sentenceIndex`/`mouthOpenApprox` stay null — nothing is fabricated.
  AvatarPlaybackSource _avatarPlaybackSource() => AvatarPlaybackSource(
    stateOf: () {
      final playback =
          widget.model.assistantVoicePlayback ?? widget.model.voicePlayback;
      if (playback == null) return const AvatarPlaybackState.idle();
      return AvatarPlaybackState(
        playing: playback.phase == ShellVoicePhase.playing,
        loading: playback.phase == ShellVoicePhase.loading,
      );
    },
    changes: widget.model,
  );

  void _onAvatarEnabled() {
    if (!mounted) return;
    setState(() => _avatarRevision++);
  }

  /// The secondary AI route reuses the runtime's own-AI
  /// reads/writes, the Android private-chat route and the AI configuration
  /// editor. Its route is bound to the account that opened it.
  Widget aiHub() {
    return AiHubScreen(
      model: widget.model,
      onOpenOwnAiChat: openOwnAiChat,
      onOpenLocalPrivateChat: openLocalPrivateChat,
      checkingOwnAiAccount: _openingOwnAiAccount.value,
      avatarRevision: _avatarRevision,
      onOpenWorld: _openWorldDestination,
    );
  }

  Widget world() {
    final model = widget.model;
    final runtime = model is ClientRuntime ? model : null;
    final world = runtime?.offlineWorld;
    // Only the runtime's account-scoped cache can say what the owner's villa is;
    // a non-runtime test double keeps the old card-free page.
    final ownVilla = world?.cachedOwnVilla;
    final WorldVillaSummary? villa = world == null || ownVilla == null
        ? null
        : WorldVillaSummary(
            style: ownVilla.style,
            mainColor: ownVilla.mainColor,
            pendingSync: world.pendingVillaSync,
            cachedAt: world.cachedAt,
            failedNotice: world.failedNotice,
          );
    return WorldScreen(
      model: model,
      onOpenSetup: openWorldSetup,
      onOpenStreet: openStreet3D,
      onAvatarEnabled: _onAvatarEnabled,
      // The editor writes to the encrypted local cache first and only then
      // reaches the host; without a published session the card stays hidden.
      onSaveVilla: world == null || !model.authenticated || model.locked
          ? null
          : runtime!.saveOwnVilla,
      villa: villa,
    );
  }

  /// 动态 tab：FR-26/27 朋友圈信息流。已认证、未锁定且有会话身份时接入当前
  /// 账号的离线缓存/队列（联网时由它直读宿主）；只有未登录、锁定或没有账号
  /// 缓存实例时才保持诚实的未连接态，不伪造内容。
  ///
  /// 会话/账号变化后旧回执失效：sessionContext 用 owner + 会话代数 + 在线态，
  /// key 同一组身份（不含 transport 对象）。离线↔在线切换会重建页面，使重连
  /// 后立即从宿主的权威 feed 刷新，而不是把离线缓存当成最新状态继续展示。
  Widget moments() {
    final model = widget.model;
    if (model is! ClientRuntime) return const MomentsScreen();
    final repository = model.offlineMoments;
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    final online = model.online;
    if (repository == null ||
        !model.authenticated ||
        model.locked ||
        owner == null ||
        session == null) {
      return const MomentsScreen();
    }
    Object? sessionContext() {
      if (!mounted ||
          !identical(widget.model, model) ||
          !model.authenticated ||
          model.locked ||
          model.connectedAccountId != owner ||
          model.ownAiSessionContext != session ||
          model.online != online ||
          !identical(model.offlineMoments, repository)) {
        return null;
      }
      return (owner, session, online);
    }

    // The repository updates its offline flag, cache timestamp and pending
    // counts inside these calls; the shell rebuild afterwards reads that live
    // state for the banner and badges without issuing a network request.
    Future<MomentFeed> loadFeed({
      int? afterSeq,
      int limit = 20,
      String? topic,
    }) async {
      try {
        return await repository.loadFeed(
          afterSeq: afterSeq,
          limit: limit,
          topic: topic,
        );
      } finally {
        model.notifyOfflineCachesChanged();
      }
    }

    Future<Moment> publish({
      required String text,
      required MomentVisibility visibility,
      required List<String> topics,
    }) async {
      try {
        return await repository.create(
          text: text,
          visibility: visibility,
          topics: topics,
        );
      } finally {
        model.notifyOfflineCachesChanged();
      }
    }

    Future<void> deleteMoment(String momentId) async {
      try {
        await repository.deleteMoment(momentId);
      } finally {
        model.notifyOfflineCachesChanged();
      }
    }

    // The key is the session identity (plus the honest online state). An account
    // or session change must never reuse the previous account's loaded rows; a
    // reconnect deliberately reloads the authoritative feed.
    return MomentsScreen(
      key: ValueKey((owner, session, online, model.locked)),
      loadFeed: loadFeed,
      publish: publish,
      deleteMoment: deleteMoment,
      like: repository.like,
      unlike: repository.unlike,
      loadComments: repository.listComments,
      addComment: repository.addComment,
      deleteComment: repository.deleteComment,
      loadAttachment: repository.readAttachmentBytes,
      myAccountId: owner,
      offline: repository.offline,
      cachedAt: repository.cachedAt,
      isPending: repository.isPending,
      pendingCount: repository.pendingCount,
      failedCount: repository.failedCount,
      sessionContext: sessionContext,
      sessionChanges: model,
    );
  }

  /// Wire the existing Contacts reads and writes to the live connection.
  Widget contacts(BuildContext source) {
    final route = ModalRoute.of(source);
    final model = widget.model;
    if (model is! ClientRuntime) return const ContactsScreen();
    final connection = model.connection;
    if (connection == null) return const ContactsScreen();
    final api = FriendsApi(connection);
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    final navigation = widget.navigation;

    ({String accountId, Object session})? requestContext() {
      // Use the existing explicit-confirmation epoch so even a lock followed
      // by an unlock of the same account invalidates an older confirmation.
      final lockEpoch = model.ownAiDirectContext;
      if (!mounted ||
          !identical(widget.model, model) ||
          !source.mounted ||
          route?.isActive != true ||
          !model.authenticated ||
          model.locked ||
          owner == null ||
          model.connectedAccountId != owner ||
          session == null ||
          model.ownAiSessionContext != session ||
          lockEpoch == null ||
          !identical(model.connection, connection)) {
        return null;
      }
      return (
        accountId: owner,
        session: (model, connection, session, lockEpoch),
      );
    }

    return ContactsScreen(
      key: ValueKey((model, connection, owner, session)),
      loadFriends: api.list,
      acceptFriend: api.acceptFriend,
      denyFriend: api.denyFriend,
      requestFriend: requestContext() == null ? null : api.requestFriend,
      requestContext: requestContext,
      requestChanges: Listenable.merge([model, navigation]),
      navigationGeneration: () => navigation.generation,
      // The direct-chat open goes through the runtime itself (one transport,
      // generation-guarded); the page reports its readable failures.
      openDirectChat: model.authenticated && !model.locked && model.online
          ? (id) => openFriendDirectChat(source, id)
          : null,
    );
  }

  /// Host-backed notifications loader with the same semantics as [creative]:
  /// wire [NotificationApi.readNotifications] only when the runtime exposes a
  /// live connection; otherwise the inbox keeps its honest gap state.
  ///
  /// Pending friend-request rows additionally reuse the existing
  /// [FriendsApi.acceptFriend]/[FriendsApi.denyFriend] writes — the same
  /// transport the contacts tab uses, never a second one — and only while the
  /// runtime reports an authenticated, unlocked session. The epoch is the
  /// runtime-issued session/lock identity: it becomes null on lock or logout and
  /// changes on an account switch, so a pending confirmation or an in-flight
  /// result is discarded instead of being published as a stale success. The
  /// shell only wires these callbacks; tab layout and settings are untouched.
  Widget inbox() {
    final model = widget.model;
    final HostConnection? connection = model is ClientRuntime
        ? model.connection
        : null;
    if (connection == null) return const InboxScreen();
    final notifications = NotificationApi(connection);
    final friends = FriendsApi(connection);
    Object? actionContext() => model.authenticated && !model.locked
        ? '${model.connectedAccountId}|${model.ownAiSessionContext}'
        : null;
    return InboxScreen(
      key: ObjectKey(connection),
      loadNotifications: () => notifications.readNotifications(),
      acceptFriend: friends.acceptFriend,
      denyFriend: friends.denyFriend,
      actionContext: actionContext,
      actionChanges: model,
    );
  }

  // A secondary page belongs to the session that opened it, including any
  // confirmation dialog above the page. Rebuild the data binding on reconnect.
  void _openFeatureRoute(String title, WidgetBuilder buildPage) {
    final model = widget.model;
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    final authenticated = model.authenticated;
    bool active() =>
        mounted &&
        identical(model, widget.model) &&
        !model.locked &&
        model.authenticated == authenticated &&
        model.connectedAccountId == owner &&
        model.ownAiSessionContext == session;
    if (!active()) return;
    Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/shell/shortcut'),
        builder: (source) => JySessionDismiss(
          active: active,
          changes: model,
          child: ListenableBuilder(
            listenable: model,
            builder: (context, _) => !active()
                ? const SizedBox.shrink()
                : Scaffold(
                    appBar: AppBar(title: Text(title)),
                    body: SafeArea(child: buildPage(source)),
                  ),
          ),
        ),
      ),
    );
  }

  void _openAiHubRoute() => _openFeatureRoute(
    '我的伙伴',
    (_) => ValueListenableBuilder<String?>(
      valueListenable: _openingOwnAiAccount,
      builder: (context, checking, _) => aiHub(),
    ),
  );
  void _openContactsRoute() => _openFeatureRoute('联系人', contacts);
  void _openInboxRoute() => _openFeatureRoute('收件箱', (_) => inbox());

  void _openCompanionRoute([String? aiAccountId]) =>
      openCompanionHome(context, widget.model, aiAccountId: aiAccountId);

  /// Resolves the own-AI account represented by one direct chat. This repeats
  /// the chat pane's conservative resolution so the DSH entry is never opened
  /// for a stale conversation, a friend chat, or a disabled AI.
  String? _dshAiForConversation(String conversationId) {
    final model = widget.model;
    if (!model.authenticated || model.locked) return null;
    final conversation = model.conversations
        .where((row) => row.id == conversationId)
        .firstOrNull;
    if (conversation == null || conversation.kind != 'direct') return null;
    final peer = conversation.peer;
    if (peer != null && !peer.isAi) return null;
    var aiAccountId =
        peer?.accountId ?? model.stickyAiForConversation(conversationId);
    if (aiAccountId == null) {
      for (final ai in model.ownAiAccounts) {
        final state = model.ownAiDirectState(ai.accountId);
        if (!ai.disabled && state.conversationId == conversationId) {
          aiAccountId = ai.accountId;
          break;
        }
      }
    }
    if (aiAccountId == null || aiAccountId.isEmpty) return null;
    final ai = model.ownAiAccounts
        .where((row) => row.accountId == aiAccountId)
        .firstOrNull;
    if (ai?.disabled == true || (model.ownAiLoaded && ai == null)) return null;
    return aiAccountId;
  }

  /// Opens the real embedded DSH harness for the current direct chat. The
  /// future intentionally stays pending while the DSH page is visible so the
  /// chat's assistant state cannot fall back to the ordinary composer behind
  /// the overlay. It completes when the user returns to Jingyan or the
  /// authenticated session becomes invalid.
  Future<void> _openDshAssistant(
    BuildContext sourceContext,
    String conversationId,
    String aiAccountId,
  ) async {
    final model = widget.model;
    if (model is! ClientRuntime ||
        defaultTargetPlatform != TargetPlatform.android ||
        !model.authenticated ||
        model.locked ||
        model.selectedConversationId != conversationId ||
        _dshAiForConversation(conversationId) != aiAccountId) {
      throw StateError('当前聊天已变化，无法打开本机 DSH 助手');
    }
    final agent = _officialAgent;
    if (agent == null) throw StateError('本机 DSH 宿主尚未就绪');
    final host = _officialAgentHost;
    if (!agent.initialized) {
      if (host != null) {
        await host.initialize();
      } else {
        await agent.initialize();
      }
    }
    final owner = model.connectedAccountId;
    final session = model.ownAiSessionContext;
    bool current() =>
        mounted &&
        identical(model, widget.model) &&
        model.authenticated &&
        !model.locked &&
        model.connectedAccountId == owner &&
        model.ownAiSessionContext == session &&
        model.selectedConversationId == conversationId &&
        _dshAiForConversation(conversationId) == aiAccountId;
    if (!sourceContext.mounted || !current()) return;

    if (!agent.running) {
      await agent.requestEnable(sourceContext, openWhenReady: false);
    }
    if (!current() || !agent.running) {
      throw StateError(agent.errorMessage ?? '本机 DSH 引擎未进入运行状态');
    }
    await agent.enterOfficialUi();
    if (!current()) return;
    if (!agent.overlayPresent) {
      throw StateError(agent.errorMessage ?? '官方 DSH 界面未能打开');
    }

    final done = Completer<void>();
    void observe() {
      if (done.isCompleted) return;
      if (!current() || !agent.overlayVisible) done.complete();
    }

    agent.addListener(observe);
    observe();
    try {
      await done.future;
    } finally {
      agent.removeListener(observe);
    }
  }

  /// Secondary tools remain one tap away from the chat overview. They are
  /// deliberately kept out of the four-destination dock, while their real
  /// feature pages continue to use the existing guarded data wiring.
  Widget _chatQuickLinks() {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        JySpace.sm,
        JySpace.sm,
        JySpace.sm,
        JySpace.xs,
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _ChatQuickLink(
              key: const Key('chat-open-ai'),
              icon: Icons.smart_toy_outlined,
              label: 'AI',
              tooltip: '打开 AI 助手',
              onTap: _openAiHubRoute,
            ),
            _ChatQuickLink(
              key: const Key('chat-open-contacts'),
              icon: Icons.people_outline,
              label: '联系人',
              tooltip: '打开联系人',
              onTap: _openContactsRoute,
            ),
            _ChatQuickLink(
              key: const Key('chat-open-moments'),
              icon: Icons.photo_library_outlined,
              label: '动态',
              tooltip: '打开动态',
              onTap: () => setState(() {
                widget.navigation.advance();
                destination = 1;
                mobileChat = false;
              }),
            ),
            _ChatQuickLink(
              key: const Key('chat-open-inbox'),
              icon: Icons.inbox_outlined,
              label: '收件箱',
              tooltip: '打开收件箱',
              onTap: _openInboxRoute,
            ),
          ],
        ),
      ),
    );
  }

  void _openSettingsFromMy() {
    if (!mounted) return;
    setState(() {
      widget.navigation.advance();
      settings = true;
      mobileChat = false;
    });
  }

  Widget _spaceOverview() {
    final model = widget.model;
    final offline = model is ClientRuntime
        ? model.offlineMoments?.offline ?? !model.online
        : !model.online;
    return SpaceScreen(
      moments: moments(),
      offline: offline,
      onOpenCompanion: _openCompanionRoute,
      onOpenWorld: _openWorldDestination,
    );
  }

  Widget _myOverview() => MyScreen(
    model: widget.model,
    onOpenProfile: openProfile,
    onOpenAiHub: _openAiHubRoute,
    onOpenSettings: _openSettingsFromMy,
    onOpenAppearance: () =>
        SettingsScreen.openAppearance(context, widget.model),
    onOpenNotifications: () =>
        SettingsScreen.openNotifications(context, widget.model),
    onOpenPrivacy: () => SettingsScreen.openPrivacy(context, widget.model),
    onOpenWorld: _openWorldDestination,
    onOpenCompanion: _openCompanionRoute,
    onOpenContacts: _openContactsRoute,
    onOpenInbox: _openInboxRoute,
    onOpenFavorites: FavoritesScreen.canOpen(widget.model)
        ? () => FavoritesScreen.open(context, widget.model)
        : null,
  );

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final wide = constraints.maxWidth >= 720;
      final model = widget.model;
      // R3/N1: a consumed notification tap navigates exactly like `select()`:
      // the tapped conversation opens and the chat surface becomes visible, so
      // real reading (and therefore the notification clear) can happen. Each
      // published revision is consumed once.
      if (!_startupChecked && model.conversationsLoaded) {
        _startupChecked = true;
        final id = model.takeStartupConversation();
        final owner = model.connectedAccountId;
        final session = model.ownAiSessionContext;
        if (id != null) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted ||
                !identical(model, widget.model) ||
                widget.navigation.generation != _startupNavigation ||
                !model.authenticated ||
                model.locked ||
                model.connectedAccountId != owner ||
                model.ownAiSessionContext != session ||
                model.selectedConversationId != null ||
                model.notificationOpenRequest != null ||
                model.incomingSharedText != null ||
                model.incomingShareNotice != null ||
                !model.conversations.any((row) => row.id == id)) {
              return;
            }
            select(id);
          });
        }
      }
      if (mobileChat &&
          model.conversationsLoaded &&
          model.selectedConversationId == null) {
        mobileChat = false;
      }
      final openRequest = model.notificationOpenRequest;
      if (openRequest != null &&
          !identical(openRequest, widget.navigation.handledNotification)) {
        widget.navigation.handledNotification = openRequest;
        final session = model.ownAiSessionContext;
        final account = model.connectedAccountId;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted ||
              !identical(model, widget.model) ||
              model.locked ||
              !model.authenticated ||
              account != model.connectedAccountId ||
              session != model.ownAiSessionContext ||
              model.notificationOpenRequest?.revision != openRequest.revision ||
              model.selectedConversationId != openRequest.conversationId) {
            return;
          }
          if (widget.navigation.shortcutOnTop) Navigator.of(context).pop();
          setState(() {
            destination = 0;
            settings = false;
            mobileChat = true;
            _chatOpenRevision++;
          });
        });
      }
      final plugins = model is ClientRuntime && model.pluginControllerReady
          ? model.pluginController
          : null;
      final showChat = destination == 0 && mobileChat && !settings;
      final chatActive = destination == 0 && !settings;
      // M2：被全屏页面路由（个人页、3D 街区、私聊页等）覆盖时，聊天虽然仍在
      // widget 树里，但用户看不到它；可见性排除这种情况。聊天自己弹出的
      // 对话框/菜单是 PopupRoute，不算覆盖，否则面板内操作会因可见性翻转而失效。
      final routeCovered = widget.navigation.pageRouteCovering;
      final chatVisible = chatActive && (wide || mobileChat) && !routeCovered;
      // Only the visible conversation gets the low-latency read; a covered or
      // list-only chat keeps the periodic full refresh.
      model.setChatVisible(chatVisible);
      final chatRoot = wide
          // Wide (v3 2.2): open columns. The conversation list and the chat sit
          // directly on the canvas with a 12dp gap between them; no card wraps
          // either column. Their keys stay on the container the tests measure.
          ? Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(
                0,
                JySpace.lg,
                JySpace.pageWide,
                JySpace.lg,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: 320,
                    child: KeyedSubtree(
                      key: const Key('shell-list-board'),
                      child: Column(
                        children: [
                          _chatQuickLinks(),
                          Expanded(
                            child: ConversationList(
                              model: model,
                              onSelected: select,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: JySpace.md),
                  Expanded(
                    child: KeyedSubtree(
                      key: const Key('shell-chat-board'),
                      child: ChatPane(
                        model: model,
                        plugins: plugins,
                        openRevision: _chatOpenRevision,
                        avatar: _chatAvatar(active: chatVisible),
                        onOpenCompanion: _openCompanionRoute,
                        onOpenDshAssistant: _openDshAssistant,
                        visible: chatVisible,
                      ),
                    ),
                  ),
                ],
              ),
            )
          : Stack(
              fit: StackFit.expand,
              children: [
                Offstage(
                  offstage: mobileChat,
                  child: Column(
                    children: [
                      _chatQuickLinks(),
                      Expanded(
                        child: ConversationList(
                          model: model,
                          onSelected: select,
                        ),
                      ),
                    ],
                  ),
                ),
                Offstage(
                  offstage: !mobileChat,
                  child: ChatPane(
                    model: model,
                    plugins: plugins,
                    openRevision: _chatOpenRevision,
                    avatar: _chatAvatar(active: chatVisible),
                    onOpenCompanion: _openCompanionRoute,
                    onOpenDshAssistant: _openDshAssistant,
                    visible: chatVisible,
                    // 通话与语音房入口仅接入 Android 原生运行时。
                    onOpenVoiceCall:
                        model is ClientRuntime &&
                            defaultTargetPlatform == TargetPlatform.android
                        ? (context, conversationId) =>
                              openVoiceCallForConversation(
                                context,
                                model,
                                conversationId,
                              )
                        : null,
                    onOpenVoiceRoom:
                        model is ClientRuntime &&
                            defaultTargetPlatform == TargetPlatform.android
                        ? (context, conversationId) =>
                              openVoiceRoomForConversation(
                                context,
                                model,
                                conversationId,
                              )
                        : null,
                    onBack: () {
                      // The shell back is not a route pop, so retire the old
                      // chat callbacks before the next frame builds the list.
                      widget.navigation.advance();
                      unawaited(model.forgetStartupConversation());
                      setState(() => mobileChat = false);
                    },
                  ),
                ),
              ],
            );
      final otherContent = settings
          ? SettingsScreen(
              model: model,
              plugins: plugins,
              officialAgent: _officialAgent,
              street3dQuality: model is ClientRuntime
                  ? model.street3dQuality
                  : street3dDefaultQuality,
              onStreet3DQualityChanged: model is ClientRuntime
                  ? model.setStreet3DQuality
                  : null,
              onBack: () => setState(() {
                widget.navigation.advance();
                settings = false;
              }),
              onOpenProfile: openProfile,
            )
          : destination == 1
          ? _spaceOverview()
          : destination == 2
          ? world()
          : destination == 3
          ? _myOverview()
          : null;
      final content = Stack(
        fit: StackFit.expand,
        children: [
          Offstage(offstage: !chatActive, child: chatRoot),
          if (!chatActive && otherContent != null) otherContent,
          if (plugins != null)
            Positioned(
              // 插件浮层贴页边距：窄屏 16、宽屏 24，与 v3 页边距一致。
              left: wide ? null : JySpace.pageNarrow,
              right: wide ? JySpace.pageWide : JySpace.pageNarrow,
              bottom: JySpace.lg,
              width: wide ? 360 : null,
              child: PluginSlotView(controller: plugins, slot: 'shell.overlay'),
            ),
        ],
      );
      // System back steps out of the shell's own levels before leaving the
      // app: settings, then an open narrow-screen chat, then a non-home tab.
      // While the official web overlay is on screen, system back is handed to
      // its controller first (IME, in-page modal, then return to 鲸言); the
      // shell's own back never runs on that press.
      final backToChat = showChat && !wide;
      final OfficialAgentController? officialAgent = _officialAgent;
      final bool officialOverlayVisible =
          officialAgent != null && officialAgent.overlayVisible;
      final bool canLeave =
          !officialOverlayVisible &&
          !settings &&
          !backToChat &&
          destination == 0;
      final Widget shell = PopScope(
        canPop: canLeave,
        onPopInvokedWithResult: (didPop, result) {
          if (didPop || !mounted) return;
          final OfficialAgentController? agent = _officialAgent;
          if (agent != null && agent.overlayVisible) {
            unawaited(agent.controller.handleSystemBack());
            return;
          }
          setState(() {
            widget.navigation.advance();
            if (settings) {
              settings = false;
            } else if (backToChat) {
              unawaited(model.forgetStartupConversation());
              mobileChat = false;
            } else {
              destination = 0;
            }
          });
        },
        child: Scaffold(
          // In compact layouts the chat, space and world pages own their
          // single header. The overview retains profile and settings shortcuts.
          appBar:
              !wide &&
                  !settings &&
                  (showChat || destination == 1 || destination == 2)
              ? null
              : _shellAppBar(
                  context,
                  wide: wide,
                  collapsed: !wide && (showChat || settings),
                ),
          body: SafeArea(
            child: Column(
              children: [
                // v3 2.5：忙碌进度线贴在头部下沿；整行宽 3dp，头部高度不变。
                if (model.busy)
                  const JyBusyIndicator(label: '正在处理', linear: true),
                // v3 4.2：错误靠近发生位置，内缩在头部下方；文案与关闭不变。
                if (model.error != null)
                  Padding(
                    padding: EdgeInsetsDirectional.fromSTEB(
                      wide ? JySpace.pageWide : JySpace.pageNarrow,
                      JySpace.sm,
                      wide ? JySpace.pageWide : JySpace.pageNarrow,
                      0,
                    ),
                    child: JyBanner(
                      message: model.error!,
                      onClose: model.clearError,
                    ),
                  ),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (wide) _shellNavRail(context, plugins),
                      if (wide) const SizedBox(width: JySpace.md),
                      Expanded(
                        child: Column(
                          children: [
                            if (model.authenticated && !model.locked)
                              SharedTextPanel(
                                model: model,
                                navigationGeneration: () =>
                                    widget.navigation.generation,
                                navigationChanges: widget.navigation,
                                onApplied: () async {
                                  if (!mounted ||
                                      !model.authenticated ||
                                      model.locked) {
                                    return;
                                  }
                                  setState(() {
                                    destination = 0;
                                    settings = false;
                                    if (!wide) mobileChat = true;
                                    _chatOpenRevision++;
                                  });
                                },
                              ),
                            Expanded(child: content),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          bottomNavigationBar: wide || showChat || settings
              ? null
              : JyDock(
                  selectedIndex: destination,
                  onSelected: (value) => setState(() {
                    widget.navigation.advance();
                    destination = value;
                    mobileChat = false;
                  }),
                  items: [
                    for (var i = 0; i < labels.length; i++)
                      JyDockItem(
                        icon: icons[i],
                        selectedIcon: iconsSelected[i],
                        label: labels[i],
                      ),
                  ],
                ),
        ),
      );
      final Widget? officialOverlay = officialAgent?.buildOverlay(context);
      if (officialOverlay == null) return shell;
      // The official page overlay is the top layer of the shell root stack,
      // not a route: returning to 鲸言 keeps it offstage in place (WebView and
      // draft survive), re-entering shows it again, closing removes it.
      return Stack(
        fit: StackFit.expand,
        children: <Widget>[
          shell,
          Positioned.fill(child: officialOverlay),
        ],
      );
    },
  );

  /// v3 外壳头部（批次 2 §2.1）。
  ///
  /// 页面标题用 page-title（headlineSmall，28/36），右侧是连接状态（点 + 在线/
  /// 离线文字）、个人资料与设置。窄屏打开会话或设置时 [collapsed] 为真：标题和
  /// 外壳连接状态由会话/设置自己的头部承担，这里只保留两个 48dp 入口，头部
  /// 高度收窄。标题与状态在超大字号下按 Material 处理大号文字的方式封顶，
  /// 保证 200% 字号下标题不被裁切，也不挤掉右侧入口。
  AppBar _shellAppBar(
    BuildContext context, {
    required bool wide,
    required bool collapsed,
  }) {
    final model = widget.model;
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    // 28/36 的页面标题放不进 56 的默认头高；按标题行高加 24 留白增高，
    // 字号变大时头部一起变高，而不是裁切标题。
    final double titleScale = math.min(
      MediaQuery.textScalerOf(context).scale(1),
      1.3,
    );
    final double toolbarHeight = collapsed
        ? JySpace.x5 + JySpace.sm
        : math.max(64, 36 * titleScale + JySpace.xxl);
    return AppBar(
      automaticallyImplyLeading: false,
      toolbarHeight: toolbarHeight,
      titleSpacing: wide ? JySpace.pageWide : JySpace.pageNarrow,
      title: collapsed
          ? null
          : Semantics(
              header: true,
              child: MediaQuery.withClampedTextScaling(
                maxScaleFactor: 1.3,
                child: Text(
                  settings ? '鲸言鲸语' : labels[destination],
                  maxLines: 1,
                  softWrap: false,
                  style: text.headlineSmall,
                ),
              ),
            ),
      actions: [
        if (!collapsed)
          Padding(
            padding: const EdgeInsetsDirectional.only(end: JySpace.md),
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  JyStatusDot(online: model.online),
                  const SizedBox(width: JySpace.sm),
                  MediaQuery.withClampedTextScaling(
                    maxScaleFactor: 1.5,
                    child: Text(
                      model.online ? '在线' : '离线',
                      style: text.labelLarge?.copyWith(color: palette.text2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        IconButton(
          key: const Key('shell-open-profile'),
          tooltip: '个人资料',
          onPressed: openProfile,
          icon: ProfileAvatar(
            styleId: model.profileAvatarStyle,
            label: model.profileDisplayName.isEmpty
                ? (model.connectedAccountId ?? '我')
                : model.profileDisplayName,
            size: 28,
          ),
        ),
        IconButton(
          tooltip: '设置',
          onPressed: () => setState(() {
            // Shell-level navigation must notify like a route change so the
            // chat pane retires its callbacks in the same frame.
            widget.navigation.advance();
            settings = !settings;
          }),
          icon: const Icon(Icons.settings_outlined),
        ),
        SizedBox(width: wide ? JySpace.md : JySpace.xs),
      ],
    );
  }

  /// 宽屏导航列（批次 2 §2.2）：开放版面，不再包 JySlab。
  ///
  /// 选中项用 signalSoft 胶囊、图标 24、标签常显；列宽随字号增长，让三个汉字
  /// 的标签单行放下而不是裁切。插件侧栏入口仍贴在列的底部。
  Widget _shellNavRail(BuildContext context, PluginController? plugins) {
    final model = widget.model;
    final JyPalette palette = JyPalette.of(context);
    final TextTheme text = Theme.of(context).textTheme;
    // 标签是 13sp 的 caption 级；三个汉字约 39sp，加上字距与两侧各 8dp
    // 内边距，列宽随字号增长，标签保持单行而不是换行或裁切。
    final double minWidth = math.max(
      80,
      16 + 42 * MediaQuery.textScalerOf(context).scale(1),
    );
    return Padding(
      padding: const EdgeInsetsDirectional.only(
        start: JySpace.pageWide,
        top: JySpace.lg,
        bottom: JySpace.lg,
      ),
      child: KeyedSubtree(
        key: const Key('shell-nav-board'),
        child: ListenableBuilder(
          listenable: Listenable.merge([model, ?plugins]),
          builder: (context, _) {
            final showPluginEntries =
                plugins != null &&
                plugins.slots
                    .contributionsFor('shell.sidebar.entry')
                    .isNotEmpty;
            return Stack(
              children: [
                Padding(
                  padding: EdgeInsets.only(bottom: showPluginEntries ? 160 : 0),
                  child: NavigationRailTheme(
                    data: NavigationRailThemeData(
                      backgroundColor: Colors.transparent,
                      indicatorColor: palette.signalSoft,
                      selectedIconTheme: IconThemeData(
                        size: 24,
                        color: palette.onSignalSoft,
                      ),
                      unselectedIconTheme: IconThemeData(
                        size: 24,
                        color: palette.text2,
                      ),
                      selectedLabelTextStyle: text.labelMedium?.copyWith(
                        color: palette.onSignalSoft,
                        fontWeight: FontWeight.w600,
                      ),
                      unselectedLabelTextStyle: text.labelMedium?.copyWith(
                        color: palette.text2,
                      ),
                      minWidth: minWidth,
                    ),
                    child: NavigationRail(
                      labelType: NavigationRailLabelType.all,
                      selectedIndex: destination,
                      onDestinationSelected: (value) => setState(() {
                        widget.navigation.advance();
                        destination = value;
                        settings = false;
                      }),
                      destinations: [
                        for (var i = 0; i < labels.length; i++)
                          NavigationRailDestination(
                            icon: Icon(icons[i]),
                            selectedIcon: Icon(iconsSelected[i]),
                            label: Text(labels[i]),
                          ),
                      ],
                    ),
                  ),
                ),
                if (showPluginEntries)
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    height: 160,
                    child: SingleChildScrollView(
                      child: PluginSlotView(
                        controller: plugins,
                        slot: 'shell.sidebar.entry',
                      ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _ChatQuickLink extends StatelessWidget {
  const _ChatQuickLink({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final JyPalette palette = JyPalette.of(context);
    return Padding(
      padding: const EdgeInsetsDirectional.only(end: JySpace.xs),
      child: Semantics(
        button: true,
        label: '$label，$tooltip',
        child: TextButton.icon(
          onPressed: onTap,
          icon: Icon(icon, size: 18, color: palette.signal),
          label: Text(label),
          style: TextButton.styleFrom(
            minimumSize: const Size(48, JySpace.x5),
            padding: const EdgeInsets.symmetric(horizontal: JySpace.sm),
          ),
        ),
      ),
    );
  }
}
