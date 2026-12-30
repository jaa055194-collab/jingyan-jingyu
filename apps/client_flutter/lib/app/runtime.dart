import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MissingPluginException, PlatformException;
import 'package:material_ui/material_ui.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../attachments/attachment_content.dart';
import '../attachments/content_downloader.dart';
import '../attachments/pending_attachments.dart';
import '../data/file_persistence.dart';
import '../data/account_snapshots.dart';
import '../data/android_private_ai_vault.dart';
import '../data/offline_sticky_repository.dart';
import '../data/plugin_market_repository.dart';
import '../data/plugin_state_store.dart';
import '../data/plugin_trust_store.dart';
import '../data/vault_blob_store.dart';
import '../features/chat/peer_identity.dart';
import '../features/diagnostics/runtime_diagnostics.dart';
import '../features/moments/moments_offline.dart';
import '../features/official_agent/official_agent_lifecycle.dart';
import '../features/official_agent/official_local_material.dart';
import '../features/official_agent/official_local_provider.dart';
import '../features/official_agent/official_migration_restore.dart'
    show
        ClientPersistenceOfficialUnresolvedOperationPersistence,
        OfficialUnresolvedOperationStore;
import '../features/official_agent/official_runtime_client.dart';
import '../features/official_agent/official_runtime_mode.dart';
import '../features/official_agent/official_runtime_models.dart';
import '../features/official_agent/official_session_mapping.dart';
import '../features/official_agent/official_task_recovery.dart';
import '../features/official_agent/official_task_recovery_bridge.dart';
import '../features/official_agent/official_turn_writeback_store.dart';
import '../features/onboarding/room_presets.dart';
import '../features/plugins/plugin_activation_host.dart';
import '../features/plugins/plugin_controller.dart';
import '../features/plugins/plugin_runtime_controller.dart';
import '../features/profile/profile_preferences.dart';
import '../features/world/home_sync.dart';
import '../features/world/own_villa_layout.dart';
import '../features/world/street3d_quality.dart';
import '../features/world/world_offline.dart';
import '../features/world/world_sync.dart';
import '../net/account_auth.dart';
import '../net/android_private_model_api.dart';
import '../net/attachment_api.dart';
import '../net/attachment_send_flow.dart';
import '../net/attachment_upload_api.dart';
import '../net/chat_pins_api.dart';
import '../net/content_download_api.dart';
import '../net/favorites_api.dart';
import '../net/flash_photo_api.dart';
import '../net/friends_api.dart';
import '../features/world/public_vrm_api.dart';
import '../features/world/public_vrm_service.dart';
import '../net/host_connection.dart';
import '../net/image_generation_api.dart';
import '../net/group_api.dart';
import '../net/message_operations_api.dart';
import '../net/message_reactions_api.dart';
import '../net/moments_api.dart';
import '../net/mood_api.dart';
import '../net/own_ai_api.dart';
import '../net/owner_ai_direct_api.dart';
import '../net/owner_ai_readiness_api.dart';
import '../net/persona_v2_api.dart';
import '../net/push_api.dart';
import '../net/scheduled_messages_scope.dart';
import '../net/sticky_api.dart';
import '../net/voice_api.dart';
import '../net/voice_message_api.dart';
import '../net/world_api.dart';
import '../platform/native_platform.dart';
import '../ui/jy_palette.dart';
import 'android_private_ai_chat_port.dart';
import 'conversation_mapping.dart';
import 'message_notifications.dart';
import 'notifications/delivery_timeline.dart';
import 'notifications/notification_tap.dart';
import 'notifications/push_channel.dart';
import 'shell_view_model.dart';

/// R3/M4：消息定位三态（搜索命中与通知点击共用同一套定位 / 已读上界机制）。
///
/// - [locating]：定位请求已发布但目标尚未真正显示。自动已读推进暂停，已读上界
///   既不释放也不推进（定位期间到达的新消息不计入已读）。
/// - [shown]：目标已在聊天中真正显示。本机已读只提交到目标 seq；之后到达的
///   新消息不会越过该上界，直到聊天真正回到最新边。
/// - [unavailable]：补拉历史后仍找不到目标，或目标已撤回 / 删除。保留原阅读
///   位置：不推进、不释放，也不回最新边清未读；聊天真正回到最新边、切换会话
///   或发起下一次定位时才结束。
enum MessageLocatePhase { idle, locating, shown, unavailable }

/// 一次定位请求（搜索或通知）的会话、目标、修订与当前阶段。
///
/// [revision] 与发布的 [NotificationOpenRequest.revision] 相同：聊天面板回报
/// 「目标已显示 / 无法显示」时必须带回它，迟到的旧定位结果会被忽略。
class _LocateSession {
  _LocateSession({
    required this.conversationId,
    required this.messageId,
    required this.seq,
    required this.revision,
  });

  final String conversationId;
  final String messageId;
  final int seq;
  final int revision;
  MessageLocatePhase phase = MessageLocatePhase.locating;
}

class ClientRuntime extends ShellViewModel with WidgetsBindingObserver {
  ClientRuntime({VaultRecordStore? localVault})
    : _localVault =
          localVault ??
          (Platform.isAndroid
              ? const AndroidPrivateAiVaultRecordStore()
              : null);

  @override
  void setChatVisible(bool visible) {
    if (_chatVisible == visible) return;
    _chatVisible = visible;
    // M2：已读只在实际可见时推进。聊天从被覆盖/隐藏变为可见时，用户此刻
    // 才真的看到已缓存的消息；在该转换上推进本机已读并合并回执，而不是在
    // 选中或后台接收时推进。
    if (visible) unawaited(_advanceVisibleRead(_selected));
  }

  final native = NativePlatform();
  final authenticator = AccountAuthenticator();
  RuntimeDiagnostics? _diagnostics;
  RuntimeDiagnostics? get diagnostics => _diagnostics;

  /// Installed only by the Android application entry point. No extra network
  /// or platform calls for headless runtimes.
  RuntimeDiagnostics? enableDiagnostics() {
    final vault = _localVault;
    if (vault == null || _disposed) return null;
    if (_diagnostics != null) return _diagnostics;
    final logs = RuntimeDiagnostics(
      store: vault,
      appVersion: native.appVersion,
      session: () {
        final owner = connectedAccountId;
        final transport = connection;
        if (!_ready ||
            _disposed ||
            _switching ||
            locked ||
            owner == null ||
            transport == null) {
          return null;
        }
        return (account: owner, connection: transport, online: _offlineOnline);
      },
    );
    _diagnostics = logs;
    addListener(logs.sessionChanged);
    unawaited(logs.initialize());
    return logs;
  }

  late Directory _dataRoot;
  PublicVrmService? _publicVrm;
  HostConnection? _vrmConnection;

  PublicVrmService? get publicVrm {
    final owner = connectedAccountId;
    final session = connection;
    if (owner == null || session == null) return null;
    if (_vrmConnection != session || _publicVrm?.accountId != owner) {
      _vrmConnection = session;
      _publicVrm = PublicVrmService(
        accountId: owner,
        api: WorldPublicVrmApi(WorldApi(session)),
        cacheDir: Directory('${_dataRoot.path}/public-vrm/${_peerKey(owner)}'),
      );
    }
    return _publicVrm;
  }

  bool _dataRootReady = false;

  /// Android stores device-local account/guest/settings state in the existing
  /// Keystore-backed vault. The Flutter test harness uses the file adapter.
  final VaultRecordStore? _localVault;
  late ClientPersistence _settingsStorage;
  Future<void>? _refreshWork;
  // A completed refresh also supersedes visibility seen by an earlier shortcut.
  int _refreshGeneration = 0;
  int _historySyncEpoch = 0;
  int _attachmentSelectionRevision = 0;
  _AttachmentDraft? _attachmentDraft;
  Future<bool>? _renewWork;
  Future<void> _secureTail = Future<void>.value();
  ClientCredentials? _credentials;
  ({int generation, ClientCredentials source, ClientCredentials rotated})?
  _pendingRenewal;
  int _generation = 0;
  bool _disposed = false;
  bool _switching = false;
  bool _earlyLockRequested = false;
  bool _earlyLogoutRequested = false;
  bool _initialSessionRestore = true;
  ShellIncomingShare? _sharedText;
  String? _shareNotice;
  Object _shareEpoch = Object();
  _ShareInteractionContext? _shareContext;
  late ClientPersistence storage;

  /// The plain file adapter, when this device is not using the Android vault.
  /// Test helpers use the path for isolation checks; production code does not
  /// depend on a file being present behind [storage].
  FilePersistence? get storageFile =>
      storage is FilePersistence ? storage as FilePersistence : null;
  late ClientShellController shell;
  late AppLockController appLock;
  late ConversationConsentController consent;
  PluginHost? plugins;
  PluginController? _pluginController;
  HostConnection? connection;
  OfflineMomentsRepository? _offlineMoments;
  OfflineWorldDataSource? _offlineWorld;

  /// v2.1 §5.6 world 推送收敛控制器：事件流分发喂入，3D 页订阅消费。
  final WorldSyncController worldSync = WorldSyncController();

  /// R3/W3 室内首页（home:true）推送收敛控制器：与街区推送分离，避免室内帧
  /// 覆盖同空间的街区快照。账号切换/登出/锁定时清空（见 _dropOfflineCaches）。
  final HomeSyncController homeSync = HomeSyncController();
  final Map<String, OfflineStickyRepository> _offlineSticky = {};
  // Host-authoritative member pair for each direct conversation. This is the
  // proof used by the sticky chat banner: both the signed-in owner and one of
  // the owner's enabled AI accounts must be present in the same canonical
  // direct conversation. Names and titles are never accepted as proof.
  Map<String, Set<String>> _directConversationAccounts = const {};
  Timer? reconnect;

  /// Default names this device last read for direct-chat peers, keyed by
  /// account id: a friend's host display name, or an own AI's persona card
  /// name. Only own-AI names are ever persisted; a friend's name lives in
  /// memory for this session and is read again online.
  Map<String, String> _peerNames = const {};

  /// This device's private remarks, keyed by an opaque [peerKey] hash rather
  /// than by the peer's account id: the encrypted account snapshot must never
  /// carry another account's identity.
  Map<String, String> _peerRemarks = const {};

  /// The opaque peer key of each direct chat, restored from the cached
  /// conversation list so an offline relaunch can still show its remark.
  Map<String, String> _peerKeysByConversation = const {};

  /// When the peer names were last read from the host, and whether the next
  /// refresh must read them again regardless of the interval.
  DateTime? _peerNamesReadAt;
  bool _peerNamesForceRefresh = false;

  /// How long a read name stays current before the periodic refresh reads it
  /// again. An explicit 「刷新会话」 always reads immediately.
  static const Duration _peerNamesInterval = Duration(minutes: 2);

  /// Foreground low-latency read of the open conversation, plus its in-flight
  /// guard. The 15 s full refresh above walks every conversation, so in an open
  /// chat a peer's message only became visible after that whole cycle.
  Timer? _visibleSync;
  Future<void>? _visibleSyncWork;

  /// Whether the chat surface is on screen; set by the shell each build. The
  /// low-latency read is only useful while the user can see the conversation.
  bool _chatVisible = false;

  Map<String, Object?> preferences = {};
  List<ShellConversation> _conversations = [];
  List<ShellConversation> _cachedConversations = const [];
  bool _conversationCacheStale = true;
  List<PendingAttachment> _pendingAttachments = const [];
  static int _pendingAttachmentSequence = 0;
  static int _imageRequestSequence = 0;

  /// Set once a conversation-list read for the current session has finished,
  /// successfully or not; cleared whenever the list is reset.
  bool _conversationsLoaded = false;
  List<ShellOwnedAi> _ownAiAccounts = [];
  String? _ownAiNotice;
  bool _ownAiLoaded = false;

  /// True once this session has successfully read the host's own-AI directory.
  /// One bounded read per session keeps a first login capable of showing its
  /// own AI villas offline without waiting for the AI-directory screen.
  bool _ownAiDirectorySynced = false;
  final _ownAiDirect = <String, ShellOwnAiDirectState>{};
  Object _ownAiDirectEpoch = Object();

  static int _nextVoiceRequestId = 0;
  bool _androidNative = false;
  bool _androidVoicePlayback = false;
  bool _voiceFlutterResumed = true;

  /// The Android notification permission this process most recently observed
  /// (from `initialize` and the native permission-result callback). `null`
  /// means the platform has not reported it yet; only an explicit `false`
  /// suppresses a local post.
  bool? _notificationPermission;

  /// Whether the remote-messaging foreground service was requested this
  /// session. It is reset on logout because `clearSession` stops the service.
  bool _foregroundServiceStarted = false;

  /// R3/N1 unified notification intents: the pure center owns dedupe keys,
  /// maximum revisions, channels, the active account and the Agent task-page
  /// route. [_syncNotificationCandidates] holds the rows a sync batch accepted
  /// (one latest row per conversation); [_pendingNotificationTarget] is a tap
  /// that arrived while the shell was not ready to open it yet.
  final NotificationIntentCenter _notificationCenter =
      NotificationIntentCenter();
  final Map<String, MessageEventFrame> _syncNotificationCandidates = {};
  NotificationTapTarget? _pendingNotificationTarget;

  /// R3/N2 push channel, binding and receipt state.
  ///
  /// The adapter defaults to explicitly unavailable; [_pushLedger] is created
  /// once the app data directory is known and adopts the published account.
  /// [_pushBinding] is the host binding of the active account (memory only —
  /// no vendor token is ever persisted here or sent to the receipt ledger).
  PushChannelAdapter _pushChannel = UnavailablePushChannelAdapter();
  StreamSubscription<PushIncomingHint>? _pushHintSubscription;
  PushNativeBridge _pushBridge = PushNativeBridge();
  PushDeliveryLedger? _pushLedger;
  PushDeviceBinding? _pushBinding;
  String? _pushActiveAccount;
  String? _pushRegisteredToken;
  bool _pushBindingInFlight = false;
  bool _pushConsuming = false;
  bool _pushDisposed = false;
  String _pushAppVersion = '';
  bool _pushAppVersionRead = false;
  Future<void> _pushChain = Future<void>.value();
  final List<PushIncomingHint> _pendingPushHints = [];
  final Set<String> _pushHintsInFlight = {};
  final List<String> _handledPushHints = [];

  /// The last published open request; the shell and chat pane consume each
  /// revision once. [_locate] is the three-state read bound that keeps a
  /// located message from marking newer rows read before they were seen and
  /// preserves the previous read position when the target cannot be shown.
  NotificationOpenRequest? _notificationOpenRequest;
  int _notificationOpenRevision = 0;
  _LocateSession? _locate;

  bool _voiceNativeResumed = false;
  int? _voiceForegroundEpoch;
  _VoiceAttempt? _voiceAttempt;

  /// 通话/群语音房的一次性宿主音频（mp3/wav bytes）播放槽：与消息朗读共用同一
  /// 原生播放通道，同一时刻只允许一个；不写消息历史、不落盘。
  int? _voiceBytesRequestId;
  bool _voiceBytesActive = false;
  bool _voiceVendorStatusRead = false;
  bool _voiceVendorConfigured = false;

  /// Canonical flash rows burned on this device in this session. Only ids, not
  /// content; cleared whenever decrypted session state is dropped.
  final Set<String> _locallyBurnedFlash = {};
  final Map<String, String> _transcripts = {};
  final Set<String> _transcribing = {};
  _VoiceRecording? _voiceRecording;
  Timer? _voiceRecordingTimer;

  void _resetVoiceVendorStatus() {
    _voiceVendorStatusRead = false;
    _voiceVendorConfigured = false;
  }

  void _invalidateOwnAiDirect() {
    _ownAiDirectEpoch = Object();
    _ownAiDirect.clear();
  }

  OfficialRuntimeClient? _officialRuntime;
  OfficialTaskRecoveryCoordinator? _agentTaskRecovery;
  StreamSubscription<OfficialRuntimeStatus>? _agentTaskStatusSubscription;
  OfficialResumePermit? _resumePermit;

  // R3/G7: device-scoped official runtime mode (host-bound vs local-only) and
  // the stable synthetic local owner. Resolved after the session restore
  // decision, on logout and on (re)connect; the legacy host-bound default
  // applies until the store has been resolved.
  OfficialRuntimeModeStore? _officialModeStore;
  bool _officialModeUnavailable = false;
  Future<void>? _officialModeLoad;

  /// R3/G7: loaded runtime-mode store (null before load / when unavailable).
  OfficialRuntimeModeStore? get officialRuntimeModeStore => _officialModeStore;

  @override
  OfficialRuntimeMode get officialRuntimeMode =>
      _officialModeStore?.mode ?? OfficialRuntimeMode.hostBound;

  @override
  bool get officialLocalOnly =>
      _officialModeUnavailable || (_officialModeStore?.isLocalOnly ?? false);

  @override
  String? get officialOwnerAccountId {
    // Local-only always uses the synthetic local owner (even when a host
    // account is still signed in but the user chose local-only); host-bound
    // uses the signed-in account and never a synthetic id.
    final local = _officialModeStore?.localOwnerAccountId;
    if (officialLocalOnly && local != null) return local;
    return connectedAccountId;
  }

  /// Loads the persisted runtime mode once (fail-closed: an unreadable or
  /// malformed archive never falls back to host-bound; it resolves local-only
  /// from a volatile store) and resolves it against the current session.
  /// Never throws: boot/logout must not fail because of the mode store.
  Future<void> _loadOfficialRuntimeMode() async {
    if (_officialModeStore != null || _officialModeUnavailable) return;
    final pending = _officialModeLoad ??= _doLoadOfficialRuntimeMode();
    try {
      await pending;
    } catch (_) {
      // _doLoadOfficialRuntimeMode already handles failures; keep boot alive.
    } finally {
      if (identical(_officialModeLoad, pending)) _officialModeLoad = null;
    }
  }

  Future<void> _doLoadOfficialRuntimeMode() async {
    OfficialRuntimeModeStore store;
    var failed = false;
    try {
      store = await OfficialRuntimeModeStore.load(
        ClientPersistenceOfficialRuntimeModePersistence(_settingsStorage),
      );
    } catch (_) {
      failed = true;
      // Fail closed: unreadable mode archive => local-only, never host-bound.
      store = await OfficialRuntimeModeStore.load(
        InMemoryOfficialRuntimeModePersistence(),
      );
    }
    _officialModeStore = store;
    _officialModeUnavailable = failed;
    await _resolveOfficialRuntimeMode();
  }

  /// Recomputes the effective mode for the current session/credentials.
  Future<void> _resolveOfficialRuntimeMode() async {
    try {
      await _loadOfficialRuntimeMode();
      final store = _officialModeStore;
      if (store == null) return;
      await store.resolve(
        signedInAccountId: connectedAccountId,
        hostConfigured: _credentials != null,
        hostId: _credentials?.host.toString(),
      );
    } catch (_) {
      _officialModeUnavailable = true;
    }
  }

  /// R3/G7: on logout / account switch the old owner's official runtime is
  /// stopped (cancel tasks) and its on-device checkpoints are purged when the
  /// G5 bridge is available. Best effort: never blocks or fails logout.
  Future<void> _revokeOfficialRuntimeOwner(String? owner) async {
    if (owner == null || owner.isEmpty) return;
    try {
      final client = _officialRuntime ??= OfficialRuntimeClient();
      await client.revokeAccount(owner).timeout(const Duration(seconds: 5));
    } catch (_) {
      // Native runtime unavailable (tests/older build): nothing to stop.
    }
    try {
      await MethodChannelOfficialTaskRecoveryBridge()
          .purgeTaskCheckpoints(ownerAccountId: owner)
          .timeout(const Duration(seconds: 5));
    } catch (_) {
      // No native recovery bridge (tests/older build) or nothing to purge.
    }
  }

  /// R3/G7: full identity invalidation for a leaving owner (logout, account
  /// switch, deletion): mapping fence + tombstones, local material retire,
  /// resume permit/offer + checkpoint purge, unresolved-operation cleanup,
  /// writeback ledger clear and the private runtime owner revoke. Every step is
  /// best-effort; a failure falls back to the old runtime revoke and never
  /// blocks logout. [persistence] must be the leaving owner's snapshot storage
  /// (captured before the shell publishes the next owner's snapshot).
  Future<void> _invalidateOfficialOwner(
    String? owner, {
    required ClientPersistence persistence,
    OfficialAgentIdentityOperation operation =
        OfficialAgentIdentityOperation.logout,
  }) async {
    if (owner == null || owner.isEmpty) return;
    try {
      final mappingStore = await OfficialSessionMappingStore.load(
        ClientPersistenceOfficialSessionMappingPersistence(persistence),
      );
      final writebackStore = await OfficialTurnWritebackStore.load(
        ClientPersistenceOfficialTurnWritebackPersistence(persistence),
        isLocalOnly: () => officialLocalOnly,
      );
      final unresolved = await OfficialUnresolvedOperationStore.load(
        ClientPersistenceOfficialUnresolvedOperationPersistence(persistence),
      );
      LocalAgentMaterialStore? material;
      try {
        material = await LocalAgentMaterialStore.load(
          ClientPersistenceLocalAgentMaterialPersistence(persistence),
        );
      } catch (_) {
        // Unreadable material archive: the other invalidation steps still run.
      }
      final lifecycle = OfficialAgentLifecycle(
        mappingStore: mappingStore,
        taskRecovery: _agentTaskRecovery,
        checkpointPort: MethodChannelOfficialTaskRecoveryBridge(),
        unresolvedOperationStore: unresolved,
        clearWriteback: () => writebackStore.clear(ownerAccountId: owner),
        materialStore: material,
        revokeRuntime: (String ownerAccountId) async {
          final client = _officialRuntime ??= OfficialRuntimeClient();
          await client
              .revokeAccount(ownerAccountId)
              .timeout(const Duration(seconds: 5));
        },
      );
      switch (operation) {
        case OfficialAgentIdentityOperation.switchAccount:
          await lifecycle.switchAccount(previousOwnerAccountId: owner);
        case OfficialAgentIdentityOperation.delete:
          await lifecycle.delete(ownerAccountId: owner);
        case OfficialAgentIdentityOperation.logout:
        case OfficialAgentIdentityOperation.revoke:
          await lifecycle.logout(ownerAccountId: owner);
      }
    } catch (_) {
      // Last-resort stop: the native runtime must still lose this owner even
      // when a local archive was unreadable.
      await _revokeOfficialRuntimeOwner(owner);
    }
  }

  /// R3/G5: single-use permit issued after the user's explicit resume
  /// confirmation. The DSH session layer consumes it to resume the original
  /// session; nothing in this client starts DSH from it.
  OfficialResumePermit? get resumePermit => _resumePermit;

  /// R3/G5: recovery coordinator for on-device slots, task rows and resume
  /// offers. Lazily created; the native runtime channel may be unavailable in
  /// tests, in which case every bridge call fails closed and nothing is faked.
  OfficialTaskRecoveryCoordinator get agentTaskRecovery =>
      _agentTaskRecovery ??= _createAgentTaskRecovery(
        _officialRuntime ??= OfficialRuntimeClient(),
      );

  /// 官方 DSH 运行时开关/生命周期客户端（惰性创建；原生协调器是进程内单例）。
  ///
  /// G1 只提供契约客户端与状态流：关闭后不唤醒、快速开关按运行代次串行、
  /// 返回只离开页面；开关入口与官方页面壳由 G2/U1 接入。
  OfficialRuntimeClient get officialRuntime {
    final client = _officialRuntime ??= OfficialRuntimeClient();
    _agentTaskRecovery ??= _createAgentTaskRecovery(client);
    return client;
  }

  /// R3/G5: explicit resume confirmation from the settings dialog. Returns true
  /// only when a single-use permit bound to the original session was granted
  /// (the offer was presented and the user confirmed). It never starts DSH by
  /// itself: the enable action is the caller's separate explicit step.
  bool confirmAgentResume() {
    final gate = agentTaskRecovery.gate;
    final offer = gate.offer;
    if (offer == null) return false;
    gate.present();
    final result = gate.confirmResume(
      signedInAccountId: officialOwnerAccountId,
      status: agentTaskRecovery.lastStatus,
      sessionId: offer.sessionId,
    );
    if (result.granted) {
      _resumePermit = result.permit;
      agentTaskRecovery.recordResumePermit(result.permit);
    }
    if (!_disposed) notifyListeners();
    return result.granted;
  }

  /// R3/G5: the user chose to start a new generation without resuming. The
  /// native pending occurrence is cancelled before the caller enables, so the
  /// old slot never reminds or executes afterwards.
  Future<void> declineAgentResume() async {
    await agentTaskRecovery.declineResume();
    _resumePermit = null;
    if (!_disposed) notifyListeners();
  }

  /// R3/G5/G7: real session/authorization proof for on-device DSH work. Only a
  /// ready, unlocked session that was not rejected passes; host-bound needs a
  /// signed-in account, local-only needs the stable synthetic local owner (the
  /// signed-out app is not authenticated, so `connectedAccountId` stays null).
  /// Nothing defaults to true for an unproven path.
  bool _agentAuthorizationValid() =>
      _controllersReady &&
      !locked &&
      !_sessionRejected &&
      (connectedAccountId != null ||
          (officialLocalOnly && officialOwnerAccountId != null));

  OfficialTaskRecoveryCoordinator _createAgentTaskRecovery(
    OfficialRuntimeClient client,
  ) {
    final coordinator = OfficialTaskRecoveryCoordinator(
      bridge: MethodChannelOfficialTaskRecoveryBridge(),
      center: _notificationCenter,
      signedInAccountId: () => officialOwnerAccountId,
      appForeground: () => _voiceFlutterResumed,
      notificationAllowed: () =>
          _androidNative && _notificationPermission != false,
      authorizationValid: _agentAuthorizationValid,
      // R3/G5: real approval references reported by the native DSH port. Older
      // builds report a count only, which stays a neutral task-page number.
      approvals: (OfficialRuntimeStatus status) => <AgentApprovalReference>[
        for (final ref in status.pendingApprovalRefs)
          AgentApprovalReference(
            runId: ref.runId,
            sessionId: ref.sessionId,
            revision: ref.revision,
          ),
      ],
      onOfferChanged: (_) {
        if (!_disposed) notifyListeners();
      },
      openOfficialUi: () => client.openOfficialUi(),
    );
    _agentTaskStatusSubscription?.cancel();
    _agentTaskStatusSubscription = client.statuses.listen((status) {
      if (_disposed) return;
      unawaited(coordinator.onStatus(status));
    });
    unawaited(() async {
      try {
        final status = await client.refresh();
        if (_disposed) return;
        await coordinator.onStatus(status);
      } catch (_) {
        // Native runtime channel unavailable (tests/older build): the
        // coordinator stays inert and no task row is fabricated.
      }
    }());
    return coordinator;
  }

  /// `_dataRoot` 是否已由平台初始化；未初始化时插件中心显示诚实不可用，
  /// 避免在真实 runtime 的早期测试/首帧读到 late 字段。
  bool get pluginControllerReady => _dataRootReady;

  /// 设备本地插件中心控制器（惰性创建；状态与市场都由 `_dataRoot` 派生）：
  ///
  /// ```text
  /// <appData>/plugins/state.json                       # PluginManagerState
  /// <appData>/plugins/trust.json                       # 发布者信任配置（跨启动）
  /// <appData>/plugins/packages/<sha256>.jingyu-plugin  # 已安装包字节
  /// <appData>/plugins/market/market.json               # 私有市场状态
  /// <appData>/plugins/market/<sha256>.jingyu-plugin    # 市场包字节
  /// ```
  PluginController get pluginController {
    final existing = _pluginController;
    if (existing != null) return existing;
    final platform = 'android';
    final pluginsRoot = Directory(
      '${_dataRoot.path}${Platform.pathSeparator}plugins',
    );
    final marketDirectory = Directory(
      '${pluginsRoot.path}${Platform.pathSeparator}market',
    );
    final marketRepository = DirectoryPluginMarketRepository(marketDirectory);
    final manager = PluginManager(
      store: JsonFilePluginManagerStore(
        File('${pluginsRoot.path}${Platform.pathSeparator}state.json'),
      ),
      platform: platform,
    );
    final packageFiles = PluginPackageFileStore(
      Directory('${pluginsRoot.path}${Platform.pathSeparator}packages'),
    );
    final controller = PluginController(
      manager: manager,
      market: PrivatePluginMarket(store: marketRepository, platform: platform),
      packages: marketRepository,
      packageFiles: packageFiles,
      platform: platform,
      packagePicker: _pickPluginPackage,
      runtime: PluginRuntimeController(
        manager: manager,
        packages: packageFiles,
        stagingRoot: Directory(
          '${pluginsRoot.path}${Platform.pathSeparator}runtime',
        ),
        platform: platform,
      ),
      // Agent/MCP 生产激活：只激活已启用的本地插件；可信 Host 工厂表由应用
      // 编译期提供（当前没有内置 Dart 扩展，MCP 走本地声明的 HTTP 传输）。
      activationFactory: (onChanged) => createPluginActivationService(
        manager: manager,
        packages: packageFiles,
        platform: platform,
        onChanged: (_) => onChanged(),
      ),
      trustStore: JsonFilePluginTrustStore(
        File('${pluginsRoot.path}${Platform.pathSeparator}trust.json'),
      ),
    );
    _pluginController = controller;
    unawaited(controller.initialize());
    return controller;
  }

  Future<PickedPluginPackage?> _pickPluginPackage() async {
    final picked = await native.pickAttachment('file');
    if (picked == null) return null;
    final file = File(picked.path);
    try {
      final length = await file.length();
      if (length <= 0 || length > PluginPackageFileStore.maxPackageBytes) {
        throw const FormatException('插件包文件为空或超过大小上限');
      }
      final bytes = await file.readAsBytes();
      return PickedPluginPackage(name: picked.name, bytes: bytes);
    } finally {
      if (picked.temporary) {
        try {
          await file.delete();
        } catch (_) {
          // 平台缓存副本删除失败不影响本次读取结果。
        }
      }
    }
  }

  @override
  Object? get ownAiDirectContext =>
      authenticated && !locked && !_switching && !_disposed
      ? _ownAiDirectEpoch
      : null;
  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      !authenticated || locked || _switching || _disposed
      ? const ShellOwnAiDirectState()
      : _ownAiDirect[aiAccountId] ?? const ShellOwnAiDirectState();

  /// Read-only provider/model inspection for the offline direct-chat settings.
  ///
  /// This uses the same canonical profile identity and readiness endpoints as
  /// the private AI route, but performs no consent or model write. Provider
  /// credentials never leave the host; only the display name, model id and the
  /// stored base URL are projected, plus whether that URL is a complete HTTPS
  /// `/chat/completions` endpoint this phone can dial. Every failure returns
  /// user-readable copy instead of an empty panel.
  @override
  Future<PrivateAiHostChatConfig> readOwnAiHostChatConfig(
    String aiAccountId,
  ) async {
    final session = connection;
    final owner = connectedAccountId;
    if (!authenticated || locked || _switching || _disposed) {
      return const PrivateAiHostChatConfig.unavailable(
        '宿主未连接或应用已锁定，无法读取宿主模型配置。',
      );
    }
    if (!_online) {
      return const PrivateAiHostChatConfig.unavailable('宿主离线，无法读取宿主模型配置。');
    }
    if (session == null || owner == null || !_activeOwnAi(aiAccountId)) {
      return const PrivateAiHostChatConfig.unavailable(
        '该 AI 不在当前账号名下或已停用，无法读取宿主模型配置。',
      );
    }
    final generation = _generation;
    bool current() =>
        _current(generation) &&
        authenticated &&
        !locked &&
        !_switching &&
        !_disposed &&
        identical(connection, session) &&
        connectedAccountId == owner &&
        _activeOwnAi(aiAccountId);
    try {
      final identity = await OwnerAiDirectApi(session).registerOrResolve(
        aiAccountId,
        expectedOwnerAccountId: owner,
        retryAuthentication: false,
      );
      if (!current()) {
        return const PrivateAiHostChatConfig.unavailable(
          '会话已变更，请重新打开私聊后再读取宿主模型配置。',
        );
      }
      final readiness = OwnerAiReadinessApi(session);
      final bindings = await readiness.readBindings(
        identity,
        retryAuthentication: false,
      );
      if (!current()) {
        return const PrivateAiHostChatConfig.unavailable(
          '会话已变更，请重新打开私聊后再读取宿主模型配置。',
        );
      }
      if (bindings.status == ConfigurationReadStatus.unconfigured) {
        return const PrivateAiHostChatConfig.notConfigured('宿主尚未为该 AI 绑定聊天模型。');
      }
      if (bindings.status != ConfigurationReadStatus.configurationPresent) {
        return _hostChatConfigFailure(bindings.status, '聊天模型绑定');
      }
      final binding = bindings.value
          ?.where((row) => row.capability == 'chat')
          .firstOrNull;
      if (binding == null) {
        return const PrivateAiHostChatConfig.notConfigured('宿主尚未为该 AI 绑定聊天模型。');
      }
      final provider = await readiness.readProvider(
        identity,
        binding.providerId,
        retryAuthentication: false,
      );
      if (!current()) {
        return const PrivateAiHostChatConfig.unavailable(
          '会话已变更，请重新打开私聊后再读取宿主模型配置。',
        );
      }
      if (provider.status != ConfigurationReadStatus.configurationPresent ||
          provider.value == null) {
        return _hostChatConfigFailure(provider.status, '聊天模型 Provider');
      }
      final metadata = provider.value!;
      if (!metadata.enabled) {
        return PrivateAiHostChatConfig.notConfigured(
          '宿主聊天模型 Provider「${metadata.name}」已停用，请先在宿主启用。',
        );
      }
      return PrivateAiHostChatConfig(
        status: PrivateAiHostChatStatus.configured,
        providerName: metadata.name,
        model: binding.model,
        baseUrl: metadata.baseUrl,
        phoneEndpoint: _phoneChatEndpoint(metadata.baseUrl),
      );
    } catch (_) {
      return const PrivateAiHostChatConfig.unavailable(
        '读取宿主模型配置失败，请检查宿主连接后重试。',
      );
    }
  }

  static PrivateAiHostChatConfig _hostChatConfigFailure(
    ConfigurationReadStatus status,
    String subject,
  ) => switch (status) {
    ConfigurationReadStatus.unconfigured =>
      PrivateAiHostChatConfig.notConfigured('宿主尚未配置$subject。'),
    ConfigurationReadStatus.personaMissing ||
    ConfigurationReadStatus.ownershipUnknown =>
      PrivateAiHostChatConfig.unavailable('尚未确认该 AI 的宿主档案归属，无法读取$subject。'),
    ConfigurationReadStatus.denied => PrivateAiHostChatConfig.unavailable(
      '宿主拒绝了$subject读取，请检查登录与权限。',
    ),
    ConfigurationReadStatus.configurationPresent =>
      PrivateAiHostChatConfig.unavailable('$subject读取结果无效，请稍后重试。'),
    ConfigurationReadStatus.unknown => PrivateAiHostChatConfig.unavailable(
      '读取$subject失败，未能确认原因；请检查宿主连接后重试。',
    ),
  };

  static String? _phoneChatEndpoint(String baseUrl) {
    final trimmed = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return null;
    final candidate = trimmed.endsWith('/chat/completions')
        ? trimmed
        : '$trimmed/chat/completions';
    try {
      return AndroidPrivateModelApi.parseEndpoint(candidate).toString();
    } on FormatException {
      return null;
    }
  }

  @override
  Object? get ownAiSessionContext => authenticated ? _generation : null;
  @override
  bool get ownAiLoaded => _ownAiLoaded;
  @override
  List<ShellOwnedAi> get ownAiAccounts => List.unmodifiable(_ownAiAccounts);

  String? androidPrivateAiScope(String purpose, [String? aiAccount]) {
    final credentials = _credentials;
    if (!Platform.isAndroid ||
        credentials == null ||
        !authenticated ||
        locked ||
        _switching ||
        _disposed) {
      return null;
    }
    return _privateAiScope(credentials, purpose, aiAccount);
  }

  static String _privateAiScope(
    ClientCredentials credentials,
    String purpose, [
    String? aiAccount,
  ]) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            'jingyu.android-private-ai.v1',
            credentials.host.origin,
            credentials.accountId,
            credentials.deviceId,
            purpose,
            aiAccount,
          ]),
        ),
      )
      .toString();

  Future<Map<String, Object?>?> readAndroidPrivateAiVault(
    String purpose, [
    String? aiAccount,
  ]) async {
    final scope = androidPrivateAiScope(purpose, aiAccount);
    if (scope == null) throw StateError('Private AI session is unavailable');
    return const AndroidPrivateAiVault().read(scope);
  }

  Future<void> writeAndroidPrivateAiVault(
    String purpose,
    String? aiAccount,
    Map<String, Object?> record,
  ) async {
    final scope = androidPrivateAiScope(purpose, aiAccount);
    if (scope == null) throw StateError('Private AI session is unavailable');
    await const AndroidPrivateAiVault().write(scope, record);
  }

  Future<void> _saveAndroidOwnAiDirectory(ClientCredentials credentials) async {
    if (!Platform.isAndroid) return;
    try {
      await const AndroidPrivateAiVault().write(
        _privateAiScope(credentials, 'directory'),
        {
          'version': 1,
          'accounts': [
            for (final ai in _ownAiAccounts)
              {
                'accountId': ai.accountId,
                'displayName': ai.displayName,
                'disabled': ai.disabled,
              },
          ],
        },
      );
    } catch (_) {
      // Do not lose the server result just because the device vault is absent.
    }
  }

  Future<void> _restoreAndroidOwnAiDirectory(
    ClientCredentials credentials,
    int generation,
  ) async {
    if (!Platform.isAndroid) return;
    try {
      final saved = await const AndroidPrivateAiVault().read(
        _privateAiScope(credentials, 'directory'),
      );
      if (!_current(generation) ||
          _credentials != credentials ||
          saved == null) {
        return;
      }
      final records = saved['accounts'];
      if (saved['version'] != 1 || records is! List) return;
      _publishOwnAi(records.map(OwnedAiAccount.fromJson).toList());
    } catch (_) {
      // An unavailable or unreadable device catalog is not an empty host list.
    }
  }

  @override
  String? get ownAiNotice => _ownAiNotice;
  bool _ready = false, _busy = false, _online = false, _onboarded = false;
  bool _chatEntered = false;
  bool _sessionRejected = false;
  bool _controllersReady = false;
  String? _error, _selectedConversation;
  int _favoriteSelectionRevision = 0;

  /// The room layout generated in this session and not yet confirmed. It only
  /// exists between a successful `generateRoom` and one `confirmRoom`, and it
  /// never outlives the session that generated it.
  _RoomDraft? _roomDraft;
  final _submittedMessageFavorites = <(String, String)>{};
  final _messageWrites = <(ClientShellController, String, String)>{};
  final _unconfirmedMessageWrites = <(ClientShellController, String, String)>{};

  /// P2-01：待补送回执的串行发送链。同一会话的快速重选或并发刷新不能在上
  /// 一条回执确认前重复发送；后到的调用等前一条完成后再按当时的最大值处理。
  /// 只保留飞行中的一次，完成后清空（不保留可能来自其它 zone 的已完成 future）。
  Future<void>? _readReceiptFlush;

  /// 宿主已接受、但当时会话不可写（如锁屏或本轮刚转离线）而未能落盘清除的
  /// 回执值。仅在同一会话代次内有效：下次可写时只清除待送、不重复发送。
  int _confirmedReceiptGeneration = -1;
  final Map<String, int> _confirmedReadReceipts = {};
  // Stored inside the encrypted host/account/device snapshot. Local model
  // sessions and official web sessions have their own independent navigation.
  String? _startupConversation;
  String? _savedConversation;

  @override
  String? takeStartupConversation() {
    if (!ready || locked || !_conversationsLoaded) return null;
    final id = _startupConversation;
    _startupConversation = null;
    if (id == null ||
        !authenticated ||
        _switching ||
        _selected != null ||
        _pendingNotificationTarget != null ||
        notificationOpenRequest != null ||
        incomingSharedText != null ||
        incomingShareNotice != null ||
        !_conversations.any((row) => row.id == id)) {
      return null;
    }
    return id;
  }

  Future<void> _rememberConversation(String? id) async {
    _startupConversation = null;
    if (!_controllersReady ||
        _credentials == null ||
        !authenticated ||
        locked ||
        _switching ||
        _savedConversation == id ||
        (id != null && !_conversations.any((row) => row.id == id))) {
      return;
    }
    final store = storage;
    final generation = _generation;
    final previous = _savedConversation;
    _savedConversation = id;
    try {
      await writeClientSection(
        store,
        'lastHostConversation',
        id,
        checkActive: () {
          if (!_current(generation) ||
              !identical(store, storage) ||
              _switching ||
              locked ||
              _savedConversation != id) {
            throw const _ReadInterrupted();
          }
        },
      );
    } catch (_) {
      // A failed preference write never blocks sending or opening a chat.
      if (_current(generation) &&
          identical(store, storage) &&
          _savedConversation == id) {
        _savedConversation = previous;
      }
    }
  }

  @override
  Future<void> forgetStartupConversation() => _rememberConversation(null);

  String? get _selected => _selectedConversation;
  set _selected(String? value) {
    if (_selectedConversation != value) _favoriteSelectionRevision++;
    _selectedConversation = value;
  }

  String _draft = '';
  final _draftRevisions = <String, int>{};
  ({
    ClientShellController shell,
    int generation,
    String group,
    String text,
    String target,
    String id,
  })?
  _pendingMention;

  /// Local echo rows for sends that have not reached a canonical row yet. They
  /// are shown at once and dropped by [_reconcileOptimisticSends] as soon as the
  /// host's own row (acknowledgement, sync page or stream event) is cached.
  final List<_OptimisticSend> _optimisticSends = [];

  /// Canonical rows the host returned with a send acknowledgement, keyed by the
  /// outbox clientMsgId that produced them.
  final Map<String, MessageEventFrame> _acknowledgedRows = {};

  /// Permanently failed sends whose row was queued again by an explicit retry;
  /// the superseded failure row is no longer shown.
  final Set<DroppedMessage> _supersededDrops = {};

  /// Ephemeral AI reply previews streamed before the canonical AI row exists.
  /// Insertion-ordered; preview text only, never persisted or re-sent.
  final Map<String, _AiReplyDraft> _aiReplyDrafts = {};

  /// One-shot sweep that drops a preview whose terminal frame never arrived.
  Timer? _aiDraftStaleTimer;

  /// Event-stream session state. [_streamEpoch] invalidates callbacks of a
  /// connection that was replaced, closed or superseded by a reconnect.
  Timer? _streamReconnect;
  HostConnection? _streamConnection;
  int _streamEpoch = 0;
  int _streamAttempts = 0;
  bool _streamConnecting = false;
  bool _streamReady = false;
  static int _optimisticSequence = 0;
  @override
  bool get ready => _ready;
  @override
  bool get busy => _busy;
  @override
  bool get onboarded => _onboarded && !_sessionRejected;
  @override
  bool get chatEntered => _chatEntered;
  @override
  String? get connectedAccountId =>
      _sessionRejected ? null : _credentials?.accountId;
  @override
  bool get locked => _controllersReady && appLock.isLocked;
  @override
  bool get online => _online;
  @override
  String? get error => _error;

  /// Account-scoped encrypted offline caches. Recreated for every published
  /// session and dropped on logout/lock so another account can never reuse the
  /// previous one's in-memory state. Null while unauthenticated.
  OfflineMomentsRepository? get offlineMoments => _offlineMoments;
  OfflineWorldDataSource? get offlineWorld => _offlineWorld;

  /// Account/AI-partitioned encrypted sticky board, recreated for each
  /// published session and dropped on lock/logout/switch. Null when the caller
  /// is not the current unlocked owner of an enabled own AI.
  OfflineStickyRepository? stickyRepositoryFor(String aiAccountId) {
    if (!_controllersReady ||
        !authenticated ||
        _sessionRejected ||
        locked ||
        _switching ||
        !_activeOwnAi(aiAccountId)) {
      return null;
    }
    final existing = _offlineSticky[aiAccountId];
    if (existing != null) return existing;
    final persistence = shell.persistence;
    final owner = connectedAccountId;
    if (owner == null) return null;
    final generation = _generation;
    final repo = _createOfflineSticky(
      persistence,
      owner,
      aiAccountId,
      generation,
    );
    if (repo != null) _offlineSticky[aiAccountId] = repo;
    return repo;
  }

  /// Online-only convenience writes for the board; offline returns null so the
  /// page disables approval-like actions instead of queuing them.
  StickyApi? stickyApiFor(String aiAccountId) {
    final session = connection;
    if (session == null || !_offlineOnline || !_activeOwnAi(aiAccountId)) {
      return null;
    }
    return StickyApi(session);
  }

  /// CR-04 mood weather client for the canonical owner↔own-AI chat. It uses
  /// the same session gate as [stickyApiFor] (authenticated, online, unlocked,
  /// not switching, and the account is one of the owner's enabled AIs), so a
  /// lock/logout/offline/account change removes the strip instead of leaving a
  /// stale card.
  @override
  MoodApi? moodApiFor(String aiAccountId) {
    final session = connection;
    if (session == null || !_offlineOnline || !_activeOwnAi(aiAccountId)) {
      return null;
    }
    return MoodApi(session);
  }

  /// The AI whose canonical owner-direct chat is [conversationId], or null.
  /// Group chats, disabled AIs and other people's AI never resolve.
  /// Explicit CR-12 route/screen session predicate. It includes authentication,
  /// lock, switching, account, the owner-AI session generation and live AI
  /// ownership, so a lock can dismiss the root board even when its displayed
  /// sessionContext value is unchanged.
  bool stickySessionActive(
    String aiAccountId, {
    required Object? expectedContext,
    required String? expectedAccount,
  }) =>
      _controllersReady &&
      authenticated &&
      !_sessionRejected &&
      !locked &&
      !_switching &&
      connectedAccountId == expectedAccount &&
      ownAiSessionContext == expectedContext &&
      _activeOwnAi(aiAccountId);

  @override
  Future<ImageGenerationSettings?> imageGenerationSettingsFor(
    String conversationId,
  ) async {
    final ai = stickyAiForConversation(conversationId);
    final owner = connectedAccountId;
    final session = connection;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    if (ai == null || owner == null || session == null || !online) return null;
    final direct = OwnerAiDirectApi(session);
    final identity = await direct.registerOrResolve(
      ai,
      expectedOwnerAccountId: owner,
      retryAuthentication: false,
    );
    if (!_canSync(generation, epoch) ||
        stickyAiForConversation(conversationId) != ai) {
      return null;
    }
    final consent = await direct.read(
      identity.profileId,
      retryAuthentication: false,
    );
    if (!_canSync(generation, epoch) ||
        !consent.enabled ||
        consent.conversationId != conversationId) {
      return null;
    }
    final settings = await ImageGenerationApi(session)
        .settings(identity.profileId);
    if (!_canSync(generation, epoch) || settings.ownerId != owner) return null;
    return settings;
  }

  static String _imageRequestFingerprint(
    String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  ) => sha256
      .convert(
        utf8.encode(
          jsonEncode({
            'prompt': prompt.trim(),
            'negativePrompt': negativePrompt?.trim(),
            'style': style?.trim(),
            'aspectRatio': aspectRatio,
            'seed': seed,
          }),
        ),
      )
      .toString()
      .substring(0, 16);

  @override
  Future<GeneratedImageRecord?> generateImageFor(
    String conversationId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    final ai = stickyAiForConversation(conversationId);
    final owner = connectedAccountId;
    final session = connection;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    final sessionShell = shell;
    if (ai == null || owner == null || session == null || !online) return null;
    final direct = OwnerAiDirectApi(session);
    final identity = await direct.registerOrResolve(
      ai,
      expectedOwnerAccountId: owner,
      retryAuthentication: false,
    );
    if (!_canSync(generation, epoch) ||
        stickyAiForConversation(conversationId) != ai) {
      return null;
    }
    final consent = await direct.read(
      identity.profileId,
      retryAuthentication: false,
    );
    if (!_canSync(generation, epoch) ||
        !consent.enabled ||
        consent.conversationId != conversationId) {
      return null;
    }
    final api = ImageGenerationApi(session);
    final settings = await api.settings(identity.profileId);
    if (settings.ownerId != owner || !settings.generateImageVisible) {
      return null;
    }

    // The id survives an uncertain response/process restart in encrypted
    // settings. A manual retry can therefore replay the completed record or
    // receive a conflict, but can never silently purchase a second image.
    final fingerprint = _imageRequestFingerprint(
      prompt,
      negativePrompt,
      style,
      aspectRatio,
      seed,
    );
    final requestKey =
        'image-request:$owner:${identity.profileId}:$conversationId:$fingerprint';
    var requestId = preferences[requestKey];
    if (requestId is! String) {
      requestId =
          'img-${DateTime.now().toUtc().microsecondsSinceEpoch}-${++_imageRequestSequence}';
      await _writeProfilePreference(requestKey, requestId);
    }
    if (!_canSync(generation, epoch)) return null;
    final record = await api.generate(
      identity.profileId,
      requestId: requestId,
      prompt: prompt,
      negativePrompt: negativePrompt,
      style: style,
      aspectRatio: aspectRatio,
      seed: seed,
    );
    if (!_canSync(generation, epoch) ||
        _selected != conversationId ||
        stickyAiForConversation(conversationId) != ai) {
      return null;
    }
    final clientMsgId =
        'img-${sha256.convert(utf8.encode(record.id)).toString().substring(0, 24)}';
    await api.deliverGeneration(
      identity.profileId,
      record.id,
      friendAccountId: owner,
      conversationId: conversationId,
      clientMsgId: clientMsgId,
    );
    await _writeProfilePreference(requestKey, null);
    if (_canSync(generation, epoch) &&
        identical(shell, sessionShell) &&
        _selected == conversationId) {
      try {
        await _syncConversation(
          session,
          sessionShell,
          SyncRequestFrame(
            id: 'image-${sessionShell.lastSeqFor(conversationId)}',
            at: DateTime.now().toUtc(),
            conversationId: conversationId,
            afterSeq: sessionShell.lastSeqFor(conversationId),
          ),
          generation,
          epoch,
        );
      } catch (_) {
        // Delivery is already canonical; the next history refresh reconciles it.
      }
    }
    return record;
  }

  @override
  Future<GeneratedImageRecord?> generateImageForFriend(
    String aiProfileId,
    String friendAccountId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    final owner = connectedAccountId;
    final session = connection;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    if (owner == null || session == null || !online) return null;
    final api = ImageGenerationApi(session);
    final settings = await api.settings(aiProfileId);
    if (!_canSync(generation, epoch) ||
        settings.ownerId != owner ||
        !settings.generateImageVisible) {
      return null;
    }
    final conversation = await api.openFriendConversation(
      aiProfileId,
      friendAccountId,
    );
    if (!_canSync(generation, epoch)) return null;
    final fingerprint = _imageRequestFingerprint(
      prompt,
      negativePrompt,
      style,
      aspectRatio,
      seed,
    );
    final requestKey =
        'image-request:$owner:$aiProfileId:$friendAccountId:$fingerprint';
    var requestId = preferences[requestKey];
    if (requestId is! String) {
      requestId =
          'img-${DateTime.now().toUtc().microsecondsSinceEpoch}-${++_imageRequestSequence}';
      await _writeProfilePreference(requestKey, requestId);
    }
    if (!_canSync(generation, epoch)) return null;
    final record = await api.generate(
      aiProfileId,
      requestId: requestId,
      prompt: prompt,
      negativePrompt: negativePrompt,
      style: style,
      aspectRatio: aspectRatio,
      seed: seed,
    );
    if (!_canSync(generation, epoch)) return null;
    final clientMsgId =
        'img-${sha256.convert(utf8.encode('${conversation.conversationId}:${record.id}')).toString().substring(0, 24)}';
    await api.deliverGeneration(
      aiProfileId,
      record.id,
      friendAccountId: friendAccountId,
      conversationId: conversation.conversationId,
      clientMsgId: clientMsgId,
    );
    await _writeProfilePreference(requestKey, null);
    return record;
  }

  @override
  String? stickyAiForConversation(String conversationId) {
    if (!_controllersReady ||
        !authenticated ||
        _sessionRejected ||
        locked ||
        _switching) {
      return null;
    }
    final conversation = _conversations.where(
      (row) => row.id == conversationId,
    );
    if (conversation.isEmpty || conversation.first.kind == 'group') return null;
    final owner = connectedAccountId;
    final directAccounts = _directConversationAccounts[conversationId];
    if (owner != null &&
        directAccounts != null &&
        directAccounts.contains(owner)) {
      for (final ai in _ownAiAccounts) {
        if (!ai.disabled && directAccounts.contains(ai.accountId)) {
          return ai.accountId;
        }
      }
    }
    for (final ai in _ownAiAccounts) {
      if (ai.disabled) continue;
      final state = _ownAiDirect[ai.accountId];
      if (state != null &&
          state.phase == ShellOwnAiDirectPhase.ready &&
          state.enabled == true &&
          state.conversationId == conversationId) {
        return ai.accountId;
      }
    }
    return null;
  }

  /// Rebuilds the shell after a page completed a cache-backed repository read
  /// or mutation, so banner timestamps and pending counts are read from the
  /// repository's current state. It never issues a network request.
  void notifyOfflineCachesChanged() {
    if (!_disposed) notifyListeners();
  }

  bool get _shareIntakeOpen =>
      !_disposed &&
      !_switching &&
      !_sessionRejected &&
      !_earlyLogoutRequested &&
      (_initialSessionRestore || authenticated);

  ShellIncomingShare? get _sharedTextView => _sharedText;

  bool get _canShowSharedText =>
      _controllersReady &&
      authenticated &&
      !_sessionRejected &&
      !locked &&
      !_switching &&
      !_disposed;

  @override
  ShellIncomingShare? get incomingSharedText =>
      _canShowSharedText ? _sharedTextView : null;

  @override
  String? get incomingShareNotice => _canShowSharedText ? _shareNotice : null;

  @override
  Object? get shareInteractionContext {
    if (!_canShowSharedText || _sharedText == null) return null;
    final context = _shareContext;
    if (context != null &&
        identical(context.epoch, _shareEpoch) &&
        identical(context.credentials, _credentials) &&
        identical(context.share, _sharedText)) {
      return context;
    }
    final next = _ShareInteractionContext(
      _shareEpoch,
      _credentials,
      _sharedText!,
    );
    _shareContext = next;
    return next;
  }

  void _invalidateSharedTextContext({bool discard = false}) {
    _shareEpoch = Object();
    _shareContext = null;
    if (discard) {
      _sharedText = null;
      _shareNotice = null;
    }
  }

  void _registerNativeHandler() {
    NativePlatform.channel.setMethodCallHandler((call) async {
      if (_disposed) return;
      if (call.method == 'event') {
        final type = (call.arguments as Map?)?['type'];
        if (type == 'lock') {
          _invalidateSharedTextContext();
          if (!_controllersReady) {
            _earlyLockRequested = true;
          } else {
            appLock.lock();
            notifyListeners();
          }
        } else if (type == 'logout') {
          _invalidateSharedTextContext(discard: true);
          if (_initialSessionRestore) {
            _earlyLogoutRequested = true;
            return;
          }
          await _logout();
        }
      } else if (call.method == 'shareReceived') {
        _acceptSharePayload(call.arguments);
      } else if (call.method == 'notificationPermissionChanged') {
        final value = call.arguments;
        if (value is bool) _notificationPermission = value;
      } else if (call.arguments case final Map arguments) {
        switch (call.method) {
          case 'voicePlaybackForeground':
            _setNativeVoiceForeground(arguments['epoch'], arguments['resumed']);
          case 'voicePlaybackFinished':
            _finishNativeVoice(arguments['requestId'], arguments['failed']);
          case 'notificationConversation':
            final target = NotificationTapTarget.fromPlatformPayload(arguments);
            if (target != null) {
              _pendingNotificationTarget = target;
              unawaited(_applyPendingNotificationTarget());
            }
        }
      }
    });
  }

  void _acceptSharePayload(Object? raw) {
    if (!_shareIntakeOpen) return;
    if (_sharedText != null) {
      _shareNotice = '已有分享待处理';
      if (_canShowSharedText) notifyListeners();
      return;
    }
    if (raw is! Map ||
        !raw.containsKey('text') ||
        raw['text'] is! String ||
        (raw['text'] as String).trim().isEmpty ||
        (raw['mimeType'] != null && raw['mimeType'] != 'text/plain') ||
        (raw['uris'] != null &&
            (raw['uris'] is! List || (raw['uris'] as List).isNotEmpty))) {
      _shareNotice = '无法使用此分享内容';
      if (_canShowSharedText) notifyListeners();
      return;
    }
    final text = raw['text'] as String;
    if (utf8.encode(text).length > 64 * 1024) {
      _shareNotice = '分享内容过长，无法暂存';
      if (_canShowSharedText) notifyListeners();
      return;
    }
    _sharedText = ShellIncomingShare(text: text);
    _shareNotice = null;
    _invalidateSharedTextContext();
    if (_canShowSharedText) notifyListeners();
  }

  @override
  Future<void> discardSharedText() async {
    _invalidateSharedTextContext(discard: true);
    notifyListeners();
  }

  @override
  Future<bool> useSharedTextInDraft(
    String conversationId, {
    required Object interactionContext,
  }) async {
    final pending = _sharedText;
    if (!_canShowSharedText ||
        _busy ||
        pending == null ||
        !identical(interactionContext, shareInteractionContext)) {
      return false;
    }
    final sessionShell = shell;
    final generation = _generation;
    final selected = _selected;
    final targetRevision = _draftRevisions[conversationId] ?? 0;
    var saved = false;
    void checkActive() {
      if (!_canShowSharedText ||
          !_current(generation) ||
          !identical(shell, sessionShell) ||
          !identical(_sharedText, pending) ||
          !identical(interactionContext, shareInteractionContext) ||
          _selected != selected ||
          (_draftRevisions[conversationId] ?? 0) != targetRevision ||
          !_conversations.any(
            (conversation) => conversation.id == conversationId,
          )) {
        throw const _SharedTextInterrupted();
      }
      if (sessionShell.draftFor(conversationId).isNotEmpty ||
          (_selected == conversationId && _draft.isNotEmpty)) {
        throw const _SharedTextInterrupted();
      }
    }

    try {
      checkActive();
      _busy = true;
      notifyListeners();
      await sessionShell.saveDraft(
        conversationId,
        pending.text,
        checkActive: checkActive,
      );
      saved = true;
      final canPublish =
          _canShowSharedText &&
          _current(generation) &&
          identical(shell, sessionShell) &&
          identical(interactionContext, shareInteractionContext) &&
          _selected == selected &&
          (_draftRevisions[conversationId] ?? 0) == targetRevision &&
          _conversations.any(
            (conversation) => conversation.id == conversationId,
          );
      if (identical(_sharedText, pending)) {
        _invalidateSharedTextContext(discard: true);
      }
      if (!canPublish) return false;
      _selected = conversationId;
      _draft = pending.text;
      _draftRevisions[conversationId] = targetRevision + 1;
      unawaited(_clearAttachmentSelection());
      return true;
    } on _SharedTextInterrupted {
      return false;
    } catch (_) {
      if (_current(generation) && !saved) _shareNotice = '分享草稿保存失败';
      return false;
    } finally {
      if (_current(generation)) _busy = false;
      notifyListeners();
    }
  }

  @override
  String? get selectedConversationId => _selected;

  @override
  String draftFor(String conversationId) {
    if (_selected == conversationId) return _draft;
    return _controllersReady ? shell.draftFor(conversationId) : '';
  }

  @override
  List<ShellConversation> get conversations => !_controllersReady
      ? _conversations
      : [
          for (final conversation in _conversations)
            ShellConversation(
              id: conversation.id,
              title: conversation.title,
              preview: conversation.preview,
              unread: _unreadFor(conversation.id),
              kind: conversation.kind,
              ownerAccountId: conversation.ownerAccountId,
              lastActivityAt: _lastActivityFor(conversation),
              peer: _peerFor(conversation),
            ),
        ];

  /// The other account of a direct conversation the signed-in user is a
  /// member of, or null for a group, an unknown member pair or a chat that
  /// does not include this account.
  String? _peerAccountFor(String conversationId) {
    final String? owner = connectedAccountId;
    final Set<String>? members = _directConversationAccounts[conversationId];
    if (owner == null ||
        members == null ||
        members.length != 2 ||
        !members.contains(owner)) {
      return null;
    }
    return members.firstWhere((String id) => id != owner);
  }

  /// The identity shown for one direct conversation: the peer's account when
  /// the member pair is known, its opaque key, the default name this device
  /// read (an own AI's persona card name first, then its account name) and
  /// this device's private remark.
  ShellPeer? _peerFor(ShellConversation conversation) {
    if (conversation.kind != 'direct') return null;
    final String? peer = _peerAccountFor(conversation.id);
    final String key = peer != null
        ? _peerKey(peer)
        : _peerKeysByConversation[conversation.id] ?? '';
    if (peer == null && key.isEmpty) return null;
    String? ownAiName;
    for (final ShellOwnedAi ai in _ownAiAccounts) {
      if (ai.accountId == peer) ownAiName = ai.displayName;
    }
    return ShellPeer(
      accountId: peer,
      peerKey: key,
      defaultName: peer == null
          ? ownAiName ?? ''
          : _peerNames[peer] ?? ownAiName ?? '',
      remark: _peerRemarks[key] ?? '',
      isAi: ownAiName != null,
    );
  }

  /// An opaque, stable key for one (owner, peer) pair. Nothing in the account
  /// snapshot may carry another account's identity, so the private remark and
  /// the cached direct-chat row use this hash instead of the account id.
  String _peerKey(String accountId) {
    final String owner = connectedAccountId ?? '';
    return sha256.convert(utf8.encode('$owner/$accountId')).toString();
  }

  @override
  bool get conversationsLoaded => !authenticated || _conversationsLoaded;

  /// The cache is already pruned to the visible history floor, so every cached
  /// canonical row above the read position is genuinely unread. The read
  /// upper bound is the newest of this device's explicit read position and the
  /// host's account+conversation merged position (P2-01): another device's
  /// reading clears the badge here without marking this user as having read.
  /// Sync reception alone never advances either position. The user's own
  /// messages never badge, and outbox/dropped rows are not canonical messages.
  int _unreadFor(String conversationId) {
    final local = shell.readSeqFor(conversationId);
    final merged = shell.accountReadSeqFor(conversationId);
    final read = merged > local ? merged : local;
    final self = connectedAccountId;
    var count = 0;
    for (final message in shell.messagesFor(conversationId)) {
      if (message.seq > read && message.senderId != self) count++;
    }
    return count;
  }

  /// Newest known activity: the row's own time or the latest cached canonical
  /// message. Queued and dropped rows are not activity yet.
  DateTime? _lastActivityFor(ShellConversation conversation) {
    var latest = conversation.lastActivityAt;
    for (final message in shell.messagesFor(conversation.id)) {
      if (latest == null || message.sentAt.isAfter(latest)) {
        latest = message.sentAt;
      }
    }
    return latest;
  }

  @override
  List<ShellMessage> get messages {
    if (_selected == null) return [];
    final selected = _selected!;
    // A queued item is rendered from the outbox and a dropped one from the
    // failure list, so a local echo only shows while neither represents it.
    final queued = {for (final item in shell.outbox.items) item.clientMsgId};
    final dropped = {for (final drop in shell.dropped) drop.item.clientMsgId};
    final rows = <ShellMessage>[
      for (final message in shell.messagesFor(selected))
        _canonicalShellMessage(message),
      for (final echo in _optimisticSends)
        if (echo.conversationId == selected &&
            (echo.clientMsgId == null ||
                (!queued.contains(echo.clientMsgId) &&
                    !dropped.contains(echo.clientMsgId))))
          ShellMessage(
            id: echo.clientMsgId ?? echo.localId,
            text: _messageLabel(echo.kind, echo.body),
            outgoing: true,
            status: '发送中',
            pending: true,
            clientMsgId: echo.clientMsgId,
          ),
      for (final item in shell.outbox.items.where(
        (e) => e.conversationId == selected,
      ))
        ShellMessage(
          id: item.clientMsgId,
          text: _messageLabel(item.kind, item.body),
          outgoing: true,
          // An item that was already submitted is in flight, not waiting.
          status: item.attempts > 0 ? '发送中' : '等待补传',
          pending: true,
          clientMsgId: item.clientMsgId,
        ),
      for (final drop in shell.dropped.where(
        (e) =>
            e.item.conversationId == selected &&
            !_supersededDrops.contains(e) &&
            !queued.contains(e.item.clientMsgId),
      ))
        ShellMessage(
          id: drop.item.clientMsgId,
          text: _messageLabel(drop.item.kind, drop.item.body, fallback: ''),
          outgoing: true,
          status: '发送失败',
          retryable: true,
          clientMsgId: drop.item.clientMsgId,
        ),
      for (final attachment in _pendingAttachments.where(
        (e) => e.conversationId == selected,
      ))
        ShellMessage(
          id: attachment.localId,
          text: attachment.kind == 'image'
              ? '图片：${attachment.displayName}'
              : attachment.displayName,
          outgoing: true,
          status: attachment.failed ? '发送失败' : '等待补传',
        ),
      for (final draft in _aiReplyDrafts.values)
        if (draft.conversationId == selected) _aiDraftShellMessage(draft),
    ];
    // The chat list keys every row by its id, so one id must render once. A
    // queued attachment hands over to the outbox under its own local id, and a
    // failed hand-over checkpoint keeps the pending row beside that outbox row
    // until the next flush. The earlier row is the one the host will submit,
    // so later repeats of an id are dropped instead of reaching the list.
    final rendered = <String>{};
    return [
      for (final row in rows)
        if (rendered.add(row.id)) row,
    ];
  }

  /// One ephemeral AI reply preview row: waiting, streaming or failed.
  ShellMessage _aiDraftShellMessage(_AiReplyDraft draft) {
    final id = 'ai-draft-${draft.requestId}';
    if (draft.failed) {
      final reason = _aiReplyFailureReason(draft.failureCode);
      return ShellMessage(
        id: id,
        text: draft.text.isEmpty ? reason : draft.text,
        outgoing: false,
        status: draft.text.isEmpty ? '回复失败' : '回复失败：$reason',
        aiDraft: true,
        aiDraftFailed: true,
      );
    }
    return ShellMessage(
      id: id,
      text: draft.pending ? '…' : draft.text,
      outgoing: false,
      status: draft.pending ? 'AI 正在思考' : 'AI 正在回复',
      aiDraft: true,
    );
  }

  ShellMessage _canonicalShellMessage(MessageEventFrame message) {
    final recalled = message.body['recalled'] == true;
    final outgoing = message.senderId == connectedAccountId;
    final flash = !recalled && message.kind == MessageKind.flash;
    final flashBurned =
        flash && _locallyBurnedFlash.contains(message.messageId);
    final text = recalled
        ? '消息已撤回'
        : flash
        ? outgoing
              ? '闪照已发送'
              : flashBurned
              ? '闪照已销毁'
              : '闪照 · 点击查看一次'
        : _messageLabel(message.kind, message.body);
    final generated =
        !recalled &&
        message.kind == MessageKind.image &&
        message.body['generationId'] is String &&
        message.body['generated'] == true &&
        message.body['generatedLabel'] == '生成';
    return ShellMessage(
      id: message.messageId,
      text: text,
      outgoing: outgoing,
      attachmentId: !recalled && message.body['attachmentId'] is String
          ? message.body['attachmentId'] as String
          : null,
      attachmentName: recalled
          ? null
          : _attachmentName(message.kind, message.body),
      imageAttachment:
          message.kind == MessageKind.image &&
          message.body['attachmentId'] is String &&
          !recalled,
      fileAttachment:
          message.kind == MessageKind.file &&
          message.body['attachmentId'] is String &&
          !recalled,
      generated: generated,
      generatedLabel: generated ? '生成' : null,
      voiceAttachment: _voiceAttachmentOf(message) != null,
      senderOwnedAi: _isOwnAiSender(message.senderId),
      // Flash bytes never enter favorites, pins, reactions, search or any AI
      // context (C-2), so its row is never an operation source.
      favoriteEligible: !flash && _favoriteSource(message),
      operationEligible: !flash && _favoriteSource(message),
      copyText: _favoriteSource(message)
          ? _liveText(message.kind, message.body)
          : null,
      sentAt: message.sentAt,
      edited:
          !recalled &&
          shell.isMessageEdited(message.conversationId, message.messageId),
      recalled: recalled,
      viewOnce: flash,
      viewOnceOpenedLocal: flashBurned,
      transcript: flash ? null : _transcripts[message.messageId],
      transcriptPending: !flash && _transcribing.contains(message.messageId),
    );
  }

  static String? _liveText(MessageKind kind, Map<String, Object?> body) {
    if (kind != MessageKind.text || body['recalled'] == true) return null;
    if (body['attachmentId'] is String) return null;
    final text = body['text'];
    if (text is! String || text.trim().isEmpty) return null;
    return text;
  }

  static String? _attachmentName(MessageKind kind, Map<String, Object?> body) {
    if (kind != MessageKind.image && kind != MessageKind.file) return null;
    if (body['attachmentId'] is! String) return null;
    final name = body['name'];
    return name is String ? FileAttachmentContent.safeDisplayName(name) : null;
  }

  static String _messageLabel(
    MessageKind kind,
    Map<String, Object?> body, {
    String? fallback,
  }) {
    // A queued flash row only ever exposes the sent placeholder; the body's
    // attachment id is not content and the host keeps the real row authoritative.
    if (kind == MessageKind.flash) return '闪照已发送';
    final text = body['text'];
    if (text != null) return text.toString();
    final name = body['name'];
    if ((kind == MessageKind.image || kind == MessageKind.file) &&
        body['attachmentId'] is String &&
        name is String) {
      return FileAttachmentContent.safeDisplayName(name);
    }
    return fallback ?? '[${kind.wire}]';
  }

  @override
  Future<MessageImage?> openImageAttachment(String messageId) async {
    final conversationId = _selected;
    final sessionConnection = connection;
    final sessionShell = shell;
    if (conversationId == null ||
        sessionConnection == null ||
        _busy ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        !_online) {
      return null;
    }
    final generation = _generation;
    final epoch = _historySyncEpoch;
    bool current() =>
        _current(generation) &&
        generation == _generation &&
        epoch == _historySyncEpoch &&
        _selected == conversationId &&
        identical(connection, sessionConnection) &&
        identical(shell, sessionShell) &&
        authenticated &&
        !locked &&
        !_switching &&
        !_sessionRejected &&
        _online;
    final visible = sessionShell
        .messagesFor(conversationId)
        .any(
          (message) =>
              message.messageId == messageId &&
              message.kind == MessageKind.image &&
              message.body['attachmentId'] is String &&
              message.body['recalled'] != true,
        );
    if (!visible || !current()) return null;
    try {
      final image = await AttachmentApi(
        sessionConnection,
      ).readMessageImage(conversationId: conversationId, messageId: messageId);
      // A lock, switch or reconnect while the bytes were in flight discards
      // them instead of publishing a stale plaintext image.
      return current() ? image : null;
    } catch (_) {
      return null;
    }
  }

  // ---- Flash photos -------------------------------------------------------

  @override
  bool get supportsFlashPhoto => _androidVoicePlayback;

  @override
  Future<void> sendFlashPhoto() => _run(() async {
    final generation = _generation;
    final sessionConnection = connection;
    final sessionShell = shell;
    final conversationId = _selected;
    if (sessionConnection == null ||
        conversationId == null ||
        locked ||
        !authenticated ||
        _switching ||
        !_online ||
        !_conversations.any((row) => row.id == conversationId)) {
      throw const FormatException('闪照需要解锁并连接宿主后发送');
    }
    bool current() =>
        _current(generation) &&
        identical(connection, sessionConnection) &&
        identical(shell, sessionShell) &&
        _selected == conversationId &&
        authenticated &&
        !locked &&
        !_switching &&
        _online;
    final PickedAttachment? picked;
    try {
      picked = await native.pickAttachment('image');
    } catch (_) {
      throw const FormatException('无法选择图片，未发送闪照');
    }
    if (picked == null) return;
    try {
      if (!current()) return;
      final content = await FileAttachmentContent.load(
        picked.path,
        kind: 'image',
        displayName: FileAttachmentContent.safeDisplayName(picked.name),
        declaredMime: picked.mime,
      );
      if (!current()) return;
      final uploaded =
          await AttachmentSendFlow(
            AttachmentUploadApi(sessionConnection),
            abortOnFailure: true,
          ).upload(
            source: content,
            conversationId: conversationId,
            messageKind: MessageKind.flash,
            checkActive: () {
              if (!current()) throw const AttachmentSendCancelled();
            },
          );
      if (!current()) {
        await _deleteUnsentAttachment(sessionConnection, uploaded.attachmentId);
        return;
      }
      await sessionShell.enqueueDurable(
        conversationId,
        MessageKind.flash,
        {'attachmentId': uploaded.attachmentId},
        checkActive: () {
          if (!current()) throw const AttachmentSendCancelled();
        },
      );
      if (_current(generation) && _online && !locked) {
        await sessionShell.flush();
      }
    } on AttachmentSendCancelled {
      return;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('闪照发送未确认，请刷新会话后再试');
    } finally {
      await _releasePickedAttachment(picked);
    }
  });

  @override
  Future<FlashPhotoOpen?> openFlashPhoto(String messageId) async {
    final conversationId = _selected;
    final sessionConnection = connection;
    final sessionShell = shell;
    if (conversationId == null ||
        sessionConnection == null ||
        _busy ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        !_online) {
      return null;
    }
    final generation = _generation;
    final epoch = _historySyncEpoch;
    bool current() =>
        _current(generation) &&
        epoch == _historySyncEpoch &&
        _selected == conversationId &&
        identical(connection, sessionConnection) &&
        identical(shell, sessionShell) &&
        authenticated &&
        !locked &&
        !_switching &&
        !_sessionRejected &&
        _online;
    // Only a visible incoming flash row opens: the sender keeps a placeholder
    // and opening one's own row would burn it without ever showing content.
    final visible = sessionShell
        .messagesFor(conversationId)
        .any(
          (message) =>
              message.messageId == messageId &&
              message.kind == MessageKind.flash &&
              message.senderId != connectedAccountId &&
              message.body['attachmentId'] is String &&
              message.body['recalled'] != true &&
              !_locallyBurnedFlash.contains(messageId),
        );
    if (!visible || !current()) return null;
    try {
      final photo = await FlashPhotoApi(sessionConnection)
          .open(conversationId: conversationId, messageId: messageId);
      // A lock, switch or reconnect while bytes were in flight discards them.
      return current() ? photo : null;
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> consumeFlashPhoto(String messageId) async {
    // Burn locally first: the countdown ended and the row must never offer a
    // reopen, even when the consume request fails (the host prunes on sync).
    if (!_locallyBurnedFlash.add(messageId)) return;
    notifyListeners();
    final sessionConnection = connection;
    final conversationId = _conversationContaining(messageId) ?? _selected;
    if (sessionConnection == null ||
        conversationId == null ||
        !authenticated ||
        locked ||
        !_online) {
      return;
    }
    final generation = _generation;
    try {
      await FlashPhotoApi(sessionConnection)
          .consume(conversationId: conversationId, messageId: messageId);
    } catch (_) {
      // Honest local hide only; never resurrect content or retry automatically.
    }
    if (_current(generation) && identical(connection, sessionConnection)) {
      notifyListeners();
    }
  }

  String? _conversationContaining(String messageId) {
    for (final conversation in _conversations) {
      if (shell
          .messagesFor(conversation.id)
          .any((message) => message.messageId == messageId)) {
        return conversation.id;
      }
    }
    return null;
  }

  // ---- Voice recording and transcription ----------------------------------

  bool get _canRecordVoice =>
      _androidVoicePlayback &&
      !_disposed &&
      _controllersReady &&
      authenticated &&
      !locked &&
      !_switching &&
      _online &&
      !_busy;

  @override
  bool get supportsVoiceRecording => _androidVoicePlayback;

  @override
  bool get voiceRecording => _voiceRecording != null;

  @override
  Future<void> startVoiceRecording() async {
    if (!_canRecordVoice || _voiceRecording != null) return;
    final conversationId = _selected;
    if (conversationId == null ||
        !_conversations.any((row) => row.id == conversationId)) {
      _error = '请先选择一个会话再录制语音';
      notifyListeners();
      return;
    }
    final generation = _generation;
    final sessionConnection = connection;
    bool current() =>
        _canRecordVoice &&
        _current(generation) &&
        identical(connection, sessionConnection) &&
        _selected == conversationId;
    try {
      final started = await native.startVoiceRecording();
      if (!current()) {
        await native.cancelVoiceRecording();
        return;
      }
      if (!started) {
        _error = '未授予录音权限，无法录制语音';
        notifyListeners();
        return;
      }
      _voiceRecording = _VoiceRecording(
        generation: generation,
        connection: sessionConnection!,
        conversationId: conversationId,
        startedAt: DateTime.now(),
      );
      _voiceRecordingTimer?.cancel();
      _voiceRecordingTimer = Timer.periodic(
        const Duration(milliseconds: 500),
        (_) => _enforceVoiceRecordingCap(),
      );
      _error = null;
      notifyListeners();
    } catch (error) {
      if (_current(generation)) {
        _error = error.toString();
        notifyListeners();
      }
    }
  }

  void _enforceVoiceRecordingCap() {
    final recording = _voiceRecording;
    if (recording == null) {
      _voiceRecordingTimer?.cancel();
      _voiceRecordingTimer = null;
      return;
    }
    if (DateTime.now().difference(recording.startedAt) >=
        const Duration(milliseconds: VoiceClip.maxDurationMs)) {
      unawaited(stopVoiceRecording());
    }
  }

  @override
  Future<void> stopVoiceRecording() async {
    final recording = _voiceRecording;
    if (recording == null) return;
    _stopVoiceRecordingTimer();
    _voiceRecording = null;
    notifyListeners();
    bool current() =>
        // Deliberately excludes busy/recording flags: this runs inside `_run`,
        // which marks busy before the upload starts.
        _current(recording.generation) &&
        identical(connection, recording.connection) &&
        _selected == recording.conversationId &&
        authenticated &&
        !locked &&
        !_switching;
    final VoiceClip? clip;
    try {
      clip = await native.stopVoiceRecording();
    } catch (error) {
      if (current()) {
        _error = error.toString();
        notifyListeners();
      }
      return;
    }
    if (clip == null) {
      if (current()) {
        _error = '没有录到语音';
        notifyListeners();
      }
      return;
    }
    if (!current()) return;
    if (!_online) {
      _error = '宿主未连接，语音未发送';
      notifyListeners();
      return;
    }
    final confirmed = clip;
    await _run(() async {
      if (!current()) return;
      await _uploadVoiceClip(recording, confirmed);
    });
  }

  Future<void> _uploadVoiceClip(
    _VoiceRecording recording,
    VoiceClip clip,
  ) async {
    final sessionConnection = recording.connection;
    final sessionShell = shell;
    bool current() =>
        _current(recording.generation) &&
        identical(connection, sessionConnection) &&
        identical(shell, sessionShell) &&
        _selected == recording.conversationId &&
        authenticated &&
        !locked &&
        !_switching &&
        _online;
    void checkActive() {
      if (!current()) throw const AttachmentSendCancelled();
    }

    final AttachmentSendResult uploaded;
    try {
      uploaded =
          await AttachmentSendFlow(
            AttachmentUploadApi(sessionConnection),
            abortOnFailure: true,
          ).upload(
            source: InjectedBytesContent(
              kind: 'voice',
              mime: MessageVoice.wavMime,
              sha256: sha256.convert(clip.bytes).toString(),
              bytes: clip.bytes,
            ),
            conversationId: recording.conversationId,
            messageKind: MessageKind.audio,
            checkActive: checkActive,
          );
    } on AttachmentSendCancelled {
      return;
    } catch (_) {
      throw const FormatException('语音上传失败，未发送消息');
    }
    if (!current()) {
      await _deleteUnsentAttachment(sessionConnection, uploaded.attachmentId);
      return;
    }
    try {
      await sessionShell.enqueueDurable(
        recording.conversationId,
        MessageKind.audio,
        {'attachmentId': uploaded.attachmentId, 'durationMs': clip.durationMs},
        checkActive: checkActive,
      );
    } catch (error) {
      await _deleteUnsentAttachment(sessionConnection, uploaded.attachmentId);
      if (error is AttachmentSendCancelled) return;
      throw const FormatException('语音消息保存失败，请重试');
    }
    if (_current(recording.generation) && _online && !locked) {
      await sessionShell.flush();
    }
  }

  @override
  Future<void> cancelVoiceRecording() async {
    final recording = _voiceRecording;
    _stopVoiceRecordingTimer();
    _voiceRecording = null;
    if (recording != null) notifyListeners();
    try {
      await native.cancelVoiceRecording();
    } catch (_) {
      // Releasing the microphone is the platform's job; never surface a path.
    }
  }

  void _stopVoiceRecordingTimer() {
    _voiceRecordingTimer?.cancel();
    _voiceRecordingTimer = null;
  }

  /// Drops any running recording and its timer without waiting for the channel.
  void _discardVoiceRecording() {
    final recording = _voiceRecording;
    _stopVoiceRecordingTimer();
    _voiceRecording = null;
    if (recording != null) {
      unawaited(native.cancelVoiceRecording().catchError((_) {}));
    }
  }

  void _discardFlashTranscriptState() {
    _locallyBurnedFlash.clear();
    _transcripts.clear();
    _transcribing.clear();
  }

  @override
  Future<String?> transcribeVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
  }) async {
    final conversationId = _selected;
    final sessionConnection = connection;
    final sessionShell = shell;
    if (conversationId == null ||
        sessionConnection == null ||
        _disposed ||
        !_controllersReady ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        !_online ||
        _busy ||
        !viewIsCurrent()) {
      return null;
    }
    final existing = _transcripts[messageId];
    if (existing != null) return existing;
    if (_visibleVoiceAttachment(conversationId, messageId) == null ||
        !_transcribing.add(messageId)) {
      return null;
    }
    final generation = _generation;
    final epoch = _historySyncEpoch;
    bool current() =>
        _current(generation) &&
        epoch == _historySyncEpoch &&
        _selected == conversationId &&
        identical(connection, sessionConnection) &&
        identical(shell, sessionShell) &&
        authenticated &&
        !locked &&
        !_switching &&
        _online &&
        viewIsCurrent();
    notifyListeners();
    try {
      final voice = await VoiceMessageApi(sessionConnection)
          .read(conversationId: conversationId, messageId: messageId);
      if (!current()) return null;
      // The ASR contract accepts WAV/PCM only; legacy M4A rows stay playable
      // but honestly report that transcription is unavailable.
      if (voice.mime != MessageVoice.wavMime) return null;
      final result = await VoiceTranscriptionApi(sessionConnection)
          .transcribe(bytes: voice.bytes);
      if (!current()) return null;
      _transcripts[messageId] = result.text;
      return result.text;
    } catch (_) {
      return null;
    } finally {
      _transcribing.remove(messageId);
      if (_current(generation)) notifyListeners();
    }
  }

  // The synced cache has already applied the authorized history floor. A
  // present but malformed recall marker also fails closed for this write.
  static bool _favoriteSource(MessageEventFrame row) =>
      row.seq > 0 &&
      (!row.body.containsKey('recalled') || row.body['recalled'] == false);

  @override
  Object? get messageFavoriteContext {
    final transport = connection;
    final owner = connectedAccountId;
    final selected = _selected;
    if (_disposed ||
        !_controllersReady ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        transport == null ||
        owner == null ||
        selected == null ||
        !_conversations.any((row) => row.id == selected)) {
      return null;
    }
    return (
      owner,
      _generation,
      _historySyncEpoch,
      _favoriteSelectionRevision,
      transport,
      shell,
    );
  }

  @override
  bool hasSubmittedMessageFavorite(String messageId) =>
      messageFavoriteContext != null &&
      _submittedMessageFavorites.contains((_selected!, messageId));

  @override
  Future<FavoriteSaveOutcome> saveMessageFavorite({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async {
    final transport = connection;
    bool current() =>
        viewIsCurrent() &&
        messageFavoriteContext == expectedContext &&
        identical(transport, connection) &&
        _selected == conversationId &&
        shell
            .messagesFor(conversationId)
            .any(
              (row) =>
                  row.conversationId == conversationId &&
                  row.messageId == messageId &&
                  _favoriteSource(row),
            );

    // Keep the attempt spent even if the response never arrives. The host
    // does not deduplicate this POST and an interrupted request may commit.
    if (transport == null ||
        !_online ||
        _busy ||
        !current() ||
        !_submittedMessageFavorites.add((conversationId, messageId))) {
      return FavoriteSaveOutcome.cancelled;
    }
    final outcome = await FavoritesApi(transport)
        .saveMessage(conversationId: conversationId, messageId: messageId);
    return current() ? outcome : FavoriteSaveOutcome.cancelled;
  }

  @override
  ScheduledMessagesScope? scheduledMessagesScope(String conversationId) {
    final transport = connection;
    final context = messageOperationsContext;
    if (transport == null ||
        context == null ||
        _selected != conversationId ||
        !_online ||
        _busy ||
        !_conversations.any(
          (row) => row.id == conversationId && row.kind == 'group',
        )) {
      return null;
    }
    bool current() =>
        !_disposed &&
        identical(connection, transport) &&
        _selected == conversationId &&
        messageOperationsContext == context &&
        _online &&
        !_busy;
    return ScheduledMessagesScope(
      transport: transport,
      conversationId: conversationId,
      isCurrent: current,
      canContactHost: current,
    );
  }

  // Same authenticated, unlocked, visible selection as the favorite action.
  @override
  Object? get messageOperationsContext => messageFavoriteContext;

  @override
  bool get messageOperationsAvailable =>
      messageOperationsContext != null && _online && !_busy;

  @override
  bool get supportsChatPins => true;

  bool _currentPinView(String conversationId, Object expectedContext) =>
      _selected == conversationId &&
      messageOperationsContext == expectedContext;

  @override
  Future<ChatPinsRead> readChatPins({
    required String conversationId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
    HostReadCancellation? cancellation,
  }) async {
    final transport = connection;
    bool current() =>
        identical(connection, transport) &&
        _online &&
        _currentPinView(conversationId, expectedContext) &&
        viewIsCurrent();
    if (transport == null || !current()) return const ChatPinsUnavailable();
    final result = await ChatPinsApi(transport)
        .read(conversationId, cancellation: cancellation);
    if (result is! ChatPinsLoaded || !current()) {
      return const ChatPinsUnavailable();
    }
    // Pin metadata may precede the joined-history floor (older hosts), name a
    // tombstone, or refer to a row this device hasn't synced. Only current
    // visible canonical rows may leave this runtime boundary.
    final visible = {
      for (final row in shell.messagesFor(conversationId))
        if (_favoriteSource(row)) row.messageId,
    };
    return ChatPinsLoaded(result.ids.where(visible.contains));
  }

  @override
  Future<ChatPinWrite> setMessagePinned({
    required String conversationId,
    required String messageId,
    required bool pinned,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async {
    final transport = connection;
    bool current() =>
        identical(connection, transport) &&
        _currentPinView(conversationId, expectedContext) &&
        viewIsCurrent();
    if (transport == null || !messageOperationsAvailable || !current()) {
      return ChatPinWrite.cancelled;
    }
    bool visible() => shell
        .messagesFor(conversationId)
        .any((row) => row.messageId == messageId && _favoriteSource(row));
    if (!visible()) return ChatPinWrite.cancelled;
    // Pins are shared by the conversation. Author/pinner IDs are not proof
    // of permission; the host applies canPost and the source visibility rule.
    final key = (shell, conversationId, messageId);
    if (!_messageWrites.add(key)) return ChatPinWrite.cancelled;
    try {
      final result = await ChatPinsApi(transport)
          .setPinned(conversationId, messageId, pinned: pinned);
      return current() && visible() ? result : ChatPinWrite.cancelled;
    } finally {
      _messageWrites.remove(key);
    }
  }

  @override
  bool get supportsMessageReactions => true;

  bool _currentReactionMessage(
    HostConnection transport,
    String conversationId,
    String messageId,
    Object expectedContext,
    bool Function() viewIsCurrent,
  ) =>
      identical(connection, transport) &&
      _online &&
      _selected == conversationId &&
      messageOperationsContext == expectedContext &&
      viewIsCurrent() &&
      shell
          .messagesFor(conversationId)
          .any(
            (row) =>
                row.conversationId == conversationId &&
                row.messageId == messageId &&
                _favoriteSource(row),
          );

  @override
  Future<ReactionRead> readMessageReactions({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
    HostReadCancellation? cancellation,
  }) async {
    final transport = connection;
    final owner = connectedAccountId;
    bool current() =>
        transport != null &&
        _currentReactionMessage(
          transport,
          conversationId,
          messageId,
          expectedContext,
          viewIsCurrent,
        );
    if (owner == null || !current()) return const ReactionsUnavailable();
    final result = await MessageReactionsApi(transport!).read(
      conversationId,
      messageId,
      ownAccountId: owner,
      cancellation: cancellation,
    );
    return current() ? result : const ReactionsUnavailable();
  }

  @override
  Future<ReactionWrite> toggleMessageReaction({
    required String conversationId,
    required String messageId,
    required ChatReaction choice,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async {
    final transport = connection;
    bool current() =>
        transport != null &&
        _currentReactionMessage(
          transport,
          conversationId,
          messageId,
          expectedContext,
          viewIsCurrent,
        );
    if (!messageOperationsAvailable || !current()) {
      return const ReactionCancelled();
    }
    final key = (shell, conversationId, messageId);
    if (!_messageWrites.add(key)) return const ReactionCancelled();
    try {
      final result = await MessageReactionsApi(transport!)
          .toggle(conversationId, messageId, choice);
      return current() ? result : const ReactionCancelled();
    } finally {
      _messageWrites.remove(key);
    }
  }

  @override
  Future<MessageWriteOutcome> editMessage({
    required String conversationId,
    required String messageId,
    required String expectedText,
    required String text,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) => _mutateOwnMessage(
    conversationId: conversationId,
    messageId: messageId,
    expectedContext: expectedContext,
    viewIsCurrent: viewIsCurrent,
    edit: (expectedText: expectedText, text: text),
  );

  @override
  Future<MessageWriteOutcome> recallMessage({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) => _mutateOwnMessage(
    conversationId: conversationId,
    messageId: messageId,
    expectedContext: expectedContext,
    viewIsCurrent: viewIsCurrent,
  );

  Future<MessageWriteOutcome> _mutateOwnMessage({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
    ({String expectedText, String text})? edit,
  }) async {
    final transport = connection;
    bool currentView() =>
        viewIsCurrent() &&
        _selected == conversationId &&
        messageOperationsContext == expectedContext;
    if (transport == null || !messageOperationsAvailable || !currentView()) {
      return const MessageWriteCancelled();
    }
    final sessionShell = shell;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    bool currentSession() =>
        _canSync(generation, epoch) &&
        authenticated &&
        identical(shell, sessionShell) &&
        identical(connection, transport);
    final source = sessionShell
        .messagesFor(conversationId)
        .where((row) => row.messageId == messageId)
        .firstOrNull;
    if (source == null ||
        !_favoriteSource(source) ||
        source.senderId != connectedAccountId) {
      return const MessageWriteRejected();
    }
    if (edit != null) {
      if (_liveText(source.kind, source.body) != edit.expectedText) {
        return const MessageWriteCancelled();
      }
    } else if (DateTime.now().difference(source.sentAt) >
        const Duration(hours: 24)) {
      return const MessageWriteRejected();
    }

    final key = (sessionShell, conversationId, messageId);
    if (_unconfirmedMessageWrites.contains(key)) {
      return const MessageWriteUnknown();
    }
    if (!_messageWrites.add(key)) return const MessageWriteCancelled();
    try {
      final api = MessageOperationsApi(transport);
      final result = edit == null
          ? await api.recallMessage(
              conversationId: conversationId,
              messageId: messageId,
            )
          : await api.editMessage(source: source, text: edit.text);
      if (!currentSession()) return const MessageWriteCancelled();
      final editAccepted = result is EditAccepted ? result : null;
      final body = switch (result) {
        EditAccepted(:final body) => body,
        MessageWriteAccepted() => const <String, Object?>{'recalled': true},
        _ => null,
      };
      if (body == null) {
        if (result is MessageWriteUnknown) _unconfirmedMessageWrites.add(key);
        return currentView() ? result : const MessageWriteCancelled();
      }
      try {
        await sessionShell.applyMessageRevisions(
          conversationId,
          [
            MessageEventFrame(
              id: source.id,
              at: source.at,
              conversationId: source.conversationId,
              seq: source.seq,
              messageId: source.messageId,
              senderId: source.senderId,
              kind: source.kind,
              body: body,
              sentAt: source.sentAt,
              revision: editAccepted?.revision ?? 0,
            ),
          ],
          markEdited: edit == null ? null : messageId,
          // 本机回执只证明自己这一行；修订游标必须由差集页整体推进，否则会
          // 跳过另一台设备在同一区间产生的、尚未合并的更高修订号。
          checkActive: () {
            if (!currentSession()) throw const _SyncInterrupted();
          },
        );
      } on _SyncInterrupted {
        return const MessageWriteCancelled();
      } catch (_) {
        if (!currentSession()) return const MessageWriteCancelled();
        _unconfirmedMessageWrites.add(key);
        return currentView()
            ? const MessageWriteUnknown()
            : const MessageWriteCancelled();
      }
      if (!currentSession()) return const MessageWriteCancelled();
      notifyListeners();
      return currentView()
          ? const MessageWriteAccepted()
          : const MessageWriteCancelled();
    } finally {
      _messageWrites.remove(key);
    }
  }

  @override
  bool get supportsVoicePlayback => _androidVoicePlayback;

  /// Read-aloud reuses the same single Android playback channel and additionally
  /// needs the host's local TTS + default speaker profile, which is read from the
  /// bounded vendor-status route. Unknown status never enables the control.
  @override
  bool get supportsAssistantVoice =>
      _androidVoicePlayback && _voiceVendorConfigured;

  @override
  String? get assistantVoiceNotice =>
      _androidVoicePlayback && _voiceVendorStatusRead && !_voiceVendorConfigured
      ? '本机语音合成未配置，朗读暂不可用；可继续用文字聊天。'
      : null;

  bool get _voiceForeground =>
      _androidVoicePlayback && _voiceNativeResumed && _voiceFlutterResumed;

  bool get _canReadVoice =>
      !_disposed &&
      _controllersReady &&
      authenticated &&
      !locked &&
      !_switching &&
      _online &&
      _voiceForeground;

  bool get _canPlayLocalVoiceBytes =>
      !_disposed &&
      _controllersReady &&
      authenticated &&
      !locked &&
      !_switching &&
      _voiceForeground;

  /// 当前宿主的 origin（通话/语音房的 WebSocket 连接用；未登录为 null）。
  Uri? get hostBase => _credentials?.host;

  /// 当前可用的短期访问 token（WebSocket 握手用；未登录为 null）。
  String? get accessToken => _credentials?.accessToken;

  /// 通话/群语音房音频：把宿主返回的有界 mp3/wav bytes 交给同一个原生播放槽。
  ///
  /// 不自动调用；调用方必须是用户显式操作或服务端下行后的显式播放。播放前
  /// 会拒绝与消息朗读并发，不写历史、不落盘。返回 false 表示未播放
  /// （平台不可用/前台不可用/字节非法/已有其它播放）。
  Future<bool> playVoiceBytes(Uint8List bytes) async {
    if (!_canPlayLocalVoiceBytes ||
        bytes.isEmpty ||
        bytes.length > 2 * 1024 * 1024) {
      return false;
    }
    if (_voiceAttempt?.active ?? false) return false;
    if (_voiceBytesActive) {
      stopVoiceBytes();
    }
    final epoch = _voiceForegroundEpoch;
    if (epoch == null) return false;
    final requestId = ++_nextVoiceRequestId;
    _voiceBytesRequestId = requestId;
    _voiceBytesActive = true;
    try {
      final started = await Future.any<bool>([
        native
            .playVoiceMessage(requestId: requestId, epoch: epoch, bytes: bytes)
            .timeout(const Duration(seconds: 12)),
        Future<void>.delayed(const Duration(seconds: 13)).then((_) => false),
      ]);
      if (_voiceBytesRequestId != requestId) return false;
      if (!started) _voiceBytesActive = false;
      return started;
    } catch (_) {
      if (_voiceBytesRequestId == requestId) _voiceBytesActive = false;
      return false;
    }
  }

  /// 停止当前一次性音频播放（通话/语音房在打断、结束、切后台、锁屏时调用）。
  void stopVoiceBytes() {
    final requestId = _voiceBytesRequestId;
    if (requestId == null || !_voiceBytesActive) return;
    _voiceBytesActive = false;
    _voiceBytesRequestId = null;
    native.stopVoiceMessage(requestId).ignore();
  }

  @override
  ShellVoicePlayback? get voicePlayback {
    final attempt = _currentVoiceAttempt(_VoiceKind.attachment);
    return attempt == null
        ? null
        : ShellVoicePlayback(attempt.messageId, attempt.phase);
  }

  @override
  ShellVoicePlayback? get assistantVoicePlayback {
    final attempt = _currentVoiceAttempt(_VoiceKind.assistant);
    return attempt == null
        ? null
        : ShellVoicePlayback(attempt.messageId, attempt.phase);
  }

  _VoiceAttempt? _currentVoiceAttempt(_VoiceKind kind) {
    final attempt = _voiceAttempt;
    return attempt == null || attempt.kind != kind || !_voiceIsCurrent(attempt)
        ? null
        : attempt;
  }

  static String? _voiceAttachmentOf(MessageEventFrame message) {
    final id = message.body['attachmentId'];
    return message.kind == MessageKind.audio &&
            message.body['recalled'] != true &&
            id is String &&
            id.isNotEmpty
        ? id
        : null;
  }

  String? _visibleVoiceAttachment(String conversationId, String messageId) {
    if (!_conversations.any((row) => row.id == conversationId)) return null;
    for (final row in shell.messagesFor(conversationId)) {
      if (row.messageId == messageId) return _voiceAttachmentOf(row);
    }
    return null;
  }

  /// Exact live plaintext of one visible canonical message sent by the current
  /// human's own AI in the owner-private chat, normalized to what the host
  /// accepts for read-aloud, or null. The text is re-read before every attempt
  /// and again on completion: an edit, recall, history floor or ownership
  /// change invalidates the pending reading.
  String? _visibleAssistantText(String conversationId, String messageId) {
    final owner = connectedAccountId;
    if (owner == null ||
        !_conversations.any((row) => row.id == conversationId)) {
      return null;
    }
    for (final row in shell.messagesFor(conversationId)) {
      if (row.messageId != messageId) continue;
      if (row.senderId == owner ||
          !_isOwnAiSender(row.senderId) ||
          !_favoriteSource(row)) {
        return null;
      }
      return normalizeAssistantVoiceText(_liveText(row.kind, row.body));
    }
    return null;
  }

  bool _voiceIsCurrent(_VoiceAttempt attempt) {
    if (!identical(_voiceAttempt, attempt) ||
        !_canReadVoice ||
        !_current(attempt.generation) ||
        _voiceForegroundEpoch != attempt.epoch ||
        !identical(connection, attempt.connection) ||
        !identical(shell, attempt.shell) ||
        _selected != attempt.conversationId ||
        !attempt.viewIsCurrent()) {
      return false;
    }
    return switch (attempt.kind) {
      _VoiceKind.attachment =>
        _visibleVoiceAttachment(attempt.conversationId, attempt.messageId) ==
            attempt.attachmentId,
      _VoiceKind.assistant =>
        _visibleAssistantText(attempt.conversationId, attempt.messageId) ==
            attempt.text,
    };
  }

  @override
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    final conversation = _selected;
    final transport = connection;
    final epoch = _voiceForegroundEpoch;
    if (!_canReadVoice ||
        _busy ||
        (_voiceAttempt?.active ?? false) ||
        conversation == null ||
        transport == null ||
        epoch == null ||
        !viewIsCurrent()) {
      return;
    }
    final attachment = _visibleVoiceAttachment(conversation, messageId);
    if (attachment == null) return;
    final attempt = _VoiceAttempt(
      kind: _VoiceKind.attachment,
      requestId: ++_nextVoiceRequestId,
      epoch: epoch,
      generation: _generation,
      connection: transport,
      shell: shell,
      conversationId: conversation,
      messageId: messageId,
      attachmentId: attachment,
      viewIsCurrent: viewIsCurrent,
    );
    return _startVoiceAttempt(attempt, () async {
      final voice = await VoiceMessageApi(transport).read(
        conversationId: conversation,
        messageId: messageId,
        cancellation: attempt.read,
      );
      return voice.bytes;
    }, waitForView: waitForView);
  }

  @override
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {
    final conversation = _selected;
    final transport = connection;
    final epoch = _voiceForegroundEpoch;
    if (!_canReadVoice ||
        !_voiceVendorConfigured ||
        _busy ||
        (_voiceAttempt?.active ?? false) ||
        conversation == null ||
        transport == null ||
        epoch == null ||
        !viewIsCurrent()) {
      return;
    }
    final text = _visibleAssistantText(conversation, messageId);
    if (text == null) return;
    final attempt = _VoiceAttempt(
      kind: _VoiceKind.assistant,
      requestId: ++_nextVoiceRequestId,
      epoch: epoch,
      generation: _generation,
      connection: transport,
      shell: shell,
      conversationId: conversation,
      messageId: messageId,
      text: text,
      viewIsCurrent: viewIsCurrent,
    );
    return _startVoiceAttempt(attempt, () async {
      final speech = await VoiceApi(transport).speakForConversation(
        conversation,
        text: text,
        retryAuthentication: false,
        cancellation: attempt.read,
      );
      return speech.bytes;
    }, waitForView: waitForView);
  }

  /// One explicit playback attempt over the single shared slot: fetch bounded
  /// bytes, wait for the pane's frame barrier, then hand them to the native
  /// player. Every await re-checks that this exact attempt is still current.
  Future<void> _startVoiceAttempt(
    _VoiceAttempt attempt,
    Future<Uint8List> Function() fetch, {
    Future<void> Function()? waitForView,
  }) async {
    _voiceAttempt = attempt;
    notifyListeners();
    if (!_voiceIsCurrent(attempt)) return;
    try {
      final bytes = await fetch();
      if (!_voiceIsCurrent(attempt)) return;
      // A shell tab/back change may have scheduled a rebuild but not yet
      // removed this pane. Wait for that frame before handing bytes to Android.
      if (waitForView != null) {
        await Future.any<void>([waitForView(), attempt.stopped.future]);
      }
      if (!_voiceIsCurrent(attempt)) return;
      attempt.nativeStarted = true;
      final started = await Future.any<bool>([
        native
            .playVoiceMessage(
              requestId: attempt.requestId,
              epoch: attempt.epoch,
              bytes: bytes,
            )
            .timeout(const Duration(seconds: 12)),
        attempt.stopped.future.then((_) => false),
      ]);
      if (!_voiceIsCurrent(attempt) || !attempt.active) return;
      if (!started) {
        _setVoiceFailure(attempt, ShellVoicePhase.unavailable);
      } else {
        attempt.phase = ShellVoicePhase.playing;
        notifyListeners();
      }
    } catch (error) {
      if (!_voiceIsCurrent(attempt) || !attempt.active) return;
      final denied =
          error is HostRequestException &&
          const {
            FailureCode.unauthenticated,
            FailureCode.forbidden,
            FailureCode.notFound,
          }.contains(error.failure.code);
      _setVoiceFailure(
        attempt,
        denied ? ShellVoicePhase.denied : ShellVoicePhase.unavailable,
      );
    } finally {
      if (identical(_voiceAttempt, attempt) && !_voiceIsCurrent(attempt)) {
        _discardVoice();
        notifyListeners();
      }
    }
  }

  void _setVoiceFailure(_VoiceAttempt attempt, ShellVoicePhase phase) {
    _stopNativeVoice(attempt);
    attempt.phase = phase;
    notifyListeners();
  }

  void _stopNativeVoice(_VoiceAttempt attempt) {
    if (!attempt.nativeStarted) return;
    attempt.nativeStarted = false;
    native.stopVoiceMessage(attempt.requestId).ignore();
  }

  bool _discardVoice() {
    stopVoiceBytes();
    final attempt = _voiceAttempt;
    if (attempt == null) return false;
    _voiceAttempt = null;
    attempt.read.cancel();
    attempt.stopped.complete();
    _stopNativeVoice(attempt);
    return true;
  }

  @override
  void stopVoicePlayback({bool Function()? viewIsCurrent}) {
    if (viewIsCurrent != null &&
        !identical(viewIsCurrent, _voiceAttempt?.viewIsCurrent)) {
      return;
    }
    if (_discardVoice()) {
      // A pane can stop during Flutter's build/disposal pass.
      scheduleMicrotask(notifyListeners);
    }
  }

  @override
  void stopAssistantVoice({bool Function()? viewIsCurrent}) {
    if (_voiceAttempt?.kind != _VoiceKind.assistant) return;
    stopVoicePlayback(viewIsCurrent: viewIsCurrent);
  }

  void _setNativeVoiceForeground(Object? epoch, Object? resumed) {
    if (epoch is! int || epoch < 0 || resumed is! bool) return;
    final before = _voiceForegroundEpoch;
    if (before != null && epoch <= before) return;
    _voiceForegroundEpoch = epoch;
    _voiceNativeResumed = resumed;
    if (_discardVoice()) notifyListeners();
  }

  void _finishNativeVoice(Object? requestId, Object? failed) {
    if (requestId is int && requestId == _voiceBytesRequestId) {
      _voiceBytesActive = false;
      _voiceBytesRequestId = null;
      return;
    }
    final attempt = _voiceAttempt;
    if (attempt == null ||
        !attempt.nativeStarted ||
        requestId != attempt.requestId ||
        failed is! bool) {
      return;
    }
    attempt.nativeStarted = false;
    if (failed && _voiceIsCurrent(attempt)) {
      attempt.phase = ShellVoicePhase.unavailable;
    } else {
      _discardVoice();
    }
    notifyListeners();
  }

  @override
  int get queuedCount => _controllersReady
      ? shell.outbox.items.length + _pendingAttachments.length
      : 0;

  /// Only the sends that are still waiting for the network. An item that was
  /// already submitted is in flight, so it must not read as an offline queue.
  @override
  int get queuedWaitingCount => _controllersReady
      ? shell.outbox.items.where((item) => item.attempts == 0).length +
            _pendingAttachments.length
      : 0;
  @override
  String get draft => _draft;
  @override
  bool get aiConsentGranted =>
      _selected != null &&
      !consent.requiresConsent(_selected!, MessageKind.image, isAi: true);
  @override
  bool get appLockEnabled => _controllersReady && appLock.enabled;
  @override
  bool get hideNotificationBody =>
      _controllersReady && appLock.hideNotificationBody;

  /// Device-level 「Agent 通知」 preference (default on). When off, task-channel
  /// intents (source `scheduled`/`agent`) never post a system notification;
  /// they are recorded for the Agent task page instead.
  @override
  bool get agentNotificationsEnabled =>
      preferences['agentNotificationsEnabled'] != false;

  /// Task-channel intents routed to the Agent task page while Agent
  /// notifications are off (newest first, bounded). This is the handoff
  /// surface for the Agent task pages; switching the preference back on never
  /// replays them as system notifications.
  List<NotificationIntent> get taskPageNotifications =>
      _notificationCenter.taskPageIntents;

  /// R3/N1: the last published notification open request (a consumed tap).
  /// The shell navigates to the tapped conversation and the chat pane locates
  /// the tapped message; each revision is consumed once.
  @override
  NotificationOpenRequest? get notificationOpenRequest =>
      _notificationOpenRequest;

  /// R3/M4: the current locate phase for the active locate request (search hit
  /// or notification tap). [MessageLocatePhase.idle] when no locate is active.
  MessageLocatePhase get messageLocatePhase =>
      _locate?.phase ?? MessageLocatePhase.idle;

  /// Conversation of the active locate request, or null when idle.
  String? get messageLocateConversationId => _locate?.conversationId;

  /// Target sequence of the active locate request, or 0 when idle.
  int get messageLocateSeq => _locate?.seq ?? 0;

  /// R3/M4: unified locate entry for search hits and notification taps.
  ///
  /// With a usable target ([messageId] and [seq] >= 1) it opens
  /// [conversationId] and publishes the same [NotificationOpenRequest] a
  /// consumed notification tap uses, so the shell navigates to the chat and
  /// the chat pane performs the three-state locate (locating -> shown /
  /// unavailable). Read advancement is paused until the chat pane reports the
  /// target as actually displayed; only then is the read committed through
  /// [seq], and the ceiling holds until the chat really reaches the newest
  /// edge.
  ///
  /// Without a usable target ([seq] < 1, e.g. a favorite hit whose original
  /// message has no seq) it only opens the conversation and publishes a
  /// conversation-only open request: no locate state, no read ceiling.
  ///
  /// Returns false when the session cannot open it right now (locked, signed
  /// out, switching, or the conversation is not in the list) or the arguments
  /// are invalid (empty [messageId] with a positive [seq], or a negative
  /// [seq]); the caller must report that honestly and nothing is marked read.
  Future<bool> openSearchHit({
    required String conversationId,
    required String messageId,
    required int seq,
  }) async {
    if (_disposed ||
        !_controllersReady ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected) {
      return false;
    }
    if (conversationId.isEmpty || seq < 0) return false;
    if (seq >= 1 && messageId.isEmpty) return false;
    if (!_conversations.any((row) => row.id == conversationId)) return false;
    if (seq >= 1) {
      _beginLocate(
        conversationId: conversationId,
        messageId: messageId,
        seq: seq,
      );
    } else {
      // No usable locate target: a conversation-only open.
      _publishConversationOpen(conversationId, messageId: messageId);
    }
    await selectConversation(conversationId);
    notifyListeners();
    return true;
  }

  /// R3/M4: opens a search hit that is a conversation, WITHOUT any locate
  /// target (the M4-1 conversation domain). It publishes the same navigation
  /// [NotificationOpenRequest] as [openSearchHit] minus the locate, so the
  /// shell opens the chat with no read ceiling: any earlier locate state is
  /// cleared and the ordinary visible-read rules apply.
  ///
  /// Returns false when the session cannot open it right now (locked, signed
  /// out, switching), or [conversationId] is empty / not a valid conversation
  /// id / not in the conversation list; nothing is selected or marked read.
  Future<bool> openSearchConversation({required String conversationId}) async {
    if (_disposed ||
        !_controllersReady ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected) {
      return false;
    }
    if (conversationId.isEmpty) return false;
    try {
      ConversationId.parse(conversationId);
    } on FormatException {
      return false;
    }
    if (!_conversations.any((row) => row.id == conversationId)) return false;
    _publishConversationOpen(conversationId);
    await selectConversation(conversationId);
    notifyListeners();
    return true;
  }

  /// R3/A3: jump from "我的附件" to a message source.
  ///
  /// When the target row is already in the loaded window, reuse M4's stated
  /// locate ([openSearchHit]) so the chat scrolls to and highlights it. When it
  /// is not loaded, only open the source conversation ([openSearchConversation])
  /// and report that no specific message was located — never claim a locate
  /// that did not happen. Returns whether the conversation opened and whether
  /// a locate was initiated; false/false when the session cannot navigate now.
  Future<({bool opened, bool located})> openContentRefMessageSource({
    required String conversationId,
    required String messageId,
  }) async {
    if (_disposed ||
        !_controllersReady ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected) {
      return (opened: false, located: false);
    }
    if (conversationId.isEmpty || messageId.isEmpty) {
      return (opened: false, located: false);
    }
    if (!_conversations.any((row) => row.id == conversationId)) {
      return (opened: false, located: false);
    }
    int? seq;
    for (final row in shell.messagesFor(conversationId)) {
      if (row.messageId == messageId && row.seq >= 1) {
        seq = row.seq;
        break;
      }
    }
    final targetSeq = seq;
    if (targetSeq != null) {
      final opened = await openSearchHit(
        conversationId: conversationId,
        messageId: messageId,
        seq: targetSeq,
      );
      return (opened: opened, located: opened);
    }
    final opened = await openSearchConversation(conversationId: conversationId);
    return (opened: opened, located: false);
  }

  /// Publishes a conversation-only open request (no locate target) and ends
  /// any active locate: a deliberate conversation open is a genuinely new
  /// request, so no previous read ceiling/phase may survive it.
  void _publishConversationOpen(
    String conversationId, {
    String messageId = '',
  }) {
    _clearLocate();
    final revision = ++_notificationOpenRevision;
    _notificationOpenRequest = NotificationOpenRequest(
      conversationId: conversationId,
      revision: revision,
      messageId: messageId,
    );
  }

  /// Starts (or replaces) the single active locate and publishes its open
  /// request. The previous read ceiling/phase never survives a new locate.
  void _beginLocate({
    required String conversationId,
    required String messageId,
    required int seq,
  }) {
    final revision = ++_notificationOpenRevision;
    _locate = _LocateSession(
      conversationId: conversationId,
      messageId: messageId,
      seq: seq,
      revision: revision,
    );
    _notificationOpenRequest = NotificationOpenRequest(
      conversationId: conversationId,
      revision: revision,
      messageId: messageId,
      seq: seq,
    );
  }

  void _clearLocate() {
    _locate = null;
  }

  /// R3/M4: the chat pane really displayed the locate target.
  ///
  /// Only now is the read committed through the target sequence (not the
  /// head); the ceiling stays at [seq] for messages that arrive later until
  /// [chatReachedNewestEdge]. A stale revision/message is ignored, and a
  /// target already reported as shown is idempotent.
  @override
  void chatLocatedTarget(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {
    final locate = _locate;
    if (locate == null ||
        locate.conversationId != conversationId ||
        locate.messageId != messageId ||
        locate.seq != seq ||
        locate.revision != revision) {
      return;
    }
    if (locate.phase == MessageLocatePhase.shown ||
        locate.phase == MessageLocatePhase.unavailable) {
      return;
    }
    locate.phase = MessageLocatePhase.shown;
    notifyListeners();
    unawaited(_markConversationRead(conversationId, throughSeq: seq));
  }

  /// R3/M4: the locate target cannot be shown (still missing after the bounded
  /// history load, or recalled/deleted). The previous read position is kept:
  /// nothing is marked read and the paused state stays until the chat really
  /// reaches the newest edge or the locate/session changes.
  @override
  void chatLocateFailed(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {
    final locate = _locate;
    if (locate == null ||
        locate.conversationId != conversationId ||
        locate.messageId != messageId ||
        locate.seq != seq ||
        locate.revision != revision) {
      return;
    }
    // A target that was really shown never becomes unavailable afterwards.
    if (locate.phase == MessageLocatePhase.shown ||
        locate.phase == MessageLocatePhase.unavailable) {
      return;
    }
    locate.phase = MessageLocatePhase.unavailable;
    notifyListeners();
  }

  /// R3/N1: the chat pane reached the newest edge, so a read ceiling/phase set
  /// while locating or after a failed locate is released and the read may
  /// advance to head (only while the chat is actually on screen).
  @override
  void chatReachedNewestEdge(String conversationId) {
    final locate = _locate;
    if (locate == null || locate.conversationId != conversationId) return;
    _clearLocate();
    unawaited(_advanceVisibleRead(conversationId));
  }

  /// R3/M4: bounded history load the chat pane runs before declaring a locate
  /// target unavailable.
  ///
  /// 1. If [seq] is beyond the local sync cursor, first runs the ordinary
  ///    differential sync for this conversation, bounded to the page that
  ///    contains [seq] (it never walks to head).
  /// 2. If the target row is still absent, reads the target row and one bounded
  ///    older context page around it from the host's visible history
  ///    (`fetchVisibleRows` enforces this account's visibility floor and flash
  ///    filtering) and merges only rows below the committed cursor via
  ///    `mergeBackfilledRows`; cached rows and newer revisions are never
  ///    replaced.
  ///
  /// Returns true only when the row is now in the cache. A conversation /
  /// account / connection switch, lock, offline state or any read failure
  /// returns false without advancing the read position or inventing a row.
  @override
  Future<bool> loadMessageHistoryAround({
    required String conversationId,
    required String messageId,
    required int seq,
  }) async {
    if (seq < 1 || conversationId.isEmpty || messageId.isEmpty) return false;
    if (_disposed ||
        !_controllersReady ||
        locked ||
        _switching ||
        _sessionRejected ||
        !authenticated ||
        !_online ||
        _selected != conversationId) {
      return false;
    }
    final transport = connection;
    if (transport == null) return false;
    if (!_conversations.any((row) => row.id == conversationId)) return false;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    final sessionShell = shell;
    bool current() =>
        _current(generation) &&
        _canSync(generation, epoch) &&
        identical(connection, transport) &&
        identical(shell, sessionShell) &&
        _selected == conversationId;
    bool cached() => sessionShell
        .messagesFor(conversationId)
        .any((row) => row.messageId == messageId && row.seq == seq);
    if (cached()) return true;
    // 1) Catch the cache up to at most the page containing [seq].
    if (sessionShell.lastSeqFor(conversationId) < seq) {
      try {
        await _syncConversation(
          transport,
          sessionShell,
          SyncRequestFrame(
            id: 'locate-${DateTime.now().microsecondsSinceEpoch}',
            at: DateTime.now().toUtc(),
            conversationId: conversationId,
            afterSeq: sessionShell.lastSeqFor(conversationId),
          ),
          generation,
          epoch,
          stopAtSeq: seq,
        );
      } catch (_) {
        // A failed read leaves the locate unavailable; nothing is advanced.
      }
      if (!current()) return false;
      if (cached()) {
        notifyListeners();
        return true;
      }
    }
    // 2) Bounded older context and the exact target row, below the cursor.
    const contextWindow = 100;
    final contextAfter = seq > contextWindow + 1 ? seq - contextWindow - 1 : 0;
    final rows = <MessageEventFrame>[];
    try {
      final context = await transport.fetchVisibleRows(
        conversationId,
        afterSeq: contextAfter,
        limit: seq - contextAfter,
      );
      if (!current()) return false;
      rows.addAll(context);
      // Hidden flash rows before the target can push it beyond the bounded
      // context page; after seq-1 the first visible row is the target only when
      // it is still visible to this account.
      if (!rows.any((row) => row.messageId == messageId && row.seq == seq)) {
        final exact = await transport.fetchVisibleRows(
          conversationId,
          afterSeq: seq - 1,
          limit: 1,
        );
        if (!current()) return false;
        rows.addAll(exact);
      }
    } catch (_) {
      return false;
    }
    if (rows.isEmpty) return false;
    try {
      await sessionShell.mergeBackfilledRows(
        conversationId,
        rows,
        checkActive: () {
          if (!current()) throw const _SyncInterrupted();
        },
      );
    } catch (_) {
      return false;
    }
    if (!current()) return false;
    if (cached()) notifyListeners();
    return cached();
  }

  /// The last Android notification permission this process observed. `null`
  /// until the platform reports it; an explicit `false` suppresses local posts.
  bool? get notificationPermission => _notificationPermission;

  @override
  bool get autoStart => preferences['autoStart'] == true;
  @override
  ThemeMode get themeMode =>
      ThemeMode.values
          .where((e) => e.name == preferences['theme'])
          .firstOrNull ??
      ThemeMode.system;
  @override
  double get fontScale => (preferences['fontScale'] as num? ?? 1).toDouble();
  @override
  JyPalettePreset get palettePreset =>
      JyPalettePreset.fromWire(preferences['appearancePalette']);
  @override
  Color? get customAccent {
    final Object? value = preferences['appearanceAccent'];
    final int? argb = switch (value) {
      int v => v,
      num v when v.isFinite && v >= 0 && v <= 0xFFFFFFFF => v.toInt(),
      _ => null,
    };
    return argb == null ? null : Color(argb);
  }

  @override
  bool get reduceMotion => preferences['reduceMotion'] == true;

  /// Device-level: the first-launch film plays once per install, so signing
  /// out never brings it back.
  @override
  bool get splashVideoSeen => preferences['splashVideoPlayed'] == true;
  @override
  Future<void> markSplashVideoSeen() =>
      _applyPreference('splashVideoPlayed', true);

  @override
  bool get allowInsecureHttp => preferences['allowInsecureHttp'] == true;
  @override
  Future<void> setAllowInsecureHttp(bool value) =>
      _applyPreference('allowInsecureHttp', value);

  // R3/A3: device-wide entry choice between the new "我的附件" list (default)
  // and the legacy read-only attachment list. Shared A1 visibility either way.
  // Missing/older values fall back to the new entry.
  @override
  bool get myAttachmentsNewEntry =>
      preferences['myAttachmentsNewEntry'] != false;
  @override
  Future<void> setMyAttachmentsNewEntry(bool value) =>
      _applyPreference('myAttachmentsNewEntry', value);

  // R3/W6: device-wide explicit 3D street quality tier (low/mid/high, default
  // high) and the opt-in 1 Hz capture switch. Both 3D entries read these and
  // always send adaptiveResolution:false; an invalid stored tier falls back to
  // high, like the page does.
  Street3DQuality get street3dQuality =>
      Street3DQuality.fromWire(preferences['street3dQuality']);
  Future<void> setStreet3DQuality(Street3DQuality value) =>
      _applyPreference('street3dQuality', value.wire);
  bool get street3dPerfCapture => preferences['street3dPerfCapture'] == true;
  Future<void> setStreet3dPerfCapture(bool value) =>
      _applyPreference('street3dPerfCapture', value);

  // Local-device profile customisation. The host has no profile/avatar API,
  // so these values are read only from the encrypted device settings and are
  // bounded again here in case a stored copy was hand-edited or outdated.
  @override
  String get profileDisplayName =>
      normalizeProfileDisplayName(preferences[profileDisplayNamePreferenceKey]);
  @override
  String get profileSignature =>
      normalizeProfileSignature(preferences[profileSignaturePreferenceKey]);
  @override
  String get profileAvatarStyle => normalizeProfileAvatarStyleId(
    preferences[profileAvatarStylePreferenceKey],
  );

  @override
  String? get roomPreview {
    final draft = _roomDraft;
    if (draft == null ||
        draft.generation != _generation ||
        draft.accountId != connectedAccountId) {
      return null;
    }
    return draft.preview;
  }

  Future<void> initialize() async {
    final generation = _generation;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _voiceFlutterResumed =
        lifecycle == null || lifecycle == AppLifecycleState.resumed;
    WidgetsBinding.instance.addObserver(this);
    _registerNativeHandler();
    try {
      final nativeState = await native.invoke<Object?>('initialize');
      if (!_current(generation)) return;
      if (nativeState is Map) {
        _androidNative = nativeState['platform'] == 'android';
        _androidVoicePlayback =
            _androidNative && nativeState['voicePlaybackEpoch'] is int;
        final notificationPermission = nativeState['notificationPermission'];
        if (notificationPermission is bool) {
          _notificationPermission = notificationPermission;
        }
        final notificationTarget = NotificationTapTarget.fromPlatformPayload(
          nativeState['notificationTarget'] ??
              nativeState['notificationConversationId'],
        );
        if (notificationTarget != null) {
          _pendingNotificationTarget = notificationTarget;
        }
        if (_androidVoicePlayback) {
          _setNativeVoiceForeground(
            nativeState['voicePlaybackEpoch'],
            nativeState['voicePlaybackResumed'],
          );
        }
        if (nativeState['pendingShare'] != null) {
          _acceptSharePayload(nativeState['pendingShare']);
        }
      }
      final directory = await native.invoke<String>('getDataDirectory');
      if (directory == null) throw const FileSystemException('本地目录不可用');
      _dataRoot = Directory(directory);
      _dataRootReady = true;
      // R3/N2: the receipt ledger lives under the app data directory; the push
      // adapter is chosen by platform and probed explicitly. Without a vendor
      // SDK it reports unavailable and no device binding is ever registered.
      _pushLedger = PushDeliveryLedger(_dataRoot);
      _pushBridge = PushNativeBridge();
      await _pushHintSubscription?.cancel();
      _pushChannel = createPushChannelAdapter(androidNative: _androidNative);
      _pushHintSubscription = _pushChannel.hints.listen(_onPushHint);
      unawaited(_pushChannel.initialize());
      // B2 slots share the same restored manager as the plugin center; restore
      // eagerly so composer/sidebar anchors work before visiting Settings.
      unawaited(pluginController.initialize());
      // App lock and presentation preferences are device-wide. Message state
      // and consent are isolated per authenticated host/account/device.
      _settingsStorage = await _openDeviceSettings();
      // Read the migrated preferences on this very first launch, before a
      // theme/font edit can replace them with an otherwise empty snapshot.
      final storedSettings = await _migrateSettings(
        await _settingsStorage.read() ?? const <String, Object?>{},
      );
      if (!_current(generation)) return;
      preferences =
          storedSettings['preferences'] as Map<String, Object?>? ?? {};
      _sanitizeProfilePreferences();
      _sanitizeAppearancePreferences();
      _notificationCenter.setAgentNotificationsEnabled(
        preferences['agentNotificationsEnabled'] != false,
      );
      appLock = _OwnAiEpochAppLock(
        persistence: _settingsStorage,
        auth: native,
        invalidate: () {
          _discardVoice();
          _invalidateOwnAiDirect();
          _invalidateSharedTextContext();
          if (appLock.enabled) _historySyncEpoch++;
          // Ephemeral recording/transcript state is discarded on every lock-
          // like event. The decrypted account caches are only dropped when a
          // lock is actually engaged: the unlock path rebuilds them, while a
          // background pass with the device lock disabled has no unlock screen
          // and would leave 动态/世界 without their account-scoped repository
          // on resume. That was the real-device D1 first-session failure (the
          // onboarding permission dialog paused the app).
          _discardVoiceRecording();
          _discardFlashTranscriptState();
          if (appLock.isLocked) _dropOfflineCaches();
        },
      );
      await appLock.initialize();
      final guest = await _prepareGuestSnapshot(generation);
      if (!_current(generation)) return;
      _publishSnapshot(guest);
      String? saved;
      if (!_earlyLogoutRequested) {
        try {
          saved = await native.invoke<String>('readSession');
        } on PlatformException {
          // The session's Keystore key is gone, so the saved session can never
          // be decrypted. Clear it and let the user log in again instead of
          // aborting startup and leaving the login page permanently blocked.
          saved = null;
          try {
            await native.invoke<void>('clearSession');
          } catch (_) {
            // Best effort: the next successful login overwrites the session.
          }
        }
      }
      if (_earlyLogoutRequested) {
        await native.invoke<void>('clearSession');
      }
      if (saved != null && !_earlyLogoutRequested) {
        try {
          final decoded = jsonDecode(saved);
          if (decoded is! Map<String, dynamic>) throw const FormatException();
          final credentials = ClientCredentials.fromJson(decoded);
          final snapshot = await AccountSnapshots(
            _dataRoot,
            vault: _localVault,
          ).open(credentials.host, credentials.accountId, credentials.deviceId);
          final prepared = await _prepareSnapshot(
            snapshot,
            credentials,
            generation,
          );
          if (!_current(generation)) {
            await prepared.transport?.close();
            return;
          }
          if (_earlyLogoutRequested) {
            await prepared.transport?.close();
            await native.invoke<void>('clearSession');
          } else {
            _credentials = credentials;
            _publishSnapshot(prepared);
            connection = _newConnection(credentials, generation);
            _onboarded = decoded['onboarded'] == true;
            _chatEntered = _chatEntered || _onboarded;
            await _restoreAndroidOwnAiDirectory(credentials, generation);
          }
        } on FormatException {
          // Old unscoped credentials are not paired with private legacy data.
          _error = '旧登录记录缺少账号或设备身份，请重新登录；本地旧数据保持不变';
        }
      }
      if (!_current(generation)) return;
      _initialSessionRestore = false;
      _earlyLogoutRequested = false;
      if (!authenticated) _invalidateSharedTextContext(discard: true);
      if (_earlyLockRequested) appLock.lock();
      // R3/G7: resolve host-bound vs local-only after the session-restore
      // decision, so a signed-in session is host-bound while no account / no
      // host config resolves local-only with the stable synthetic owner.
      await _loadOfficialRuntimeMode();
      if (!_current(generation)) return;
      _ready = true;
      if (connection != null && !locked) unawaited(_refresh());
      _startEventStream();
      unawaited(_applyPendingNotificationTarget());
      reconnect = Timer.periodic(const Duration(seconds: 15), (_) {
        if (!locked && connection != null && !_busy) unawaited(_refresh());
        // A stream that failed while the app was locked or backgrounded is
        // retried here; the periodic refresh keeps delivering meanwhile.
        _startEventStream();
      });
      // The slow refresh above covers every conversation; while the app is in
      // the foreground, read only the open conversation on a small timer so a
      // peer's message lands in about a second instead of waiting for the
      // whole cycle. Offline, locked, background and busy states skip it.
      _visibleSync = Timer.periodic(
        const Duration(milliseconds: 1200),
        (_) => unawaited(_syncVisibleConversation()),
      );
    } catch (_) {
      _diagnostics?.initializationFailed();
      _error = '启动失败：无法读取本地设置或登录记录，请检查存储后重试';
      _ready = true;
    }
    notifyListeners();
  }

  bool _current(int generation) => !_disposed && generation == _generation;

  @override
  void notifyListeners() {
    if (_disposed) return;
    final voice = _voiceAttempt;
    if (voice != null && !_voiceIsCurrent(voice)) _discardVoice();
    super.notifyListeners();
  }

  Future<ClientPersistence> _openDeviceSettings() => _openEncryptedOrPlain(
    File('${_dataRoot.path}/settings.json'),
    blobKey: 'device-settings',
  );

  Future<ClientPersistence> _openGuestSnapshot() => _openEncryptedOrPlain(
    File('${_dataRoot.path}/guest.json'),
    blobKey: 'guest-snapshot',
  );

  /// The guest snapshot only holds unauthenticated local state. If it is
  /// unreadable, rebuild it instead of leaving the login form visible while
  /// [connectHost] still rejects every attempt because controllers never
  /// became ready. Account snapshots and the app lock are never reset here.
  Future<_PreparedSnapshot> _prepareGuestSnapshot(int generation) async {
    final storage = await _openGuestSnapshot();
    try {
      return await _prepareSnapshot(storage, null, generation);
    } on FormatException {
      await storage.write(const <String, Object?>{});
      return await _prepareSnapshot(storage, null, generation);
    }
  }

  /// On Android the returned store is the Keystore vault; a pre-existing
  /// plaintext snapshot is migrated and deleted after the encrypted write
  /// succeeds. Other platforms keep the existing file adapter.
  Future<ClientPersistence> _openEncryptedOrPlain(
    File legacyFile, {
    required String blobKey,
  }) async {
    final vault = _localVault;
    if (vault == null) return FilePersistence(legacyFile);
    final secure = VaultClientPersistence(
      VaultBlobStore(vault),
      blobKey: blobKey,
    );
    final backup = File('${legacyFile.path}.bak');
    if (await legacyFile.exists() || await backup.exists()) {
      final plaintext = await FilePersistence(legacyFile).read();
      if (plaintext.isNotEmpty) await secure.write(plaintext);
      try {
        await legacyFile.delete();
      } on FileSystemException {
        // The encrypted copy exists; retry the cleanup on a later open.
      }
      try {
        await backup.delete();
      } on FileSystemException {
        // Same best-effort cleanup as above.
      }
    }
    return secure;
  }

  Future<Map<String, Object?>> _migrateSettings(
    Map<String, Object?> current,
  ) async {
    if (current.isNotEmpty) return current;
    final legacy = await FilePersistence(File('${_dataRoot.path}/client.json'))
        .read();
    final oldLock = legacy['appLock'];
    final oldPreferences = legacy['preferences'];
    final hasPin = await native.invoke<bool>('hasPin') ?? false;
    final settings = <String, Object?>{};
    if (oldLock is Map || hasPin) {
      settings['appLock'] = {
        'enabled': hasPin || (oldLock is Map && oldLock['enabled'] == true),
        'hideNotificationBody':
            hasPin ||
            (oldLock is Map && oldLock['hideNotificationBody'] == true),
      };
    }
    if (oldPreferences is Map) {
      settings['preferences'] = {
        if (oldPreferences['autoStart'] is bool)
          'autoStart': oldPreferences['autoStart'],
        if (ThemeMode.values.any(
          (mode) => mode.name == oldPreferences['theme'],
        ))
          'theme': oldPreferences['theme'],
        if (oldPreferences['fontScale'] is num &&
            (oldPreferences['fontScale'] as num).isFinite &&
            (oldPreferences['fontScale'] as num) >= 0.8 &&
            (oldPreferences['fontScale'] as num) <= 2)
          'fontScale': oldPreferences['fontScale'],
        if (oldPreferences['reduceMotion'] is bool)
          'reduceMotion': oldPreferences['reduceMotion'],
        if (JyPalettePreset.values.any(
          (preset) => preset.wire == oldPreferences['appearancePalette'],
        ))
          'appearancePalette': oldPreferences['appearancePalette'],
        if (oldPreferences['appearanceAccent'] is num &&
            (oldPreferences['appearanceAccent'] as num).isFinite &&
            (oldPreferences['appearanceAccent'] as num) >= 0 &&
            (oldPreferences['appearanceAccent'] as num) <= 0xFFFFFFFF)
          'appearanceAccent': (oldPreferences['appearanceAccent'] as num)
              .toInt(),
      };
    }
    await _settingsStorage.write(settings);
    return settings;
  }

  Future<T> _secureOperation<T>(Future<T> Function() action) {
    final operation = _secureTail.then((_) => action());
    _secureTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return operation;
  }

  Future<bool> _storeCredentials(
    ClientCredentials credentials,
    int generation, {
    required bool onboarded,
  }) => _secureOperation(() async {
    if (!_current(generation)) return false;
    await native.invoke<void>('storeSession', {
      'json': jsonEncode({...credentials.toJson(), 'onboarded': onboarded}),
    });
    return _current(generation);
  });

  HostConnection _newConnection(
    ClientCredentials credentials,
    int generation,
  ) => HostConnection(
    credentials.host,
    credentials.accessToken,
    onUnauthorized: () => _renewSession(generation),
  );

  Future<bool> _renewSession(int generation) {
    if (!_current(generation) || _credentials == null) {
      return Future.value(false);
    }
    final pending = _renewWork;
    if (pending != null) return pending;
    final work = _performRenewal(_credentials!, generation);
    _renewWork = work;
    return work.whenComplete(() {
      if (identical(_renewWork, work)) _renewWork = null;
    });
  }

  Future<bool> _performRenewal(
    ClientCredentials current,
    int generation,
  ) async {
    try {
      final pending = _pendingRenewal;
      final rotated =
          pending != null &&
              pending.generation == generation &&
              identical(pending.source, current)
          ? pending.rotated
          : await authenticator.refresh(current);
      if (!_current(generation) || !identical(_credentials, current)) {
        return false;
      }
      // The host already rotated its pair. Retain it in memory if protected
      // storage temporarily fails; refreshing the previous token cannot recover.
      _pendingRenewal = (
        generation: generation,
        source: current,
        rotated: rotated,
      );
      if (!await _storeCredentials(
        rotated,
        generation,
        onboarded: _onboarded,
      )) {
        return false;
      }
      if (!_current(generation) || !identical(_credentials, current)) {
        return false;
      }
      _credentials = rotated;
      _invalidateSharedTextContext();
      _pendingRenewal = null;
      connection?.updateAccessToken(rotated.accessToken);
      _submissionTransport?.updateAccessToken(rotated.accessToken);
      // The stream authenticated with the previous token; reconnect with the
      // rotated one instead of waiting for the host to close it.
      _stopEventStream();
      _startEventStream();
      return true;
    } catch (error) {
      if (_current(generation)) {
        if (error is HostRequestException &&
            error.failure.code == FailureCode.unauthenticated) {
          _sessionRejected = true;
          // R3/G7: a rejected session has no signed-in account; re-resolve so
          // the official runtime drops the host binding (local-only/noAccount).
          unawaited(_resolveOfficialRuntimeMode());
          _invalidateSharedTextContext(discard: true);
          _invalidateOwnAiDirect();
          _ownAiAccounts = [];
          _ownAiNotice = null;
          _resetVoiceVendorStatus();
          _dropOfflineSessions();
          _chatEntered = false;
        }
        _online = false;
        _error = '登录验证失败，请重新登录；待发送消息已保留';
        notifyListeners();
      }
      return false;
    }
  }

  Future<_PreparedSnapshot> _prepareSnapshot(
    ClientPersistence snapshot,
    ClientCredentials? credentials,
    int generation,
  ) async {
    final transport = credentials == null
        ? null
        : _newConnection(credentials, generation);
    late final ClientShellController next;
    next = ClientShellController(
      persistence: snapshot,
      submit: (item) async {
        if (transport == null || !_current(generation) || locked) {
          return const Err(Failure(FailureCode.unavailable, '离线'));
        }
        final result = await transport.submitMessage(
          OutboxSubmission(item.conversationId, {
            'clientMsgId': item.clientMsgId,
            'kind': item.kind.wire,
            'body': item.body,
          }),
        );
        // Keep the canonical row the host acknowledged, so the caller can merge
        // it without a second read. An acknowledgement without a usable row is
        // still an accepted send.
        final row = result.valueOrNull;
        if (row != null) _acknowledgedRows[item.clientMsgId] = row;
        if (result.isOk) return const Ok(null);
        return Err(result.failureOrNull!);
      },
      requestSync: (frame) async {
        if (transport != null) {
          await _syncConversation(
            transport,
            next,
            frame,
            generation,
            _historySyncEpoch,
          );
        }
      },
    );
    final nextConsent = ConversationConsentController(snapshot);
    try {
      await next.initialize();
      await nextConsent.initialize();
      final saved = await snapshot.read() ?? const <String, Object?>{};
      final cachedOwnAi = _decodeCachedOwnAi(saved['ownAiAccounts']);
      final peerDirectory = _decodePeerDirectory(
        saved['peerDirectory'],
        ownerAccountId: credentials?.accountId,
      );
      return _PreparedSnapshot(
        snapshot,
        next,
        nextConsent,
        transport,
        credentials != null && saved['chatEntered'] == true,
        _decodeCachedConversations(saved['conversations']),
        switch (saved['lastHostConversation']) {
          final String id when id.isNotEmpty && credentials != null => id,
          _ => null,
        },
        decodePendingAttachments(saved['pendingAttachments']),
        cachedOwnAi,
        _decodeStickyDirectMembers(
          saved['stickyDirectMembers'],
          ownerAccountId: credentials?.accountId,
          ownAiAccounts: cachedOwnAi,
        ),
        peerDirectory.names,
        peerDirectory.remarks,
      );
    } catch (_) {
      await transport?.close();
      rethrow;
    }
  }

  /// Reads the private peer names and remarks this account stored on this
  /// device. A malformed section, another owner or an unbounded value is
  /// dropped instead of failing startup; the next online read rewrites it.
  static ({Map<String, String> names, Map<String, String> remarks})
  _decodePeerDirectory(Object? raw, {required String? ownerAccountId}) {
    const empty = (names: <String, String>{}, remarks: <String, String>{});
    if (ownerAccountId == null ||
        raw is! Map ||
        raw['version'] != 1 ||
        raw['ownerAccountId'] != ownerAccountId) {
      return empty;
    }
    Map<String, String> read(
      Object? value,
      String Function(Object?) normalize,
    ) {
      if (value is! Map) return const <String, String>{};
      final result = <String, String>{};
      for (final MapEntry<Object?, Object?> entry in value.entries) {
        final Object? key = entry.key;
        if (key is! String || key.isEmpty) continue;
        final String name = normalize(entry.value);
        if (name.isNotEmpty) result[key] = name;
      }
      return Map<String, String>.unmodifiable(result);
    }

    return (
      names: read(raw['names'], normalizePeerName),
      remarks: read(raw['remarks'], normalizePeerRemark),
    );
  }

  /// Reads the device-local conversation list written by a previous online
  /// refresh. Unknown versions and malformed rows are ignored instead of
  /// failing startup; the next successful refresh replaces the cache.
  static List<ShellConversation> _decodeCachedConversations(Object? raw) {
    if (raw is! Map || raw['version'] != 1 || raw['items'] is! List) {
      return const <ShellConversation>[];
    }
    final rows = <ShellConversation>[];
    final seen = <String>{};
    for (final item in raw['items'] as List) {
      if (item is! Map) continue;
      final id = item['id'];
      final title = item['title'];
      if (id is! String || id.isEmpty) continue;
      if (title is! String || title.isEmpty) continue;
      if (!seen.add(id)) continue;
      final kind = item['kind'];
      final owner = item['ownerAccountId'];
      final lastActivity = item['lastActivityAt'];
      final peer = item['peerKey'];
      rows.add(
        ShellConversation(
          id: id,
          title: title,
          kind: kind is String && kind.isNotEmpty ? kind : 'unknown',
          ownerAccountId: owner is String && owner.isNotEmpty ? owner : null,
          lastActivityAt: lastActivity is String
              ? DateTime.tryParse(lastActivity)?.toUtc()
              : null,
          // Only the opaque peer key is restored here: the account snapshot
          // never carries another account's id. The name shown for it comes
          // from the restored peer directory (own-AI names only).
          peer: kind == 'direct' && peer is String && peer.isNotEmpty
              ? ShellPeer(peerKey: peer)
              : null,
        ),
      );
    }
    return rows;
  }

  /// Extracts the host's fixed member pair for each direct conversation. A row
  /// with missing/non-string participants is skipped: it can never prove an
  /// owner↔own-AI conversation and therefore never enables the sticky banner.
  static Map<String, Set<String>> _directAccountsById(List directs) {
    final result = <String, Set<String>>{};
    for (final row in directs) {
      if (row is! Map) continue;
      final id = row['id'];
      final low = row['accountLow'];
      final high = row['accountHigh'];
      if (id is! String || low is! String || high is! String) continue;
      final accounts = {low, high};
      if (accounts.length != 2) continue;
      result[id] = Set<String>.unmodifiable(accounts);
    }
    return Map<String, Set<String>>.unmodifiable(result);
  }

  /// Reads the last accepted own-AI directory for this account. The encrypted
  /// account snapshot is the cross-platform counterpart of the Android-only
  /// vault copy: it lets an offline relaunch know which AI villas belong to the
  /// signed-in human. Malformed rows are ignored; the next online refresh wins.
  static List<ShellOwnedAi> _decodeCachedOwnAi(Object? raw) {
    if (raw is! Map || raw['version'] != 1 || raw['accounts'] is! List) {
      return const <ShellOwnedAi>[];
    }
    final pattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');
    final rows = <ShellOwnedAi>[];
    final seen = <String>{};
    for (final item in raw['accounts'] as List) {
      if (item is! Map) continue;
      final id = item['accountId'];
      final name = item['displayName'];
      final disabled = item['disabled'];
      if (id is! String ||
          !pattern.hasMatch(id) ||
          name is! String ||
          name.trim().isEmpty ||
          name.length > 100 ||
          disabled is! bool) {
        continue;
      }
      if (!seen.add(id)) continue;
      rows.add(
        ShellOwnedAi(accountId: id, displayName: name, disabled: disabled),
      );
    }
    return rows;
  }

  /// Best-effort write of the own-AI directory into the account snapshot. It
  /// only carries this human's own AI ids/names (never another account's data).
  Future<void> _cacheOwnAiDirectory() async {
    if (!_controllersReady || !authenticated || _sessionRejected) return;
    final persistence = shell.persistence;
    final rows = [
      for (final ai in _ownAiAccounts)
        {
          'accountId': ai.accountId,
          'displayName': ai.displayName,
          'disabled': ai.disabled,
        },
    ];
    try {
      await writeClientSection(persistence, 'ownAiAccounts', {
        'version': 1,
        'accounts': rows,
      });
    } catch (_) {
      // In-memory ownership stays authoritative; retry on the next update.
    }
  }

  /// Encrypted, account-partitioned proof for the sticky chat banner. It stores
  /// only conversations whose fixed member pair is the current owner plus one
  /// of the owner's enabled AI accounts. Friend/other-AI pairs and groups are
  /// never written, even when the host returns them in the conversation refresh.
  Map<String, List<String>> _ownedStickyDirectMembers() {
    final owner = connectedAccountId;
    if (owner == null) return const {};
    final enabledAis = {
      for (final ai in _ownAiAccounts)
        if (!ai.disabled) ai.accountId,
    };
    final result = <String, List<String>>{};
    for (final entry in _directConversationAccounts.entries) {
      final members = entry.value;
      if (members.length != 2 || !members.contains(owner)) continue;
      final ownAis = [
        for (final member in members)
          if (enabledAis.contains(member)) member,
      ];
      if (ownAis.length != 1) continue;
      result[entry.key] = [owner, ownAis.single];
    }
    return Map<String, List<String>>.unmodifiable(result);
  }

  Future<void> _cacheStickyDirectMembers() async {
    if (!_controllersReady || !authenticated || _sessionRejected) return;
    final owner = connectedAccountId;
    if (owner == null) return;
    final persistence = shell.persistence;
    try {
      await writeClientSection(persistence, 'stickyDirectMembers', {
        'version': 1,
        'ownerAccountId': owner,
        'conversations': _ownedStickyDirectMembers(),
      });
    } catch (_) {
      // A failed cache write must not turn a healthy refresh into an offline
      // state; the next successful refresh or own-AI publish retries it.
    }
  }

  /// Restores only rows that still prove the current owner plus one enabled AI
  /// from the same account snapshot. Anything malformed, a former owner, a
  /// deleted/disabled AI, or a friend/group pair is dropped.
  static Map<String, Set<String>> _decodeStickyDirectMembers(
    Object? raw, {
    required String? ownerAccountId,
    required List<ShellOwnedAi> ownAiAccounts,
  }) {
    if (ownerAccountId == null ||
        raw is! Map ||
        raw['version'] != 1 ||
        raw['ownerAccountId'] != ownerAccountId ||
        raw['conversations'] is! Map) {
      return const {};
    }
    final enabledAis = {
      for (final ai in ownAiAccounts)
        if (!ai.disabled) ai.accountId,
    };
    if (enabledAis.isEmpty) return const {};
    final result = <String, Set<String>>{};
    for (final entry in (raw['conversations'] as Map).entries) {
      final id = entry.key;
      final members = entry.value;
      if (id is! String || id.isEmpty || members is! List) continue;
      if (members.length != 2 ||
          members.any((member) => member is! String) ||
          !members.contains(ownerAccountId)) {
        continue;
      }
      final other = members.firstWhere((member) => member != ownerAccountId);
      if (!enabledAis.contains(other)) continue;
      result[id] = Set<String>.unmodifiable({ownerAccountId, other as String});
    }
    return Map<String, Set<String>>.unmodifiable(result);
  }

  Map<String, Object?> _encodeCachedConversations(
    List<ShellConversation> conversations,
  ) => {
    'version': 1,
    'items': [
      for (final ShellConversation conversation in conversations)
        {
          'id': conversation.id,
          'title': conversation.title,
          'kind': conversation.kind,
          if (conversation.ownerAccountId != null)
            'ownerAccountId': conversation.ownerAccountId,
          if (conversation.lastActivityAt != null)
            'lastActivityAt': conversation.lastActivityAt!
                .toUtc()
                .toIso8601String(),
          // The opaque peer key only (never the account id or a name): it lets
          // an offline relaunch find this chat's remark in the peer directory.
          if (_peerAccountFor(conversation.id) != null)
            'peerKey': _peerKey(_peerAccountFor(conversation.id)!),
        },
    ],
  };

  /// Best-effort cache write: a full disk must not turn a successful host
  /// refresh into an offline state.
  Future<bool> _cacheConversations(
    ClientShellController sessionShell,
    List<ShellConversation> conversations,
  ) async {
    try {
      await writeClientSection(
        sessionShell.persistence,
        'conversations',
        _encodeCachedConversations(conversations),
      );
      return true;
    } catch (_) {
      // Keep the in-memory list; the next refresh retries the cache write.
      return false;
    }
  }

  static bool _sameConversations(
    List<ShellConversation> left,
    List<ShellConversation> right,
  ) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      final a = left[i];
      final b = right[i];
      if (a.id != b.id ||
          a.title != b.title ||
          a.preview != b.preview ||
          a.kind != b.kind ||
          a.ownerAccountId != b.ownerAccountId ||
          a.lastActivityAt != b.lastActivityAt) {
        return false;
      }
    }
    return true;
  }

  void _publishSnapshot(_PreparedSnapshot prepared) {
    _submissionTransport = prepared.transport;
    storage = prepared.storage;
    _unconfirmedMessageWrites.clear();
    _resetLocalSendState();
    shell = prepared.shell;
    consent = prepared.consent;
    _chatEntered = prepared.chatEntered;
    _conversations = prepared.conversations;
    _savedConversation = prepared.lastHostConversation;
    _startupConversation = _initialSessionRestore ? _savedConversation : null;
    _cachedConversations = prepared.conversations;
    _pendingAttachments = prepared.pendingAttachments;
    _conversationCacheStale = true;
    _ownAiAccounts = prepared.ownAiAccounts;
    _ownAiLoaded = prepared.ownAiAccounts.isNotEmpty;
    _ownAiNotice = null;
    _ownAiDirectorySynced = false;
    _peerNames = prepared.peerNames;
    _peerRemarks = prepared.peerRemarks;
    _peerNamesReadAt = null;
    _peerNamesForceRefresh = false;
    // The sticky member proof keeps its strict owner+own-AI validation. The
    // cached direct chats additionally restore only their opaque peer key, so
    // an offline relaunch can show a remark without restoring any identity.
    _directConversationAccounts = prepared.stickyDirectAccounts;
    _peerKeysByConversation = Map<String, String>.unmodifiable({
      for (final ShellConversation conversation in prepared.conversations)
        if (conversation.kind == 'direct' &&
            conversation.peer != null &&
            conversation.peer!.peerKey.isNotEmpty)
          conversation.id: conversation.peer!.peerKey,
    });
    _controllersReady = true;
    _rebuildOfflineSessions();
    // R3/N1: rows and dedupe state are account-scoped. A new published
    // account (login, account switch) or a cleared account (logout) cancels
    // every row left by the previous account before any new intent arrives.
    final notificationAccount = connectedAccountId;
    final notificationCancels = _notificationCenter.setAccount(
      notificationAccount,
    );
    if (notificationCancels.isNotEmpty) {
      unawaited(_cancelAllMessageNotifications());
    }
    // R3/N2: push state is account-scoped exactly like the N1 ledger. A new
    // published account starts by clearing the previous account's local
    // receipt queue, native snapshot/binding and pending hints, then adopting
    // its own queue. The old vendor binding is unregistered by the caller that
    // still owns the old connection (logout / connectHost) before it closes.
    final previousPushAccount = _pushActiveAccount;
    _pushActiveAccount = notificationAccount;
    if (previousPushAccount != notificationAccount) {
      _pushBinding = null;
      _pushRegisteredToken = null;
      _pendingPushHints.clear();
      _pushHintsInFlight.clear();
      _handledPushHints.clear();
      unawaited(
        _pushSerial(
          () => _onPushAccountChanged(
            previousAccount: previousPushAccount,
            nextAccount: notificationAccount,
          ),
        ),
      );
    } else {
      _schedulePushNativePublish();
    }
    // R3/G5: account switch/logout withdraws task rows and re-syncs the
    // compensation snapshot (the planner cancels old-account rows).
    if (_androidNative &&
        (_agentTaskRecovery != null || notificationCancels.isNotEmpty)) {
      unawaited(agentTaskRecovery.refresh());
    }
    // Applied navigation state never crosses a published session; a tap that
    // belongs to another account is stale. A pending tap without an account id
    // (older rows) or a tap that arrived before the session was restored (the
    // cold-start guest snapshot) survives and is applied when the shell is ready.
    _notificationOpenRequest = null;
    _clearLocate();
    final pendingTarget = _pendingNotificationTarget;
    if (pendingTarget != null &&
        notificationAccount != null &&
        pendingTarget.accountId.isNotEmpty &&
        pendingTarget.accountId != notificationAccount) {
      _pendingNotificationTarget = null;
    }
  }

  /// A host call may only leave the device for the live, unlocked, accepted
  /// session that owns the request; the offline caches use the same gate so a
  /// cached feed never claims the host is reachable.
  bool get _offlineOnline =>
      !_disposed &&
      _online &&
      authenticated &&
      !locked &&
      !_switching &&
      !_sessionRejected &&
      connection != null;

  HostConnection _offlineConnection() {
    final session = connection;
    if (session == null) {
      throw const HostRequestException(Failure(FailureCode.unavailable, '离线'));
    }
    return session;
  }

  /// Creates the account-scoped offline cache pair for the published session.
  /// Instances are recreated rather than reused so queued work and cached rows
  /// can never cross an account/session boundary.
  void _rebuildOfflineSessions() {
    final persistence = _controllersReady ? shell.persistence : null;
    final owner = persistence == null ? null : connectedAccountId;
    _offlineMoments = owner == null || persistence == null
        ? null
        : _createOfflineMoments(persistence, owner);
    _offlineWorld = owner == null || persistence == null
        ? null
        : _createOfflineWorld(persistence, owner);
    _rebuildStickyRepositories();
  }

  /// Every enabled own AI gets a restored sticky partition, so a relaunch can
  /// replay a persisted clear queue even before its board is opened. The
  /// repositories hold no decrypted rows until read.
  void _rebuildStickyRepositories() {
    _offlineSticky.clear();
    final persistence = _controllersReady ? shell.persistence : null;
    final owner = persistence == null ? null : connectedAccountId;
    if (persistence == null || owner == null) return;
    final generation = _generation;
    for (final ai in _ownAiAccounts) {
      if (ai.disabled) continue;
      final repo = _createOfflineSticky(
        persistence,
        owner,
        ai.accountId,
        generation,
      );
      if (repo != null) _offlineSticky[ai.accountId] = repo;
    }
  }

  OfflineStickyRepository? _createOfflineSticky(
    ClientPersistence persistence,
    String owner,
    String aiAccountId,
    int generation,
  ) {
    try {
      return OfflineStickyRepository(
        storage: persistence,
        accountId: owner,
        aiAccountId: aiAccountId,
        api: () => StickyApi(_offlineConnection()),
        isOnline: () => _offlineOnline,
        isAllowed: () =>
            _current(generation) &&
            authenticated &&
            !_sessionRejected &&
            !locked &&
            !_switching &&
            connectedAccountId == owner &&
            _activeOwnAi(aiAccountId),
      );
    } catch (_) {
      // A corrupt/unopenable partition is an honest local gap; the page shows
      // its failed state rather than taking the whole shell down.
      return null;
    }
  }

  OfflineMomentsRepository? _createOfflineMoments(
    ClientPersistence persistence,
    String owner,
  ) {
    try {
      return OfflineMomentsRepository(
        storage: persistence,
        ownerId: owner,
        api: () => MomentsApi(_offlineConnection()),
        isOnline: () => _offlineOnline,
      );
    } catch (_) {
      // A device-local cache that cannot be opened is an honest gap: the page
      // shows its unconnected state instead of taking the online shell down.
      return null;
    }
  }

  OfflineWorldDataSource? _createOfflineWorld(
    ClientPersistence persistence,
    String owner,
  ) {
    try {
      return OfflineWorldDataSource(
        storage: persistence,
        selfId: owner,
        ownAis: List<ShellOwnedAi>.unmodifiable(_ownAiAccounts),
        api: () => WorldApi(_offlineConnection()),
        isOnline: () => _offlineOnline,
        worldSync: worldSync,
        homeSync: homeSync,
        // Online street reads keep showing friends' villas exactly as before;
        // only self + own-AI rows are ever written to the encrypted cache.
        readFriends: () => FriendsApi(_offlineConnection()).list(),
      );
    } catch (_) {
      return null;
    }
  }

  /// Rebuilds only the world source so a fresh own-AI ownership snapshot is
  /// visible to the street cache/editor without discarding the moments cache.
  void _rebuildOfflineWorld() {
    final persistence = _controllersReady ? shell.persistence : null;
    final owner = persistence == null ? null : connectedAccountId;
    _offlineWorld = owner == null || persistence == null
        ? null
        : _createOfflineWorld(persistence, owner);
  }

  /// Frees the account-scoped offline caches. Only a real epoch change
  /// (logout, account switch, engaged lock, terminal auth) may call this: no
  /// other path rebuilds the repositories, because only the unlock path runs
  /// after a lifecycle pause.
  void _dropOfflineCaches() {
    _offlineMoments = null;
    _offlineWorld = null;
    _offlineSticky.clear();
    // R3/A3：已校验文件的暂存与下载任务绝不跨账号/锁定/登出保留；旧下载器
    // 取消在途任务并清空暂存，下一次进入「我的附件」按当前会话重建。
    final downloader = _contentDownloader;
    _contentDownloader = null;
    if (downloader != null) unawaited(downloader.clear());
    // 会话纪元变化（登出/账号切换/锁定/终态认证）：室内首页状态绝不跨账号
    // 保留，旧空间的撤权锁与事件去重表一并清空。
    homeSync.reset();
  }

  void _dropOfflineSessions() {
    _dropOfflineCaches();
    // Keep the owner+own-AI fixed member proof across a lock so an offline
    // unlock can still show the cached canonical chat banner. It contains ids
    // only, never正文; logout/account switch replaces it from the prepared
    // account snapshot in _publishSnapshot.
    _discardVoiceRecording();
    _discardFlashTranscriptState();
  }

  HostConnection? _submissionTransport;

  /// R3/A3: the active session's verified-file downloader (A2 [ContentDownloader]).
  ///
  /// Staging lives under `<dataRoot>/content_refs/<accountId>/...`, i.e. the
  /// app-private files directory the Android FileProvider exposes only for
  /// `content_refs/`. Lock, logout and account switch drop the downloader and
  /// clear its staging in [_dropOfflineCaches]; the next open rebuilds it for
  /// the then-current session. Null while signed out, locked, switching, or
  /// before the data root exists.
  ContentDownloader? get contentDownloader {
    final currentConnection = connection;
    final accountId = connectedAccountId;
    if (!_dataRootReady ||
        currentConnection == null ||
        accountId == null ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        _disposed) {
      return null;
    }
    final existing = _contentDownloader;
    if (existing != null && existing.activeAccountId == accountId) {
      return existing;
    }
    final root = Directory(
      '${_dataRoot.path}${Platform.pathSeparator}content_refs',
    );
    final created = ContentDownloader(
      root: root,
      source: ContentDownloadApi(currentConnection),
      accountId: accountId,
    );
    _contentDownloader = created;
    return created;
  }

  ContentDownloader? _contentDownloader;

  @override
  Future<void> logout() async {
    if (_disposed) return;
    if (_initialSessionRestore) {
      _earlyLogoutRequested = true;
      return;
    }
    await _logout();
  }

  Future<void> _logout() async {
    // R3/G7: capture the owner before credentials are cleared so its official
    // runtime can be revoked (cancel tasks) and checkpoints purged.
    final previousOfficialOwner = officialOwnerAccountId;
    _discardVoice();
    _invalidateSharedTextContext(discard: true);
    final generation = ++_generation;
    _submittedMessageFavorites.clear();
    _invalidateOwnAiDirect();
    _pendingMention = null;
    _credentials = null;
    _pendingRenewal = null;
    _renewWork = null;
    _refreshWork = null;
    final previous = connection;
    final submission = _submissionTransport;
    final oldPlugins = plugins;
    plugins = null;
    connection = null;
    _submissionTransport = null;
    _onboarded = false;
    _chatEntered = false;
    _online = false;
    _dropOfflineSessions();
    _conversations = [];
    _cachedConversations = const [];
    _pendingAttachments = const [];
    _conversationsLoaded = false;
    _ownAiAccounts = [];
    _ownAiNotice = null;
    _ownAiLoaded = false;
    _ownAiDirectorySynced = false;
    _resetVoiceVendorStatus();
    final clearingAttachment = _clearAttachmentSelection();
    _selected = null;
    _draft = '';
    _foregroundServiceStarted = false;
    _syncNotificationCandidates.clear();
    _pendingNotificationTarget = null;
    _notificationOpenRequest = null;
    _clearLocate();
    // R3/N2: logout immediately invalidates every local push artifact of the
    // old account: the durable receipt queue, the native binding/snapshot and
    // pending worker receipts/hints, and the scheduled compensation work. The
    // vendor binding is unregistered on the still-open old connection first.
    final previousPushAccount = _pushActiveAccount;
    _pushActiveAccount = null;
    _pushBinding = null;
    _pushRegisteredToken = null;
    _pendingPushHints.clear();
    _pushHintsInFlight.clear();
    _handledPushHints.clear();
    final pushCleanup = _pushSerial(() async {
      await _pushLedger?.clear();
      await _pushBridge.clear();
      await _pushChannel.detach();
      if (previousPushAccount != null) {
        await _unregisterPushOnOldConnection(previous);
      }
    });
    appLock.lock();
    notifyListeners();
    final clear = _secureOperation(() => native.invoke<void>('clearSession'));
    // R3/G7: logout invalidates the old owner's mappings, local bindings,
    // resume permits/checkpoints, unresolved operations, writeback ledger and
    // runtime binding while the old account snapshot is still the shell's
    // persistence. In local-only mode the mode returns to the synthetic local
    // owner afterwards.
    final revokeOfficial = _invalidateOfficialOwner(
      previousOfficialOwner,
      persistence: shell.persistence,
    );
    await pushCleanup;
    await Future.wait<void>([
      clearingAttachment,
      if (previous != null) previous.close(),
      if (submission != null) submission.close(),
      if (oldPlugins != null) oldPlugins.unloadAll(),
    ]);
    await clear;
    await revokeOfficial;
    await _resolveOfficialRuntimeMode();
    final guest = await _prepareGuestSnapshot(generation);
    if (_current(generation)) _publishSnapshot(guest);
    notifyListeners();
  }

  /// Lifecycle states that must lock an enabled app lock. `inactive` is included
  /// because a mobile backend can stay half-covered (app switcher, split screen)
  /// in `inactive` without emitting `hidden`/`paused`, which would leave
  /// sensitive content visible. Locking is idempotent and only applies when the
  /// lock is enabled. `resumed`/`detached` do not lock.
  static bool shouldLockForLifecycle(AppLifecycleState state) =>
      state == AppLifecycleState.inactive ||
      state == AppLifecycleState.hidden ||
      state == AppLifecycleState.paused;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_disposed) return;
    // A lock-enabled session checkpoints the visible chat while unlocked.
    // Never start a new account write as the lock takes effect.
    if (state != AppLifecycleState.resumed &&
        !appLockEnabled &&
        _chatVisible &&
        _selected != null) {
      unawaited(_rememberConversation(_selected));
    }
    _voiceFlutterResumed = state == AppLifecycleState.resumed;
    final voiceStopped = !_voiceFlutterResumed && _discardVoice();
    if (_voiceFlutterResumed) {
      _startEventStream();
      // M2：回到前台且聊天确实可见时，用户此刻才看到后台期间同步进来的
      // 消息；在这里推进本机已读并合并回执。后台期间不会产生已读。
      unawaited(_advanceVisibleRead(_selected));
      // R3/N2: a resumed process drains any native pending hints/receipts.
      unawaited(_runPushOnline(_generation));
    } else {
      // A backgrounded socket is suspended by the platform; the foreground read
      // and the periodic refresh own delivery until the app is resumed.
      _stopEventStream();
      // R3/N2: refresh the native snapshot lease before the process may be
      // stopped; the worker only needs neutral rows, never content.
      _schedulePushNativePublish();
    }
    if (_controllersReady && shouldLockForLifecycle(state)) {
      appLock.lock();
      unawaited(native.invoke<void>('lock'));
      notifyListeners();
    } else if (voiceStopped) {
      notifyListeners();
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy || _disposed) return;
    final generation = _generation;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      await action();
    } catch (error) {
      if (_current(generation)) _error = error.toString();
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<void> _savePreferences() =>
      writeClientSection(_settingsStorage, 'preferences', {...preferences});

  /// Bounds and repairs the local profile values right after they are loaded.
  /// Nothing is written back here: the getters normalise too, so a corrupt
  /// stored copy can never reach the UI unbounded.
  void _sanitizeProfilePreferences() {
    final String name = normalizeProfileDisplayName(
      preferences[profileDisplayNamePreferenceKey],
    );
    if (name.isEmpty) {
      preferences.remove(profileDisplayNamePreferenceKey);
    } else {
      preferences[profileDisplayNamePreferenceKey] = name;
    }
    final String signature = normalizeProfileSignature(
      preferences[profileSignaturePreferenceKey],
    );
    if (signature.isEmpty) {
      preferences.remove(profileSignaturePreferenceKey);
    } else {
      preferences[profileSignaturePreferenceKey] = signature;
    }
    preferences[profileAvatarStylePreferenceKey] =
        normalizeProfileAvatarStyleId(
          preferences[profileAvatarStylePreferenceKey],
        );
  }

  /// Repairs device-local appearance values without changing the user's
  /// existing light/dark, font-size or reduced-motion preferences.
  void _sanitizeAppearancePreferences() {
    final Object? storedPalette = preferences['appearancePalette'];
    if (storedPalette != null &&
        !JyPalettePreset.values.any((preset) => preset.wire == storedPalette)) {
      preferences.remove('appearancePalette');
    }
    final Object? storedAccent = preferences['appearanceAccent'];
    final bool validAccent = switch (storedAccent) {
      int v => v >= 0 && v <= 0xFFFFFFFF,
      num v => v.isFinite && v >= 0 && v <= 0xFFFFFFFF,
      _ => storedAccent == null,
    };
    if (!validAccent) preferences.remove('appearanceAccent');
    if (storedAccent is num && storedAccent is! int && validAccent) {
      preferences['appearanceAccent'] = storedAccent.toInt();
    }
  }

  /// Stages one local profile value and writes the settings section. The
  /// in-memory value is put back when the write fails, so a failed save never
  /// looks saved on this screen.
  Future<void> _writeProfilePreference(String key, String? value) async {
    final bool hadKey = preferences.containsKey(key);
    final Object? previous = preferences[key];
    if (value == null || value.isEmpty) {
      preferences.remove(key);
    } else {
      preferences[key] = value;
    }
    try {
      await _savePreferences();
    } catch (_) {
      if (hadKey) {
        preferences[key] = previous;
      } else {
        preferences.remove(key);
      }
      rethrow;
    }
  }

  Future<void> _refresh() {
    if (_disposed || connection == null || _switching || locked) {
      return Future<void>.value();
    }
    final active = _refreshWork;
    if (active != null) return active;
    _refreshGeneration++;
    final work = _performRefresh(
      connection!,
      shell,
      _generation,
      _historySyncEpoch,
    );
    _refreshWork = work;
    return work.whenComplete(() {
      if (identical(_refreshWork, work)) _refreshWork = null;
    });
  }

  bool _canSync(int generation, int epoch) =>
      _current(generation) &&
      _historySyncEpoch == epoch &&
      !locked &&
      !_switching &&
      !_sessionRejected;

  Future<bool> _syncConversation(
    HostConnection transport,
    ClientShellController sessionShell,
    SyncRequestFrame frame,
    int generation,
    int epoch, {
    int? stopAtSeq,
  }) async {
    void checkActive() {
      if (!_canSync(generation, epoch)) throw const _SyncInterrupted();
      if (stopAtSeq != null &&
          sessionShell.lastSeqFor(frame.conversationId) >= stopAtSeq) {
        throw const _SyncInterrupted();
      }
    }

    // R3/N2: foreign rows this sync round persisted, staged until every page has
    // been applied. A `received` fact is resolved from the *effective* cached
    // row after the round, so a row recalled on a later page of the same round
    // (or superseded by a pending revision) is never reported as delivered, and
    // an own row never becomes a receipt.
    final selfId = connectedAccountId;
    final stagedReceived = <String, Set<int>>{};

    try {
      await transport.sync(
        frame,
        (page) async {
          // M2 双游标原子入快照：整页只交接一次，行、删除/扫描游标、已应用与
          // pending 修订、修订游标（以及历史下界、账号合并已读上界）在同一个
          // 快照检查点内提交，分页中断或重启不会只观察到其中一个游标。
          final applied = await sessionShell.applySyncPage(
            frame.conversationId,
            page.messages,
            nextAfterSeq: page.nextAfterSeq,
            // P1-01：账号离开后保留群留下真实删除空洞：按宿主删除记录在
            // 同一检查点内越过，不能先单独推进游标再落消息行。
            deletedSeqs: page.deletedSeqs,
            // P1-03/M2：本页修订与 pending 修订、修订游标在同一检查点提交。
            revisions: page.revisions,
            revision: page.revisionCursor,
            firstVisibleSeq: page.firstVisibleSeq,
            // P2-01：差集随页下发账号+会话合并已读上界；仅推进未读上界，
            // 不代表本机用户已读，也不产生回执。
            accountReadSeq: page.accountReadSeq,
            checkActive: checkActive,
          );
          // R3/N2: stage every foreign row this page persisted (one entry per
          // message, not only the latest row per conversation). Effective
          // validity is resolved after the final page below.
          if (selfId != null) {
            for (final message in applied) {
              if (message.senderId.isEmpty || message.senderId == selfId) {
                continue;
              }
              (stagedReceived[message.conversationId] ??= <int>{}).add(
                message.seq,
              );
            }
          }
          for (final message in applied) {
            // A row that arrived by any read replaces the local echo of the
            // send it belongs to, so the two can never both be on screen.
            _reconcileOptimisticSends(message.conversationId, sessionShell);
            // 通知只看最终有效行：pending/本页修订可能已经把它变成撤回墓碑，
            // 撤回的消息绝不以旧正文进入通知预览。
            if (message.body['recalled'] == true) {
              // R3/N1：新入缓存的行已是撤回墓碑，先登记终态。
              await _applyNotificationRecall(
                message.conversationId,
                message.seq,
                message.revision,
              );
            } else {
              _recordSyncNotificationCandidate(message);
            }
          }
          // R3/N1 撤回/已读联动：本页修订与账号合并已读上界同样作用于通知行。
          for (final revision in page.revisions) {
            await _applyNotificationRevision(sessionShell, revision);
          }
          if (page.accountReadSeq != null) {
            await _applyNotificationRead(
              frame.conversationId,
              page.accountReadSeq!,
            );
          }
        },
        revisionAfter: sessionShell.revisionFor(frame.conversationId),
        checkActive: checkActive,
      );
      checkActive();
      await _flushSyncNotificationCandidates();
      // R3/N2: confirm `received` for the effective foreign rows of this round.
      // A row recalled by a later page's revision is a tombstone here and is
      // skipped; the account/generation checks inside the recorder reject a
      // cross-account attribution if the session changed while syncing.
      if (stagedReceived.isNotEmpty) {
        final receiptAccount = connectedAccountId;
        if (receiptAccount != null && receiptAccount == selfId) {
          final effective = <MessageEventFrame>[];
          for (final entry in stagedReceived.entries) {
            final rows = sessionShell.messagesFor(entry.key);
            for (final seq in entry.value) {
              MessageEventFrame? stored;
              for (final row in rows) {
                if (row.seq == seq) {
                  stored = row;
                  break;
                }
              }
              if (stored == null ||
                  stored.body['recalled'] == true ||
                  stored.senderId == receiptAccount) {
                continue;
              }
              effective.add(stored);
            }
          }
          await _recordReceivedMessages(
            effective,
            accountId: receiptAccount,
            generation: generation,
          );
        }
      }
      // M2：同步接收本身不产生已读；只有该会话确实在屏幕上（前台+解锁+
      // 选中+聊天可见）时，用户能看到的新消息才推进本机已读并合并回执。
      await _advanceVisibleRead(frame.conversationId);
      return true;
    } on _SyncInterrupted {
      return false;
    }
  }

  /// One-time backfill for snapshots written before page-atomic sync: rows an
  /// older build skipped below the committed cursor are re-read from the host
  /// (which still enforces this account's visibility) and merged without
  /// touching the cursor. Best effort: a failed read leaves the repair pending
  /// for a later refresh and never marks the host offline. Returns false when
  /// the conversation is not fully checked yet.
  Future<bool> _backfillSkippedRows(
    HostConnection transport,
    ClientShellController sessionShell,
    String conversationId,
    int generation,
    int epoch,
  ) async {
    const maxRanges = 64;
    final ranges = sessionShell.uncachedSeqRanges(
      conversationId,
      maxRanges: maxRanges,
    );
    for (final range in ranges) {
      if (!_canSync(generation, epoch)) return false;
      try {
        final rows = await transport.fetchVisibleRows(
          conversationId,
          afterSeq: range.firstSeq - 1,
          limit: range.lastSeq - range.firstSeq + 1,
        );
        await sessionShell.mergeBackfilledRows(
          conversationId,
          rows,
          checkActive: () {
            if (!_canSync(generation, epoch)) throw const _SyncInterrupted();
          },
        );
      } on _SyncInterrupted {
        return false;
      } catch (_) {
        // Keep the repair pending; the ordinary sync below still runs.
        return false;
      }
    }
    return ranges.length < maxRanges;
  }

  Future<void> _performRefresh(
    HostConnection sessionConnection,
    ClientShellController sessionShell,
    int generation,
    int epoch,
  ) async {
    final refreshTime = _diagnostics == null ? null : (Stopwatch()..start());
    try {
      // Authentication, not a successful network sync, owns the foreground
      // service: an offline first refresh must still keep the process alive so
      // background message delivery (and its local notifications) can work.
      await _ensureForegroundService();
      // `/host` is administrator-only on the current host and absent on older
      // same-protocol hosts. A friend client legitimately receives 403; an old
      // host may return 404. Both mean isHostMachine=false rather than taking
      // the otherwise compatible chat shell offline.
      var isHostMachine = false;
      try {
        final info = await sessionConnection.request('GET', Routes.hostInfo);
        isHostMachine = info['isHostMachine'] == true;
      } on HostRequestException catch (error) {
        if (error.failure.code != FailureCode.forbidden &&
            error.failure.code != FailureCode.unauthenticated &&
            error.failure.code != FailureCode.notFound) {
          rethrow;
        }
      }
      if (!_canSync(generation, epoch)) return;
      plugins ??= PluginHost(
        environment: PluginEnvironment(
          platform: 'android',
          isHostMachine: isHostMachine,
        ),
        sendText: (id, text) async {
          if (!_current(generation) || locked) return;
          await sessionShell.enqueue(id, MessageKind.text, {'text': text});
          if (_current(generation) && !locked) await sessionShell.flush();
        },
      );
      final list = await sessionConnection.request('GET', Routes.conversations);
      if (!_canSync(generation, epoch)) return;
      final direct = await sessionConnection.request(
        'GET',
        Routes.directConversations,
      );
      if (!_canSync(generation, epoch)) return;
      final groups = list['conversations'];
      final directs = direct['conversations'];
      if (groups is! List || directs is! List) {
        throw const FormatException('宿主会话列表响应无效');
      }
      _directConversationAccounts = _directAccountsById(directs);
      await _cacheStickyDirectMembers();
      final conversations = mapConversations(groups: groups, directs: directs);
      final previous = _cachedConversations;
      _conversations = conversations;
      if (_savedConversation != null &&
          !conversations.any((row) => row.id == _savedConversation)) {
        unawaited(forgetStartupConversation());
      }
      if (_selected != null &&
          !conversations.any((row) => row.id == _selected)) {
        // Never render an old chat after an authoritative removal. Its local
        // draft stays scoped to the original ID, away from the next chat.
        _selected = null;
        _draft = '';
        _discardVoice();
        _discardVoiceRecording();
        _invalidateSharedTextContext();
        unawaited(_clearAttachmentSelection());
      }
      if (!_sameConversations(previous, conversations)) {
        _conversationCacheStale = true;
      }
      if (_conversationCacheStale) {
        final cached = await _cacheConversations(sessionShell, conversations);
        // A logout, lock or account switch during the write must not publish
        // this session's list as the next one's.
        if (!_canSync(generation, epoch)) return;
        _conversationCacheStale = !cached;
        if (!_conversationCacheStale) {
          _cachedConversations = conversations;
        }
      }
      _conversationsLoaded = true;
      _online = true;
      // R3/N2: a proven-online refresh is the moment to register/rotate the
      // push binding, consume worker receipts/hints and upload queued facts.
      unawaited(_runPushOnline(generation));
      unawaited(_applyPendingNotificationTarget());
      await _flushPendingAttachments(
        sessionConnection,
        sessionShell,
        generation,
        epoch,
      );
      if (!_canSync(generation, epoch)) return;
      await sessionShell.flush();

      // Replay the account-scoped offline queues once the session is confirmed
      // online and the message outbox has drained, and before the
      // per-conversation history sync: replay must not delay this refresh's
      // chat convergence, but one conversation's interrupted sync must not
      // starve these queues either. These flushes are contained here: a
      // transient or corrupt local queue is not evidence that the host is
      // offline, so it must never reach the outer catch that clears [_online].
      // The local references are captured and re-checked so a logout/lock/
      // account switch mid-flush cannot publish into the next session.
      final momentsAtStart = _offlineMoments;
      final worldAtStart = _offlineWorld;
      final stickyAtStart = Map<String, OfflineStickyRepository>.of(
        _offlineSticky,
      );
      try {
        await momentsAtStart?.flush();
      } on FormatException {
        // The repository fails closed on a corrupt local cache; there is no
        // logging channel in this layer and the queue stays untouched.
      } catch (_) {
        // Transient failures keep the queue for the next successful refresh.
      }
      if (!_canSync(generation, epoch) ||
          !identical(_offlineMoments, momentsAtStart) ||
          !identical(connection, sessionConnection)) {
        return;
      }
      try {
        await worldAtStart?.flush();
      } on FormatException {
        // Same fail-closed local-cache contract as the moments queue above.
      } catch (_) {
        // Transient failures keep the pending villa overlay for the next sync.
      }
      if (!_canSync(generation, epoch) ||
          !identical(_offlineWorld, worldAtStart) ||
          !identical(connection, sessionConnection)) {
        return;
      }
      // Replay each account+AI clear queue once. A conflict is handled inside
      // the repository (pull host latest, never force-retry); here we only keep
      // transient failures for the next refresh and never mark the shell
      // offline for a local cache problem.
      for (final sticky in stickyAtStart.values) {
        if (!_canSync(generation, epoch) ||
            !_offlineSticky.containsValue(sticky) ||
            !identical(connection, sessionConnection)) {
          return;
        }
        try {
          await sticky.flush();
        } on FormatException {
          // Corrupt partition fails closed; the queue stays untouched.
        } catch (_) {
          // Transient failures keep the durable queue for a later refresh.
        }
      }
      if (!_canSync(generation, epoch) ||
          !identical(connection, sessionConnection)) {
        return;
      }
      // Pending badges and cache timestamps are read from the repositories, so
      // the shell needs a rebuild as soon as the replay finishes.
      if (_current(generation)) notifyListeners();

      var gapRepairComplete = true;
      for (final conversation in conversations) {
        if (!_canSync(generation, epoch)) return;
        if (sessionShell.pendingGapRepair &&
            sessionShell.lastSeqFor(conversation.id) > 0) {
          final checked = await _backfillSkippedRows(
            sessionConnection,
            sessionShell,
            conversation.id,
            generation,
            epoch,
          );
          gapRepairComplete = gapRepairComplete && checked;
          if (!_canSync(generation, epoch)) return;
        }
        final completed = await _syncConversation(
          sessionConnection,
          sessionShell,
          SyncRequestFrame(
            id: 'refresh-${conversation.id}',
            at: DateTime.now().toUtc(),
            conversationId: conversation.id,
            afterSeq: sessionShell.lastSeqFor(conversation.id),
          ),
          generation,
          epoch,
        );
        if (!completed) return;
      }
      if (sessionShell.pendingGapRepair &&
          gapRepairComplete &&
          _canSync(generation, epoch)) {
        try {
          await sessionShell.markGapRepairDone();
        } catch (_) {
          // A failed checkpoint keeps the backfill pending for the next run.
        }
      }

      // P2-01：刷新/重连成功后补送离线阅读或此前失败的回执；每会话只发
      // 当前最大待送值。回执失败留待下一次刷新，不影响本轮在线状态。
      await _flushReadReceipts(
        sessionConnection,
        sessionShell,
        generation,
        epoch,
      );
      if (!_canSync(generation, epoch)) return;

      // One bounded own-AI directory read per session. The street cache only
      // keeps self + own-AI villas, so a first login must know its own AI
      // accounts before a later offline launch; this also feeds the read-aloud
      // ownership gate. Android restores the list from its Keystore vault;
      // the Flutter test harness keeps directory-on-demand behavior. A
      // 403/offline/failed read returns false
      // and simply retries on a later refresh without blocking the shell.
      if (_canSync(generation, epoch) &&
          Platform.isAndroid &&
          !_ownAiDirectorySynced &&
          !_busy &&
          identical(connection, sessionConnection) &&
          identical(shell, sessionShell)) {
        final synced = await _refreshOwnAiDirectory(
          generation,
          sessionConnection,
        );
        if (synced && _canSync(generation, epoch)) {
          _ownAiDirectorySynced = true;
        }
      }
      if (!_canSync(generation, epoch)) return;
      // Who each direct chat is with is display metadata only: a failed read
      // keeps the last known names and never marks the host unreachable.
      await _refreshPeerNames(sessionConnection, generation, epoch);
      if (!_canSync(generation, epoch)) return;
      // Read-aloud availability is host-local config: re-read it on each refresh
      // so configuring the voice vendor enables the control without a restart.
      if (_canSync(generation, epoch) &&
          _androidVoicePlayback &&
          authenticated &&
          identical(connection, sessionConnection)) {
        await _refreshVoiceVendorStatus(generation, sessionConnection);
      }
    } catch (error) {
      if (_current(generation) && _historySyncEpoch == epoch) {
        _diagnostics?.refreshFailed(
          timeout: error is TimeoutException,
          server: error is HostRequestException,
          elapsedMs: refreshTime?.elapsedMilliseconds ?? 0,
        );
        _online = false;
        // A failed read still ends "loading", so the UI can show offline.
        _conversationsLoaded = true;
      }
    }
    if (_current(generation)) notifyListeners();
  }

  /// Reads the default names shown for direct-chat peers: friends' host
  /// display names and the persona card name of every own AI this account has
  /// a direct chat with. Pure display metadata: every failure keeps the last
  /// known names and is contained here, so it can never mark the host offline.
  /// A read runs at most once per [_peerNamesInterval] unless an explicit
  /// refresh forces it.
  Future<void> _refreshPeerNames(
    HostConnection sessionConnection,
    int generation,
    int epoch,
  ) async {
    final String? owner = connectedAccountId;
    if (owner == null ||
        !_canSync(generation, epoch) ||
        !identical(connection, sessionConnection)) {
      return;
    }
    final DateTime now = DateTime.now();
    final DateTime? last = _peerNamesReadAt;
    final bool forced = _peerNamesForceRefresh;
    if (!forced && last != null && now.difference(last) < _peerNamesInterval) {
      return;
    }
    _peerNamesForceRefresh = false;
    final Map<String, String> next = Map<String, String>.of(_peerNames);
    var changed = false;
    try {
      final contacts = await FriendsApi(sessionConnection).list();
      if (!_canSync(generation, epoch)) return;
      await publicVrm?.reconcileFriends(
        contacts
            .where((row) => row.state == FriendState.friends)
            .map((row) => row.accountId),
      );
      for (final FriendContact row in contacts) {
        final String name = normalizePeerName(row.displayName);
        if (name.isNotEmpty && next[row.accountId] != name) {
          next[row.accountId] = name;
          changed = true;
        }
      }
    } catch (_) {
      // Keep the last known friend names; the next read retries.
    }
    if (!_canSync(generation, epoch) ||
        !identical(connection, sessionConnection)) {
      return;
    }
    final Set<String> peerIds = <String>{
      for (final ShellConversation conversation in _conversations)
        if (conversation.kind == 'direct')
          if (_peerAccountFor(conversation.id) case final String id) id,
    };
    for (final ShellOwnedAi ai in _ownAiAccounts) {
      if (ai.disabled || !peerIds.contains(ai.accountId)) continue;
      try {
        // Resolving the profile is idempotent and grants no consent or
        // dispatch; the persona card read that follows is a plain GET.
        final OwnedAiProfileIdentity identity =
            await OwnerAiDirectApi(sessionConnection).registerOrResolve(
              ai.accountId,
              expectedOwnerAccountId: owner,
              retryAuthentication: false,
            );
        if (!_canSync(generation, epoch) ||
            !identical(connection, sessionConnection)) {
          return;
        }
        final String name = personaCardNameFromCardJson(
          await PersonaV2Api(sessionConnection).loadCard(identity.profileId),
        );
        if (name.isNotEmpty && next[ai.accountId] != name) {
          next[ai.accountId] = name;
          changed = true;
        }
      } catch (_) {
        // No persona card, or an unreadable one: the AI account name stays.
      }
    }
    _peerNamesReadAt = now;
    if (!changed) return;
    _peerNames = Map<String, String>.unmodifiable(next);
    try {
      await _cachePeerDirectory();
    } catch (_) {
      // In-memory names stay authoritative; the next read retries the write.
    }
    if (_current(generation)) notifyListeners();
  }

  /// Writes this account's private peer names and remarks into its encrypted
  /// snapshot. Only own-AI names are written (the snapshot never carries
  /// another account's identity); remarks are keyed by the opaque peer key and
  /// the whole section stays on this device.
  Future<void> _cachePeerDirectory() async {
    if (!_controllersReady || !authenticated || _sessionRejected) return;
    final String? owner = connectedAccountId;
    if (owner == null) return;
    final Set<String> ownAis = {
      for (final ShellOwnedAi ai in _ownAiAccounts) ai.accountId,
    };
    await writeClientSection(shell.persistence, 'peerDirectory', {
      'version': 1,
      'ownerAccountId': owner,
      'names': {
        for (final MapEntry<String, String> entry in _peerNames.entries)
          if (ownAis.contains(entry.key)) entry.key: entry.value,
      },
      'remarks': _peerRemarks,
    });
  }

  /// Reads only the selected conversation while the app is foregrounded.
  ///
  /// The periodic full refresh stays the source of truth for host state, the
  /// conversation list and every other chat. This small read exists so the chat
  /// the user is looking at converges in about a second instead of waiting for
  /// that whole cycle. Failures stay silent: the full refresh reports
  /// connectivity and retries the same range.
  Future<void> _syncVisibleConversation() async {
    if (_disposed || _busy || locked || _switching || _sessionRejected) return;
    if (!_voiceFlutterResumed ||
        !_online ||
        !_chatVisible ||
        _refreshWork != null) {
      return;
    }
    final conversationId = _selected;
    final transport = connection;
    if (conversationId == null || transport == null) return;
    if (_visibleSyncWork != null) return;
    if (!_canSync(_generation, _historySyncEpoch)) return;
    final generation = _generation;
    final epoch = _historySyncEpoch;
    final sessionShell = shell;
    final before = sessionShell.lastSeqFor(conversationId);
    final beforeAccountRead = sessionShell.accountReadSeqFor(conversationId);
    // M2：只合并到修订（编辑/撤回）或可见已读推进时也必须刷新界面，否则
    // 打开中的聊天不会显示对端刚做的编辑/撤回。
    final beforeRevision = sessionShell.revisionFor(conversationId);
    final beforeRead = sessionShell.readSeqFor(conversationId);
    final work = _syncConversation(
      transport,
      sessionShell,
      SyncRequestFrame(
        id: 'visible-${DateTime.now().microsecondsSinceEpoch}',
        at: DateTime.now().toUtc(),
        conversationId: conversationId,
        afterSeq: before,
      ),
      generation,
      epoch,
    );
    _visibleSyncWork = work;
    try {
      final completed = await work;
      if (completed &&
          _current(generation) &&
          _historySyncEpoch == epoch &&
          identical(connection, transport) &&
          identical(shell, sessionShell) &&
          (sessionShell.lastSeqFor(conversationId) > before ||
              sessionShell.accountReadSeqFor(conversationId) >
                  beforeAccountRead ||
              sessionShell.revisionFor(conversationId) > beforeRevision ||
              sessionShell.readSeqFor(conversationId) > beforeRead)) {
        notifyListeners();
      }
    } catch (_) {
      // The full refresh owns the offline/error state.
    } finally {
      if (identical(_visibleSyncWork, work)) _visibleSyncWork = null;
    }
  }

  /// Applies a device appearance preference immediately and persists it after.
  ///
  /// Unlike [_run], this is a local-only choice: routing it through the shared
  /// busy gate rebuilt the whole shell twice around the save and briefly
  /// disabled unrelated controls. [_savePreferences] already serializes
  /// read/modify/write per store, so a fast sequence of theme or text-size
  /// choices persists the newest snapshot. A failed write keeps the in-memory
  /// choice and surfaces the error like [_run].
  Future<void> _applyPreference(String key, Object? value) async {
    if (_disposed) return;
    preferences[key] = value;
    _error = null;
    notifyListeners();
    try {
      await _savePreferences();
    } catch (error) {
      if (_disposed) return;
      _error = error.toString();
      notifyListeners();
    }
  }

  @override
  Future<void> connectHost(
    String address,
    String invite, {
    String displayName = '',
    String password = '',
    String deviceName = '',
    String accountId = '',
    bool allowInsecureHttp = false,
  }) => _run(() async {
    if (!_controllersReady || locked) throw const FormatException('请先解锁应用');
    final generation = _generation;
    late ClientCredentials credentials;
    try {
      credentials = await authenticator.connect(
        hostAddress: address,
        invite: invite,
        displayName: displayName,
        password: password,
        deviceName: deviceName,
        accountId: accountId,
        allowInsecureHttp: allowInsecureHttp,
      );
    } catch (_) {
      final recovered = authenticator.redeemedAccountId;
      if (accountId.isEmpty && recovered != null) {
        throw FormatException('账户已创建，账户 ID：$recovered；请保留此 ID 并使用已有账户登录重试');
      }
      rethrow;
    }
    if (!_current(generation)) return;
    // R3/G7: the previous owner (account or synthetic local owner) loses its
    // official runtime when the device binds to a different host/account.
    final priorOfficialOwner = officialOwnerAccountId;
    final priorOfficialPersistence = shell.persistence;
    _switching = true;
    _diagnostics?.sessionChanged();
    _discardVoice();
    _discardVoiceRecording();
    _discardFlashTranscriptState();
    _invalidateSharedTextContext(discard: true);
    _PreparedSnapshot? prepared;
    var published = false;
    try {
      await _refreshWork;
      if (!_current(generation)) return;
      if (_selected != null) await shell.saveDraft(_selected!, _draft);
      final snapshot = await AccountSnapshots(
        _dataRoot,
        vault: _localVault,
      ).open(credentials.host, credentials.accountId, credentials.deviceId);
      prepared = await _prepareSnapshot(snapshot, credentials, generation + 1);
      if (!_current(generation)) return;
      // Snapshot decoding must succeed before replacing protected credentials.
      if (!await _storeCredentials(credentials, generation, onboarded: false)) {
        return;
      }
      if (!_current(generation)) return;
      final previous = connection;
      final submission = _submissionTransport;
      final oldPlugins = plugins;
      final previousPushAccount = _pushActiveAccount;
      ++_generation;
      _submittedMessageFavorites.clear();
      _invalidateOwnAiDirect();
      _pendingMention = null;
      _credentials = credentials;
      _sessionRejected = false;
      // R3/G7: a signed-in account + host config resolves host-bound (and
      // drops any local-only binding) before the snapshot is published.
      await _resolveOfficialRuntimeMode();
      _pendingRenewal = null;
      _renewWork = null;
      _refreshWork = null;
      _publishSnapshot(prepared);
      connection = _newConnection(credentials, _generation);
      _startEventStream();
      published = true;
      plugins = null;
      _online = false;
      _onboarded = false;
      final clearingAttachment = _clearAttachmentSelection();
      _selected = null;
      _draft = '';
      _conversationsLoaded = false;
      // The snapshot may hold this account's last accepted own-AI directory;
      // [_publishSnapshot] restored it. Only a fresh device identity starts
      // empty, so do not wipe it here.
      _ownAiNotice = null;
      _resetVoiceVendorStatus();
      // R3/N2: best-effort DELETE of the old device binding on the old
      // connection before it closes. [_publishSnapshot] already cleared the
      // old account's local push state and adopted the new account's queue.
      if (previousPushAccount != null) {
        await _unregisterPushOnOldConnection(previous);
      }
      await Future.wait<void>([
        clearingAttachment,
        if (previous != null) previous.close(),
        if (submission != null) submission.close(),
        if (oldPlugins != null) oldPlugins.unloadAll(),
      ]);
    } finally {
      if (!published) await prepared?.transport?.close();
      _switching = false;
    }
    if (priorOfficialOwner != null &&
        priorOfficialOwner != officialOwnerAccountId) {
      await _invalidateOfficialOwner(
        priorOfficialOwner,
        persistence: priorOfficialPersistence,
        operation: OfficialAgentIdentityOperation.switchAccount,
      );
    }
    await _refresh();
  });

  /// Enter the existing chat shell before optional world setup. Requires a
  /// published authenticated session; it never marks world setup complete.
  @override
  Future<void> enterChat() => _run(() async {
    final credentials = _credentials;
    if (credentials == null || _sessionRejected || locked) {
      throw const FormatException('请先解锁应用并连接宿主登录');
    }
    await _enterChat(_generation, storage);
  });

  /// Persists "chat entered" for [sessionStorage] and publishes it only while
  /// the same unlocked session still owns that store.
  Future<void> _enterChat(
    int generation,
    ClientPersistence sessionStorage,
  ) async {
    await writeClientSection(sessionStorage, 'chatEntered', true);
    if (!_current(generation) ||
        locked ||
        !identical(storage, sessionStorage)) {
      return;
    }
    _chatEntered = true;
    notifyListeners();
  }

  /// 首次设置的「选择你的形象」：向宿主登记初始形象并启用它。
  ///
  /// onboarding 的 characterId（whale/fox/cat）是稳定的 VRM 模型引用，产品默认
  /// 轨道是 VRM（FR-38）。登记成功后才用宿主返回的 profileRev 启用，不在本地
  /// 伪造已启用状态，也不在这里标记世界设置完成。
  @override
  Future<void> chooseCharacter(String characterId) => _run(() async {
    if (!authenticated || _sessionRejected || locked) {
      throw const FormatException('请先解锁应用并连接宿主登录');
    }
    final session = connection;
    if (session == null || !_online || _switching) {
      throw const FormatException('请先连接宿主并保持在线，再设置形象');
    }
    final generation = _generation;
    final api = WorldApi(session);
    try {
      final profile = await api.createAvatar(kind: 'vrm', modelId: characterId);
      // A lock, logout or account switch during the create must not enable the
      // avatar on a session that no longer owns it.
      if (!_current(generation) ||
          !identical(connection, session) ||
          locked ||
          _sessionRejected ||
          !_online) {
        return;
      }
      await api.enableAvatar(
        avatarId: profile.avatarId,
        expectedRevision: profile.profileRev,
      );
    } on HostRequestException catch (error) {
      throw FormatException('形象设置失败：${error.failure.message}');
    }
  });

  /// 设备启用形象后回写宿主引用（kind + modelId），不传模型字节。
  ///
  /// 先读列表再决定登记还是直接启用，避免重复登记同一引用；离线、锁定或会话
  /// 已切换时返回 false，由调用方决定如何提示，本地选择不受影响。
  @override
  Future<bool> syncAvatarReference({
    required String kind,
    required String modelId,
  }) async {
    if (!authenticated || _sessionRejected || locked) return false;
    final session = connection;
    if (session == null || !_online || _switching) return false;
    final generation = _generation;
    final api = WorldApi(session);
    try {
      final existing = await api.avatars();
      WorldAvatarProfile? profile;
      for (final candidate in existing) {
        if (candidate.kind == kind && candidate.modelId == modelId) {
          profile = candidate;
          break;
        }
      }
      profile ??= await api.createAvatar(kind: kind, modelId: modelId);
      // A lock, logout or account switch during the read must not enable the
      // avatar on a session that no longer owns it.
      if (!_current(generation) ||
          !identical(connection, session) ||
          locked ||
          _sessionRejected ||
          !_online) {
        return false;
      }
      await api.enableAvatar(
        avatarId: profile.avatarId,
        expectedRevision: profile.profileRev,
      );
      return true;
    } on HostRequestException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// 初次设置的「创建你的房间」第 1 步：按预设生成可读、确定性的布局预览。
  ///
  /// 预览由本机纯函数 [buildOwnVillaRooms] 生成（无网络、无落盘），与
  /// [confirmRoom] 最终保存的布局是同一份内容。草稿只属于当前会话：换会话、
  /// 退出或会话被宿主拒绝后 `roomPreview` 立即为空，绝不把旧草稿带进新会话。
  @override
  Future<void> generateRoom(String preset) => _run(() async {
    if (!authenticated || _sessionRejected || locked || _switching) {
      throw const FormatException('请先解锁应用并连接宿主登录');
    }
    final generation = _generation;
    final account = connectedAccountId;
    // A new request supersedes the previous draft, so a failed one leaves
    // nothing that could still be confirmed.
    _roomDraft = null;
    final selected = onboardingRoomPresets[preset];
    if (selected == null) throw const FormatException('未知的房间预设');
    final rooms = await buildOwnVillaRooms(style: selected.style);
    if (!_current(generation) ||
        locked ||
        _switching ||
        _sessionRejected ||
        connectedAccountId != account) {
      return;
    }
    _roomDraft = _RoomDraft(
      generation: generation,
      accountId: account!,
      style: selected.style,
      preview: describeOwnVillaPreview(
        label: selected.label,
        style: selected.style,
        rooms: rooms,
      ),
    );
  });

  /// 初次设置的「创建你的房间」第 2 步：保存刚预览的布局并进入聊天。
  ///
  /// 保存走既有链路：先写本机账号加密缓存（pending），在线时再按
  /// `expectedVersion` CAS 同步到宿主；离线即完整本机保存，联网后由刷新重放。
  /// 一次确认最多保存一次；会话在保存期间失效（锁定、退出、换会话、宿主拒绝
  /// 会话）时不进入聊天，也不会把结果写进下一个会话。宿主永久拒绝时安全失败
  /// 并保留 pending，不伪造成功。
  @override
  Future<void> confirmRoom() => _run(() async {
    if (!authenticated || _sessionRejected || locked || _switching) {
      throw const FormatException('请先解锁应用并连接宿主登录');
    }
    final draft = _roomDraft;
    if (draft == null ||
        draft.generation != _generation ||
        draft.accountId != connectedAccountId) {
      throw const FormatException('请先生成房间预览');
    }
    final world = _offlineWorld;
    if (world == null) throw const FormatException('本机世界缓存不可用，请重新登录');
    final generation = _generation;
    final sessionStorage = storage;
    // The draft is consumed before the save: a repeated tap, or a session that
    // goes stale below, can never save the same confirmation twice.
    _roomDraft = null;
    await world.saveOwnVilla(style: draft.style);
    if (!_current(generation) ||
        locked ||
        _switching ||
        _sessionRejected ||
        !identical(_offlineWorld, world) ||
        !identical(storage, sessionStorage)) {
      return;
    }
    final notice = world.failedNotice;
    if (notice != null) throw FormatException(notice);
    await _enterChat(generation, sessionStorage);
  });
  @override
  bool get canAddMembersToSelectedGroup =>
      authenticated &&
      _conversations.any(
        (conversation) =>
            conversation.id == _selected &&
            conversation.kind == 'group' &&
            conversation.ownerAccountId == connectedAccountId,
      );

  void _requireOnlineGroupSession() {
    if (!authenticated ||
        _sessionRejected ||
        connection == null ||
        locked ||
        !_online ||
        _switching) {
      throw const FormatException('请先解锁并连接宿主，群操作需要在线完成');
    }
  }

  @override
  Future<void> refreshConversations() async {
    if (_busy || !authenticated || _sessionRejected || locked || _switching) {
      return;
    }
    final generation = _generation;
    final previousError = _error;
    // An explicit refresh also re-reads who each direct chat is with.
    _peerNamesForceRefresh = true;
    await _refresh();
    if (_current(generation) &&
        authenticated &&
        !locked &&
        !_busy &&
        _online &&
        _error == previousError) {
      _error = null;
      notifyListeners();
    }
  }

  /// Saves the owner's villa into the local encrypted cache first, then asks the
  /// host to persist it when this session is online. Offline this is a complete
  /// local operation whose replay is scheduled by [_performRefresh].
  Future<void> saveOwnVilla({required String style, String? mainColor}) =>
      _run(() async {
        if (!authenticated || _sessionRejected || locked || _switching) {
          throw const FormatException('请先解锁应用并连接宿主登录');
        }
        final world = _offlineWorld;
        if (world == null) throw const FormatException('本机世界缓存不可用，请重新登录');
        final generation = _generation;
        final session = connection;
        await world.saveOwnVilla(style: style, mainColor: mainColor);
        if (!_current(generation) || locked) return;
        // The offline save already updated the cache; an online save must also
        // refresh so the read-only card reflects the host's echoed layout.
        if (_online && session != null && identical(connection, session)) {
          await _refresh();
        }
        if (_current(generation)) notifyListeners();
      });

  @override
  Future<OwnAiChatEntry> checkOwnAiChatEntry(String aiAccountId) async {
    final refreshGeneration = _refreshGeneration;
    final session = connection;
    final owner = connectedAccountId;
    final epoch = ownAiDirectContext;
    final generation = _generation;
    final initial = ownAiDirectState(aiAccountId);
    final profile = initial.profileId;
    final revision = initial.revision;
    final id = initial.conversationId;
    if (session == null ||
        owner == null ||
        epoch == null ||
        _sessionRejected ||
        !_activeOwnAi(aiAccountId) ||
        initial.phase != ShellOwnAiDirectPhase.ready ||
        initial.enabled != true ||
        profile == null ||
        profile.isEmpty ||
        revision == null ||
        id == null ||
        id.isEmpty) {
      return OwnAiChatEntry.cancelled;
    }

    OwnAiChatEntry? blocked() {
      if (!_directContext(generation, session, epoch, aiAccountId) ||
          connectedAccountId != owner ||
          _sessionRejected) {
        return OwnAiChatEntry.cancelled;
      }
      final state = ownAiDirectState(aiAccountId);
      if (state.phase != ShellOwnAiDirectPhase.ready ||
          state.enabled != true ||
          state.profileId != profile ||
          state.revision != revision ||
          state.conversationId != id) {
        return OwnAiChatEntry.cancelled;
      }
      if (_busy ||
          _refreshWork != null ||
          _refreshGeneration != refreshGeneration) {
        return OwnAiChatEntry.busy;
      }
      if (!online) return OwnAiChatEntry.unavailable;
      return null;
    }

    final before = blocked();
    if (before != null) return before;
    try {
      final direct = await session.request(
        'GET',
        Routes.directConversations,
        retryAuthentication: false,
      );
      final afterList = blocked();
      if (afterList != null) return afterList;
      final rows = direct['conversations'];
      if (rows is! List) return OwnAiChatEntry.unavailable;
      final matches = rows.whereType<Map>().where((row) => row['id'] == id);
      if (matches.length != 1) return OwnAiChatEntry.notVisible;
      final row = matches.single;
      final a = row['accountLow'];
      final b = row['accountHigh'];
      if (row['kind'] != 'direct' ||
          !((a == owner && b == aiAccountId) ||
              (b == owner && a == aiAccountId))) {
        return OwnAiChatEntry.notVisible;
      }
      final mapped = mapConversations(groups: null, directs: [row]).single;

      // Read consent last: an owner can still read retained history after revoke.
      final live = await OwnerAiDirectApi(session)
          .read(profile, retryAuthentication: false);
      final afterConsent = blocked();
      if (afterConsent != null) return afterConsent;
      if (!live.enabled ||
          live.aiProfileId != profile ||
          live.aiAccountId != aiAccountId ||
          live.revision != revision ||
          live.conversationId != id) {
        return OwnAiChatEntry.consentChanged;
      }

      // Append only a missing canonical row to the current list. Neither this
      // shortcut nor its failed checks publish an older conversation snapshot.
      final existing = _conversations.where((c) => c.id == id);
      if (existing.isNotEmpty) {
        return existing.length == 1 && existing.single.kind == 'direct'
            ? OwnAiChatEntry.ready
            : OwnAiChatEntry.notVisible;
      }
      // The host's own row proves the member pair, so the appended chat shows
      // its AI peer right away instead of the neutral label.
      final opened = _directAccountsById(<Object?>[row]);
      if (opened.isNotEmpty) {
        _directConversationAccounts = Map<String, Set<String>>.unmodifiable({
          ..._directConversationAccounts,
          ...opened,
        });
      }
      _conversations = [..._conversations, mapped];
      notifyListeners();
      return OwnAiChatEntry.ready;
    } catch (_) {
      return blocked() ?? OwnAiChatEntry.unavailable;
    }
  }

  bool _ownAiCurrentSession(int generation, HostConnection session) =>
      _current(generation) &&
      authenticated &&
      !_switching &&
      identical(connection, session);

  bool _ownAiContext(int generation, HostConnection session) =>
      _ownAiCurrentSession(generation, session) && !locked;

  /// Reads the host's own-AI directory once per session. Returns true when the
  /// read completed for this session, so the caller can stop retrying it on
  /// every refresh. A 403/offline/failed read returns false and never blocks
  /// the refresh; cached rows stay published and every host mutation still
  /// re-checks live ownership.
  Future<bool> _refreshOwnAiDirectory(
    int generation,
    HostConnection session,
  ) async {
    final interaction = ownAiDirectContext;
    if (interaction == null) return false;
    try {
      final rows = await OwnAiApi(session).list();
      if (!_ownAiContext(generation, session) ||
          !identical(ownAiDirectContext, interaction) ||
          _busy) {
        return false;
      }
      final unchanged =
          rows.length == _ownAiAccounts.length &&
          rows.indexed.every((entry) {
            final (index, row) = entry;
            final prior = _ownAiAccounts[index];
            return row.accountId == prior.accountId &&
                row.displayName == prior.displayName &&
                row.disabled == prior.disabled;
          });
      if (unchanged) return true;
      _publishOwnAi(rows);
      final credentials = _credentials;
      if (credentials != null) await _saveAndroidOwnAiDirectory(credentials);
      await _cacheOwnAiDirectory();
      await _cacheStickyDirectMembers();
      return true;
    } catch (_) {
      // A failed directory check is not evidence of ownership changes. Keep
      // the cached rows available; every host mutation checks live ownership.
      return false;
    }
  }

  /// Reads the host's local voice-vendor status (no key ever crosses the wire).
  /// Unknown/unavailable status keeps the read-aloud control hidden; a later
  /// refresh retries. Only a successful, well-formed status may enable it.
  Future<void> _refreshVoiceVendorStatus(
    int generation,
    HostConnection session,
  ) async {
    if (!_voiceVendorContext(generation, session)) return;
    try {
      final status = await VoiceApi(session).readVendorStatus();
      if (!_voiceVendorContext(generation, session)) return;
      final configured = status.assistantVoiceReady;
      if (!_voiceVendorStatusRead || configured != _voiceVendorConfigured) {
        _voiceVendorStatusRead = true;
        _voiceVendorConfigured = configured;
        notifyListeners();
      }
    } catch (_) {
      // A status read failure is not evidence of missing configuration; keep
      // the last known answer and retry on the next refresh.
    }
  }

  bool _voiceVendorContext(int generation, HostConnection session) =>
      _current(generation) &&
      authenticated &&
      !locked &&
      !_switching &&
      !_sessionRejected &&
      _online &&
      identical(connection, session);

  void _publishOwnAi(List<OwnedAiAccount> rows) {
    // A fresh list is a new ownership snapshot; never leave stale confirmations.
    _invalidateOwnAiDirect();
    _ownAiLoaded = true;
    _ownAiAccounts = [
      for (final row in rows)
        ShellOwnedAi(
          accountId: row.accountId,
          displayName: row.displayName,
          disabled: row.disabled,
        ),
    ];
    // The street cache only holds self + own-AI villas; a new ownership
    // snapshot changes which villas an offline street may include.
    _rebuildOfflineWorld();
    // A new ownership snapshot also establishes the exact set of canonical
    // sticky partitions; removed/disabled AI rows lose access immediately.
    _rebuildStickyRepositories();
  }

  void _ownAiFailure(
    Object error,
    int generation,
    HostConnection session, {
    bool creating = false,
  }) {
    if (!_ownAiCurrentSession(generation, session)) return;
    if (error is HostRequestException &&
        error.failure.code == FailureCode.unauthenticated &&
        error.failure.details['authenticationRenewalFailed'] != true) {
      _sessionRejected = true;
      // R3/G7: rejected session => no signed-in account; re-resolve the mode.
      unawaited(_resolveOfficialRuntimeMode());
      _invalidateSharedTextContext(discard: true);
      _invalidateOwnAiDirect();
      _online = false;
      _ownAiAccounts = [];
      _ownAiNotice = null;
      _ownAiLoaded = false;
      _ownAiDirectorySynced = false;
      _rebuildOfflineWorld();
      _resetVoiceVendorStatus();
      _error = '登录验证已失效，请重新登录';
      return;
    }
    if (locked) return;
    if (error is HostRequestException) {
      if (error.failure.code == FailureCode.unauthenticated) {
        if (error.failure.details['authenticationRenewalFailed'] == true) {
          _error = '登录续期暂不可用，请稍后重试';
          return;
        }
      }
      if (const {
        FailureCode.invalidArgument,
        FailureCode.forbidden,
        FailureCode.rateLimited,
        FailureCode.notFound,
        FailureCode.conflict,
      }.contains(error.failure.code)) {
        _error = error.failure.message;
        return;
      }
    }
    _error = creating ? 'AI账户创建未确认，可能已创建；请先刷新我的AI，勿重复创建' : '我的AI列表读取失败，请重试刷新';
  }

  bool _activeOwnAi(String accountId) =>
      _ownAiLoaded &&
      _ownAiAccounts.any((row) => row.accountId == accountId && !row.disabled);

  /// A message sender is one of the current human's own AI accounts only when
  /// the current ownership snapshot says so and that account is enabled. This
  /// gates the private-chat read-aloud control; it is not a consent or reply
  /// grant.
  bool _isOwnAiSender(String accountId) =>
      _ownAiAccounts.any((row) => row.accountId == accountId && !row.disabled);

  bool _directContext(
    int generation,
    HostConnection session,
    Object epoch,
    String account,
  ) =>
      _ownAiContext(generation, session) &&
      identical(_ownAiDirectEpoch, epoch) &&
      _activeOwnAi(account);

  void _publishDirect(
    String account,
    OwnerAiDirectConsentState state, {
    String? notice,
  }) {
    if (state.aiAccountId != account) throw const FormatException('AI私聊身份不匹配');
    _ownAiDirect[account] = ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.ready,
      profileId: state.aiProfileId,
      revision: state.revision,
      enabled: state.enabled,
      conversationId: state.conversationId,
      notice: notice,
    );
  }

  void _directFailure(
    Object error,
    int generation,
    HostConnection session,
    Object epoch,
    String account,
  ) {
    // Terminal auth must clear private caches even after a lock invalidated epoch.
    if (error is HostRequestException &&
        error.failure.code == FailureCode.unauthenticated) {
      _ownAiFailure(error, generation, session);
      if (!_directContext(generation, session, epoch, account)) return;
    }
    if (!_directContext(generation, session, epoch, account)) return;
    if (error is HostRequestException &&
        const {
          FailureCode.invalidArgument,
          FailureCode.forbidden,
          FailureCode.notFound,
          FailureCode.rateLimited,
        }.contains(error.failure.code)) {
      _ownAiDirect[account] = const ShellOwnAiDirectState(
        notice: '授权请求被拒绝，请刷新读取后重新确认',
      );
      _error = error.failure.message;
      return;
    }
    _ownAiDirect[account] = const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.uncertain,
      notice: '授权状态未确认，请刷新读取后重新确认；勿重复提交',
    );
    _error = 'AI私聊授权状态未确认，请刷新后重新确认';
  }

  @override
  Future<void> loadOwnAiDirectConsent(String aiAccountId) => _run(() async {
    _requireOnlineGroupSession();
    if (!_activeOwnAi(aiAccountId)) {
      _ownAiDirect.remove(aiAccountId);
      _error = '请选择当前本人名下的有效AI账户';
      return;
    }
    final generation = _generation;
    final session = connection!;
    final owner = connectedAccountId!;
    _ownAiDirectEpoch = Object();
    final epoch = _ownAiDirectEpoch;
    _ownAiDirect[aiAccountId] = const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.loading,
    );
    notifyListeners();
    if (!_directContext(generation, session, epoch, aiAccountId)) return;
    try {
      final api = OwnerAiDirectApi(session);
      final identity = await api.registerOrResolve(
        aiAccountId,
        expectedOwnerAccountId: owner,
      );
      if (!_directContext(generation, session, epoch, aiAccountId)) return;
      final state = await api.read(identity.profileId);
      if (!_directContext(generation, session, epoch, aiAccountId)) return;
      _publishDirect(aiAccountId, state);
    } catch (error) {
      _directFailure(error, generation, session, epoch, aiAccountId);
    }
  });

  @override
  Future<void> setOwnAiDirectConsent(
    String aiAccountId, {
    required String profileId,
    required int expectedRevision,
    required bool enabled,
    required Object interactionContext,
  }) => _run(() async {
    _requireOnlineGroupSession();
    final current = ownAiDirectState(aiAccountId);
    if (!_activeOwnAi(aiAccountId) ||
        !identical(interactionContext, _ownAiDirectEpoch) ||
        current.phase != ShellOwnAiDirectPhase.ready ||
        current.profileId != profileId ||
        current.revision != expectedRevision ||
        expectedRevision < 0) {
      _error = '授权状态已变化，请刷新后重新确认';
      return;
    }
    final generation = _generation;
    final session = connection!;
    // Consume the confirmation immediately. No retry, including after a 401.
    // A request already sent may still commit across lock/logout; invalidation
    // only prevents stale publication/replay, never pretends it was unsent.
    _ownAiDirectEpoch = Object();
    final epoch = _ownAiDirectEpoch;
    _ownAiDirect[aiAccountId] = const ShellOwnAiDirectState(
      phase: ShellOwnAiDirectPhase.loading,
    );
    notifyListeners();
    if (!_directContext(generation, session, epoch, aiAccountId)) return;
    final api = OwnerAiDirectApi(session);
    try {
      final state = enabled
          ? await api.open(
              profileId,
              expectedRevision: expectedRevision,
              retryAuthentication: false,
            )
          : await api.revoke(
              profileId,
              expectedRevision: expectedRevision,
              retryAuthentication: false,
            );
      if (!_directContext(generation, session, epoch, aiAccountId)) return;
      _publishDirect(aiAccountId, state);
    } catch (error) {
      if (error is HostRequestException &&
          error.failure.code == FailureCode.conflict &&
          _directContext(generation, session, epoch, aiAccountId)) {
        try {
          // Reconcile only. Never replay the mutation or profile registration.
          final state = await api.read(profileId);
          if (!_directContext(generation, session, epoch, aiAccountId)) return;
          _publishDirect(aiAccountId, state, notice: '授权版本已变化，请重新确认');
          _error = '授权版本已变化，请重新确认';
        } catch (readError) {
          _directFailure(readError, generation, session, epoch, aiAccountId);
        }
      } else {
        _directFailure(error, generation, session, epoch, aiAccountId);
      }
    }
  });

  @override
  Future<void> loadOwnAi() => _run(() async {
    _requireOnlineGroupSession();
    final generation = _generation;
    final session = connection!;
    final credentials = _credentials;
    try {
      final rows = await OwnAiApi(session).list();
      if (!_ownAiContext(generation, session)) return;
      _publishOwnAi(rows);
      _ownAiDirectorySynced = true;
      _ownAiNotice = null;
      if (credentials != null) {
        unawaited(_saveAndroidOwnAiDirectory(credentials));
      }
      await _cacheOwnAiDirectory();
      await _cacheStickyDirectMembers();
    } catch (error) {
      _ownAiFailure(error, generation, session);
    }
  });

  @override
  Future<void> removeOwnAi(String accountId) {
    final interaction = ownAiDirectContext;
    final generation = _generation;
    final session = connection;
    final target = _ownAiAccounts.where((row) => row.accountId == accountId);
    if (interaction == null || session == null || target.length != 1) {
      return Future.value();
    }
    final name = target.single.displayName;
    bool current() =>
        _ownAiContext(generation, session) &&
        identical(ownAiDirectContext, interaction);
    return _run(() async {
      if (!current() || !online) return;
      try {
        await OwnAiApi(session).remove(accountId);
      } on HostRequestException catch (error) {
        if (!current()) return;
        _error = switch (error.failure.code) {
          FailureCode.unauthenticated => '请重新连接宿主并刷新“我的 AI”。',
          FailureCode.notFound ||
          FailureCode.forbidden => '无法移除该 AI：它不存在或已不在你名下。请刷新列表。',
          _ => '移除结果未确认。请先刷新“我的 AI”，不要重复提交。',
        };
        return;
      } catch (_) {
        if (current()) _error = '移除结果未确认。请先刷新“我的 AI”，不要重复提交。';
        return;
      }
      if (!current()) return;
      // The server confirmed this one removal; do not leave an actionable
      // stale row behind if a subsequent, unrelated list request would fail.
      _ownAiAccounts = _ownAiAccounts
          .where((row) => row.accountId != accountId)
          .toList();
      _invalidateOwnAiDirect();
      _rebuildOfflineWorld();
      _ownAiNotice = '已移除「$name」。服务器上已有的聊天记录仍保留。';
      final credentials = _credentials;
      if (credentials != null) await _saveAndroidOwnAiDirectory(credentials);
      await _cacheOwnAiDirectory();
    });
  }

  @override
  Future<void> createOwnAi(String displayName) => _run(() async {
    _requireOnlineGroupSession();
    if (displayName.trim().isEmpty || displayName.length > 100) {
      throw const FormatException('名称须为1–100个字符');
    }
    final generation = _generation;
    final session = connection!;
    _ownAiNotice = null;
    final String id;
    try {
      id = await OwnAiApi(session).create(displayName);
    } catch (error) {
      _ownAiFailure(error, generation, session, creating: true);
      return;
    }
    if (!_ownAiContext(generation, session)) return;
    _ownAiNotice = 'AI账户已创建：$id。仅创建账户，回复仍需宿主配置。';
    notifyListeners();
    try {
      final rows = await OwnAiApi(session).list();
      if (_ownAiContext(generation, session)) {
        _publishOwnAi(rows);
        _ownAiDirectorySynced = true;
        await _cacheOwnAiDirectory();
        await _cacheStickyDirectMembers();
      }
    } catch (error) {
      if (error is HostRequestException &&
          error.failure.code == FailureCode.unauthenticated) {
        if (error.failure.details['authenticationRenewalFailed'] == true) {
          if (_ownAiContext(generation, session)) {
            _error = null;
            _ownAiNotice = 'AI账户已创建：$id；列表刷新失败，请刷新我的AI。';
          }
        } else {
          _ownAiFailure(error, generation, session);
        }
      } else if (_ownAiContext(generation, session)) {
        _error = null;
        _ownAiNotice = 'AI账户已创建：$id；列表刷新失败，请刷新我的AI。';
      }
    }
  });

  @override
  Future<void> createGroup(String name) => _run(() async {
    _requireOnlineGroupSession();
    final generation = _generation;
    final sessionConnection = connection!;
    final sessionShell = shell;
    // Finish any already-running list refresh before publishing the new group;
    // periodic refresh does not start while _run holds busy.
    await _refreshWork;
    if (!_current(generation) ||
        locked ||
        !authenticated ||
        !identical(connection, sessionConnection)) {
      return;
    }
    _requireOnlineGroupSession();
    if (_selected != null) await sessionShell.saveDraft(_selected!, _draft);
    if (!_current(generation) || locked || !authenticated) return;
    if (name.trim().isEmpty || name.length > 100) {
      throw const FormatException('群名须为1–100个字符');
    }
    final HostGroup group;
    try {
      group = await GroupApi(sessionConnection).createGroup(name);
    } catch (_) {
      throw const FormatException('群聊创建未确认，可能已创建；请刷新会话后再重试');
    }
    if (!_current(generation) ||
        locked ||
        !authenticated ||
        !identical(connection, sessionConnection)) {
      return;
    }
    _conversations = [
      ..._conversations.where((conversation) => conversation.id != group.id),
      ShellConversation(
        id: group.id,
        title: group.name,
        kind: 'group',
        ownerAccountId: group.ownerAccountId,
      ),
    ]..sort((left, right) => left.title.compareTo(right.title));
    unawaited(_clearAttachmentSelection());
    _selected = group.id;
    _draft = sessionShell.draftFor(group.id);
  });

  @override
  Future<void> addGroupMember(String groupId, String accountId) =>
      _run(() async {
        _requireOnlineGroupSession();
        if (_selected != groupId || !canAddMembersToSelectedGroup) {
          throw const FormatException('仅当前群主可添加成员');
        }
        final generation = _generation;
        final sessionConnection = connection!;
        await GroupApi(sessionConnection).addMember(groupId, accountId);
        if (!_current(generation) ||
            locked ||
            !authenticated ||
            !identical(connection, sessionConnection)) {
          return;
        }
      });

  @override
  Future<String?> openDirectConversation(String accountId) async {
    if (!authenticated ||
        _sessionRejected ||
        connection == null ||
        locked ||
        !_online ||
        _switching) {
      throw const DirectChatOpenException('请先解锁并连接宿主，私聊需要在线完成');
    }
    final generation = _generation;
    final sessionConnection = connection!;
    // Finish any already-running list refresh before publishing the new
    // direct row, mirroring createGroup: the append must not land in a list
    // snapshot that is about to be replaced.
    await _refreshWork;
    bool stale() =>
        !_current(generation) ||
        locked ||
        _switching ||
        _sessionRejected ||
        !authenticated ||
        !identical(connection, sessionConnection);
    if (stale()) return null;
    final Map<String, Object?> row;
    try {
      row = await sessionConnection.request(
        'POST',
        Routes.directConversations,
        body: {'accountId': accountId},
        retryAuthentication: false,
      );
    } on HostRequestException catch (error) {
      // A logout, lock or account switch during the request makes the outcome
      // irrelevant to this session; stay silent like the other stale guards.
      if (stale()) return null;
      throw switch (error.failure.code) {
        FailureCode.unauthenticated || FailureCode.forbidden =>
          const DirectChatOpenException('未认证或无权限与该好友私聊；不会自动重试'),
        FailureCode.invalidArgument ||
        FailureCode.notFound ||
        FailureCode.conflict => const DirectChatOpenException(
          '宿主未受理此私聊；请确认对方仍是好友后重试',
        ),
        _ => const DirectChatOpenException('私聊打开结果未确认；请刷新会话后重试'),
      };
    } on FormatException {
      if (stale()) return null;
      throw const DirectChatOpenException('私聊打开响应无效；请刷新会话后重试');
    } catch (_) {
      if (stale()) return null;
      throw const DirectChatOpenException('私聊打开结果未确认；请刷新会话后重试');
    }
    if (stale()) return null;
    if (row['id'] is! String ||
        (row['id'] as String).isEmpty ||
        row['kind'] != 'direct') {
      throw const DirectChatOpenException('私聊打开响应无效；请刷新会话后重试');
    }
    final mapped = mapConversations(groups: null, directs: [row]);
    if (mapped.length != 1) {
      throw const DirectChatOpenException('私聊打开响应无效；请刷新会话后重试');
    }
    final conversation = mapped.single;
    // The host is authoritative for the open; an already-known conversation
    // keeps its existing row instead of being appended twice.
    if (_conversations.any((known) => known.id == conversation.id)) {
      return conversation.id;
    }
    // Remember the host's member pair now, so the new chat shows its peer
    // before the next list refresh instead of the neutral label.
    final opened = _directAccountsById(<Object?>[row]);
    if (opened.isNotEmpty) {
      _directConversationAccounts = Map<String, Set<String>>.unmodifiable({
        ..._directConversationAccounts,
        ...opened,
      });
    }
    _conversations = [..._conversations, conversation]
      ..sort((left, right) => left.title.compareTo(right.title));
    notifyListeners();
    return conversation.id;
  }

  /// M2「已读只在实际可见时推进」：只有这条会话的聊天表面真正在屏幕上时，
  /// 本机用户的阅读才成立。判据：应用前台/resumed、未锁定、已认证且会话未失效、
  /// 未在切换账号、该会话被选中、聊天表面可见（被其它 tab/设置/覆盖路由遮住时
  /// shell 会把 [_chatVisible] 置为 false）。离线但可见的阅读仍然成立（本地读
  /// 位点 + 待补送回执）；后台、被覆盖、锁定或仅选中但未显示都不算阅读。
  bool _chatOnScreen(String conversationId) =>
      !_disposed &&
      _controllersReady &&
      authenticated &&
      !locked &&
      !_switching &&
      !_sessionRejected &&
      _voiceFlutterResumed &&
      _chatVisible &&
      _selected == conversationId;

  /// Advances the local read position (and merges its pending receipt) only
  /// while [conversationId] is actually on screen. Background, hidden, covered,
  /// locked or unselected conversations never advance this device's read here.
  ///
  /// R3/M4 定位三态：定位中（目标尚未显示）与定位失败（不可查看）都保持原阅读
  /// 位置，不推进也不释放；目标真正显示后只推进到目标 seq；只有聊天真正回到
  /// 最新边（[chatReachedNewestEdge] 或没有定位）才推进到头部。
  Future<void> _advanceVisibleRead(String? conversationId) async {
    if (conversationId == null || conversationId.isEmpty) return;
    if (!_chatOnScreen(conversationId)) return;
    if (appLockEnabled && _savedConversation != conversationId) {
      final generation = _generation;
      await _rememberConversation(conversationId);
      if (!_current(generation) || !_chatOnScreen(conversationId)) return;
    }
    final locate = _locate;
    if (locate != null && locate.conversationId == conversationId) {
      switch (locate.phase) {
        case MessageLocatePhase.locating:
        case MessageLocatePhase.unavailable:
          return;
        case MessageLocatePhase.shown:
          await _markConversationRead(conversationId, throughSeq: locate.seq);
          return;
        case MessageLocatePhase.idle:
          break;
      }
    }
    await _markConversationRead(conversationId);
  }

  @override
  Future<void> selectConversation(String id) async {
    if (_selected != id) {
      _discardVoice();
      _discardVoiceRecording();
      _transcripts.clear();
      _transcribing.clear();
      _invalidateSharedTextContext();
      unawaited(_clearAttachmentSelection());
    }
    // R3/N1: a read ceiling from a located message belongs to its own
    // conversation only. R3/M4: switching to another conversation ends the
    // three-state locate (a pending pane callback for the old conversation is
    // then stale and ignored).
    final locate = _locate;
    if (locate != null && locate.conversationId != id) {
      _clearLocate();
    }
    _selected = id;
    _draft = shell.draftFor(id);
    notifyListeners();
    // R3/N1: selecting alone no longer clears the notification row; only a real
    // read (chat actually on screen) or a recall/read bound clears it.
    // Selection stays synchronous: the durable mark and its receipt run off the
    // shell serial queue (a flush can hold it across network IO) and are guarded
    // so a stale result never publishes. M2：选中本身不是阅读——只有聊天表面
    // 真正可见时才推进本机已读；隐藏/后台/锁定时选中不产生读位点或回执。
    // 重新选中会重新检查头部，因此可见打开期间到达的消息仍能清掉角标。
    unawaited(_advanceVisibleRead(id));
  }

  /// Persists the local read position for [id] and queues its receipt in the
  /// same checkpoint. Reading is local-first: an offline open still commits the
  /// local position and keeps the receipt pending, and a reconnect/reselect
  /// retries it even when the local position is already at the head (P2-01).
  ///
  /// M2：入口与每个检查点都要求 [_chatOnScreen]，因此后台、被覆盖、锁定或
  /// 未真正显示的选中不会推进本机读位点，也不会登记回执；可见打开期间到达
  /// 的新消息由同步/流式路径在本函数中推进，并按最大值合并回执。
  ///
  /// R3/N1：[throughSeq] 是点击定位期间的已读上界（不会超过会话头部）；真实
  /// 推进后按本机读位点清除被覆盖的通知行（已读联动）。
  Future<void> _markConversationRead(String id, {int? throughSeq}) async {
    final generation = _generation;
    final sessionShell = shell;
    final sessionConnection = connection;
    final epoch = _historySyncEpoch;
    bool current() =>
        _current(generation) &&
        epoch == _historySyncEpoch &&
        _chatOnScreen(id) &&
        identical(shell, sessionShell) &&
        identical(connection, sessionConnection);
    if (sessionConnection == null || !current()) return;
    final head = sessionShell.lastSeqFor(id);
    final target = throughSeq == null || throughSeq > head ? head : throughSeq;
    if (target < 1 && sessionShell.pendingReadReceiptFor(id) < 1) return;
    final beforeRead = sessionShell.readSeqFor(id);
    if (target >= 1 && beforeRead < target) {
      try {
        await sessionShell.markRead(
          id,
          target,
          queueReceipt: true,
          checkActive: () {
            if (!current()) throw const _ReadInterrupted();
          },
        );
      } catch (_) {
        // The local checkpoint was superseded or failed; any older pending
        // receipt stays durable and is retried by a later refresh.
      }
      if (current() && sessionShell.readSeqFor(id) > beforeRead) {
        notifyListeners();
      }
    }
    if (_online) {
      await _flushReadReceipts(
        sessionConnection,
        sessionShell,
        generation,
        epoch,
        conversationId: id,
      );
    }
    if (!current()) return;
    // R3/N1 已读联动：只有真实阅读（聊天在屏）才推进通知读下界并清掉被覆盖
    // 的行；只选中、后台或锁定都不清。
    final cancels = _notificationCenter.onRead(id, sessionShell.readSeqFor(id));
    for (final cancel in cancels) {
      await _applyNotificationEffect(cancel);
    }
  }

  /// Best-effort delivery of pending read receipts (P2-01). Each conversation
  /// sends its maximum pending position; a success clears only the value that
  /// was acknowledged, so a read that advanced while the request was in flight
  /// stays pending and is sent next. Failures keep the pending value for a
  /// later refresh/reconnect; a permanently invisible conversation is dropped
  /// instead of being retried forever. Never throws and never marks the session
  /// offline.
  /// Serializes receipt flushes so a rapid reselect or a concurrent refresh
  /// waits for the in-flight acknowledgement instead of sending the same value
  /// twice. Later callers then re-read the pending maximum (possibly zero).
  ///
  /// Only an in-flight flush is ever chained, and the link is dropped as soon
  /// as it settles. A completed future created in another zone (a widget test
  /// builds the runtime inside `FakeAsync`, a real session builds it in the
  /// live zone) must never become the link that stalls a later flush.
  Future<void> _flushReadReceipts(
    HostConnection sessionConnection,
    ClientShellController sessionShell,
    int generation,
    int epoch, {
    String? conversationId,
  }) {
    final previous = _readReceiptFlush;
    final Future<void> next;
    if (previous == null) {
      next = _flushReadReceiptsNow(
        sessionConnection,
        sessionShell,
        generation,
        epoch,
        conversationId: conversationId,
      );
    } else {
      next = previous.then(
        (_) => _flushReadReceiptsNow(
          sessionConnection,
          sessionShell,
          generation,
          epoch,
          conversationId: conversationId,
        ),
        onError: (Object _) => _flushReadReceiptsNow(
          sessionConnection,
          sessionShell,
          generation,
          epoch,
          conversationId: conversationId,
        ),
      );
    }
    _readReceiptFlush = next;
    return next.whenComplete(() {
      if (identical(_readReceiptFlush, next)) _readReceiptFlush = null;
    });
  }

  Future<void> _flushReadReceiptsNow(
    HostConnection sessionConnection,
    ClientShellController sessionShell,
    int generation,
    int epoch, {
    String? conversationId,
  }) async {
    bool sessionCurrent() =>
        _current(generation) &&
        epoch == _historySyncEpoch &&
        authenticated &&
        !locked &&
        !_switching &&
        !_sessionRejected &&
        identical(shell, sessionShell) &&
        identical(connection, sessionConnection) &&
        _online;
    if (!sessionCurrent()) return;
    final pending = sessionShell.pendingReadReceipts;
    final ids = conversationId == null
        ? pending.keys.toList(growable: false)
        : (pending.containsKey(conversationId)
              ? <String>[conversationId]
              : const <String>[]);
    for (final id in ids) {
      while (sessionCurrent()) {
        final seq = sessionShell.pendingReadReceiptFor(id);
        if (seq < 1) break;
        // The host accepted this value earlier while the session could not
        // write (lock or a brief offline race). Clear the durable pending entry
        // now without sending the same receipt again.
        if (generation == _confirmedReceiptGeneration &&
            (_confirmedReadReceipts[id] ?? 0) >= seq) {
          try {
            await sessionShell.confirmReadReceipt(
              id,
              seq,
              checkActive: _confirmReceiptActive(
                generation,
                epoch,
                sessionShell,
                sessionConnection,
              ),
            );
            _confirmedReadReceipts.remove(id);
          } catch (_) {
            return;
          }
          continue;
        }
        try {
          await sessionConnection.request(
            'POST',
            Routes.messageAck.replaceAll(
              '{conversationId}',
              Uri.encodeComponent(id),
            ),
            body: {'seq': seq},
          );
        } on HostRequestException catch (error) {
          if (!sessionCurrent()) return;
          final code = error.failure.code;
          if (code == FailureCode.notFound ||
              code == FailureCode.forbidden ||
              code == FailureCode.invalidArgument) {
            // The conversation is no longer visible (or the host permanently
            // rejects the receipt): do not retry it on every refresh.
            try {
              await sessionShell.confirmReadReceipt(id, seq);
            } catch (_) {
              return;
            }
          }
          break;
        } catch (_) {
          // Transient/offline: keep the pending maximum for the next attempt.
          break;
        }
        // The ack succeeded while the same account session is still open, even
        // if a lock incremented the history epoch or the connection briefly
        // reported offline. A different session (logout/switch/account epoch)
        // must not clear or resend through this shell's state.
        final sameSession =
            _current(generation) &&
            authenticated &&
            !_switching &&
            !_sessionRejected &&
            identical(shell, sessionShell) &&
            identical(connection, sessionConnection);
        if (!sameSession) return;
        if (!sessionCurrent()) {
          // The host accepted the receipt, but a lock or offline transition
          // landed before the checkpoint could clear it. Remember the value for
          // this session generation so the next allowed flush clears it
          // silently; a restart before then may resend it once (idempotent).
          if (_confirmedReceiptGeneration != generation) {
            _confirmedReceiptGeneration = generation;
            _confirmedReadReceipts.clear();
          }
          if (seq > (_confirmedReadReceipts[id] ?? 0)) {
            _confirmedReadReceipts[id] = seq;
          }
          return;
        }
        try {
          await sessionShell.confirmReadReceipt(
            id,
            seq,
            checkActive: _confirmReceiptActive(
              generation,
              epoch,
              sessionShell,
              sessionConnection,
            ),
          );
        } catch (_) {
          return;
        }
      }
    }
  }

  /// Checkpoint guard for clearing a read receipt: the session must still be
  /// authenticated and unlocked; being briefly offline does not discard a
  /// confirmation already accepted by the host.
  void Function() _confirmReceiptActive(
    int generation,
    int epoch,
    ClientShellController sessionShell,
    HostConnection sessionConnection,
  ) => () {
    if (!_current(generation) ||
        epoch != _historySyncEpoch ||
        !authenticated ||
        locked ||
        _switching ||
        _sessionRejected ||
        !identical(shell, sessionShell) ||
        !identical(connection, sessionConnection)) {
      throw const _ReadInterrupted();
    }
  };

  @override
  void updateDraft(String value) {
    _draft = value;
    final selected = _selected;
    if (selected != null) {
      final generation = _generation;
      _draftRevisions.update(
        selected,
        (revision) => revision + 1,
        ifAbsent: () => 1,
      );
      // Schedule the save before listeners can request a send of this draft.
      unawaited(
        shell.saveDraft(selected, value).catchError((Object e) {
          if (!_current(generation)) return;
          _error = '草稿保存失败';
          notifyListeners();
        }),
      );
    }
    notifyListeners();
  }

  // ---- 乐观回显（本地发送行）与对账 --------------------------------------

  /// Adds the local echo of one send. The caller rebuilds the chat in the same
  /// frame, so the user's own bubble is on screen before any checkpoint, flush
  /// or history read happens.
  _OptimisticSend _beginOptimisticSend(
    String conversationId,
    MessageKind kind,
    Map<String, Object?> body,
  ) {
    final echo = _OptimisticSend(
      localId: 'echo-${++_optimisticSequence}',
      conversationId: conversationId,
      kind: kind,
      body: body,
      baselineSeq: shell.lastSeqFor(conversationId),
    );
    _optimisticSends.add(echo);
    return echo;
  }

  /// Drops every local echo of [conversationId] whose canonical row is cached.
  /// A row that carries the outbox idempotency key matches exactly; otherwise
  /// the oldest echo with the same sender, kind and body is the one that row
  /// replaces.
  void _reconcileOptimisticSends(
    String conversationId, [
    ClientShellController? sessionShell,
  ]) {
    final target = sessionShell ?? shell;
    if (_optimisticSends.isEmpty) return;
    // A permanently failed send is represented by its failure row from now on.
    final dropped = {for (final drop in target.dropped) drop.item.clientMsgId};
    _optimisticSends.removeWhere(
      (echo) => echo.clientMsgId != null && dropped.contains(echo.clientMsgId),
    );
    final rows = target.messagesFor(conversationId);
    if (rows.isEmpty) return;
    final self = connectedAccountId;
    _optimisticSends.removeWhere((echo) {
      if (echo.conversationId != conversationId) return false;
      for (final row in rows) {
        if (row.seq <= echo.baselineSeq) continue;
        if (self == null || row.senderId != self) continue;
        if (row.kind != echo.kind) continue;
        final clientMsgId = _clientMsgIdOf(row);
        if (clientMsgId != null) {
          if (echo.clientMsgId != null && clientMsgId == echo.clientMsgId) {
            return true;
          }
          continue;
        }
        if (_sameEchoBody(row.body, echo.body)) return true;
      }
      return false;
    });
  }

  /// Merges the canonical rows the host returned with its send
  /// acknowledgements, so an accepted send shows its real row without waiting
  /// for the next history read.
  Future<void> _applyAcknowledgedRows(
    ClientShellController sessionShell,
    int generation,
  ) async {
    if (_acknowledgedRows.isEmpty) return;
    final rows = Map<String, MessageEventFrame>.of(_acknowledgedRows);
    _acknowledgedRows.clear();
    for (final row in rows.values) {
      if (!_current(generation) || !identical(shell, sessionShell)) return;
      try {
        await sessionShell.acceptMessage(
          row,
          checkActive: () {
            if (!_canSync(generation, _historySyncEpoch)) {
              throw const _SyncInterrupted();
            }
          },
        );
      } catch (_) {
        // The send stays accepted; the next sync reads the row back.
      }
      _reconcileOptimisticSends(row.conversationId);
      // M2：本机发送的规范行进入缓存后，若该聊天确实可见，读位点随用户可见
      // 的头部推进（自己的消息不计未读，但读位点仍需覆盖它）。
      await _advanceVisibleRead(row.conversationId);
    }
  }

  static String? _clientMsgIdOf(MessageEventFrame row) {
    final fromPayload = row.payload()['clientMsgId'];
    if (fromPayload is String && fromPayload.isNotEmpty) return fromPayload;
    final fromBody = row.body['clientMsgId'];
    if (fromBody is String && fromBody.isNotEmpty) return fromBody;
    return null;
  }

  static bool _sameEchoBody(
    Map<String, Object?> canonical,
    Map<String, Object?> echo,
  ) {
    final canonicalText = canonical['text'];
    final echoText = echo['text'];
    if (canonicalText is String && echoText is String) {
      return canonicalText == echoText;
    }
    try {
      return jsonEncode(canonical) == jsonEncode(echo);
    } on Object {
      return false;
    }
  }

  @override
  Future<void> retryFailedMessage(String clientMsgId) => _run(() async {
    if (locked || !authenticated || clientMsgId.isEmpty) return;
    final generation = _generation;
    final sessionShell = shell;
    DroppedMessage? drop;
    for (final candidate in sessionShell.dropped) {
      if (candidate.item.clientMsgId == clientMsgId &&
          !_supersededDrops.contains(candidate)) {
        drop = candidate;
        break;
      }
    }
    if (drop == null) return;
    // The same clientMsgId keeps the host's idempotency key, so a retry can
    // never create a second row for a message the host already accepted.
    _supersededDrops.add(drop);
    try {
      await sessionShell.enqueueWithClientId(
        drop.item.conversationId,
        clientMsgId,
        drop.item.kind,
        drop.item.body,
      );
    } catch (_) {
      _supersededDrops.remove(drop);
      rethrow;
    }
    if (!_current(generation) || !identical(shell, sessionShell)) return;
    notifyListeners();
    if (_online && !locked) {
      await sessionShell.flush();
      await _applyAcknowledgedRows(sessionShell, generation);
      _reconcileOptimisticSends(drop.item.conversationId);
      notifyListeners();
    }
  });

  // ---- 宿主事件流（message.event / ai.reply.delta）------------------------

  /// Opens the host event stream for the current session when it is not already
  /// connecting or ready. The 1.2 s foreground read and the 15 s refresh stay
  /// in place as the fallback for an old host or a dropped stream.
  void _startEventStream() {
    if (_disposed || _streamConnecting || _streamReady) return;
    if (!authenticated || locked || _switching || _sessionRejected) return;
    final transport = connection;
    if (transport == null) return;
    final generation = _generation;
    final epoch = ++_streamEpoch;
    _streamConnecting = true;
    unawaited(_connectEventStream(transport, epoch, generation));
  }

  bool _streamCurrent(HostConnection transport, int epoch, int generation) =>
      !_disposed &&
      generation == _generation &&
      epoch == _streamEpoch &&
      identical(connection, transport);

  Future<void> _connectEventStream(
    HostConnection transport,
    int epoch,
    int generation,
  ) async {
    try {
      await transport.connectStream(
        (frame) => _onStreamFrame(
          transport,
          epoch,
          generation,
          frame.id,
          frame.type.wire,
          frame.payload(),
        ),
        () => _onStreamClosed(transport, epoch, generation),
        onUndecoded: (envelope) {
          final type = envelope['type'];
          if (type is! String) return;
          final id = envelope['id'];
          final payload = envelope['payload'];
          _onStreamFrame(
            transport,
            epoch,
            generation,
            id is String ? id : '',
            type,
            payload is Map
                ? Map<String, Object?>.from(payload)
                : const <String, Object?>{},
          );
        },
      );
    } catch (_) {
      _streamConnecting = false;
      _scheduleStreamReconnect(transport, epoch, generation);
      return;
    }
    if (!_streamCurrent(transport, epoch, generation)) {
      _streamConnecting = false;
      await transport.closeStream();
      return;
    }
    _streamConnection = transport;
    _streamConnecting = false;
    final accountId = connectedAccountId;
    final deviceId = _credentials?.deviceId;
    if (accountId == null || deviceId == null) {
      _stopEventStream();
      return;
    }
    // The host delivers no event before it accepted this handshake.
    transport.sendStreamFrame(
      HelloFrame(
        id: 'hello-${DateTime.now().microsecondsSinceEpoch}',
        at: DateTime.now().toUtc(),
        deviceId: deviceId,
        accountId: accountId,
        lastSeq: {
          for (final conversation in _conversations)
            conversation.id: shell.lastSeqFor(conversation.id),
        },
      ),
    );
  }

  void _onStreamFrame(
    HostConnection transport,
    int epoch,
    int generation,
    String id,
    String wire,
    Map<String, Object?> payload,
  ) {
    if (!_streamCurrent(transport, epoch, generation)) return;
    switch (wire) {
      case 'ready':
        _streamReady = true;
        _streamAttempts = 0;
        // R3/N2: reconnect is a fresh chance to drain buffered hints and the
        // offline receipt queue (the host may have been unreachable before).
        unawaited(_runPushOnline(generation));
      case 'ping':
        // The host closes a connection that stays silent, so every ping is
        // answered with its own id.
        transport.sendStreamFrame(
          PongFrame(
            id: id.isEmpty
                ? 'pong-${DateTime.now().microsecondsSinceEpoch}'
                : id,
            at: DateTime.now().toUtc(),
          ),
        );
      case 'pong':
        return;
      case 'error':
        _onStreamClosed(transport, epoch, generation);
      case 'message.event':
        unawaited(_applyStreamMessage(transport, generation, payload));
      case 'message.revision':
        unawaited(_applyStreamRevision(transport, generation, payload));
      case 'message.read':
        unawaited(_applyStreamRead(transport, generation, payload));
      case 'ai.reply.delta':
        _applyAiReplyDelta(payload);
      case 'world.snapshot' || 'world.event':
        // R3/W3：home:true 的室内首页帧只进 HomeSyncController，街区帧只进
        // WorldSyncController；属于室内空间的事件同时喂给首页控制器。
        routeWorldStreamFrame(
          wire,
          payload,
          worldSync: worldSync,
          homeSync: homeSync,
        );
      default:
        return;
    }
  }

  void _onStreamClosed(HostConnection transport, int epoch, int generation) {
    if (!_streamCurrent(transport, epoch, generation)) return;
    _streamReady = false;
    _streamConnecting = false;
    _streamConnection = null;
    // 推送断开：室内内景立即标记冻结（权威冻结时刻仍是最后的 tServer），
    // 重连后的新快照会解冻；不把冻结伪装成撤权，也不清空场景。
    homeSync.onConnectionLost();
    _scheduleStreamReconnect(transport, epoch, generation);
  }

  void _scheduleStreamReconnect(
    HostConnection transport,
    int epoch,
    int generation,
  ) {
    if (!_streamCurrent(transport, epoch, generation)) return;
    _streamReconnect?.cancel();
    // Bounded exponential backoff: 1 s, 2 s, 4 s … capped at 32 s. The
    // foreground read and the periodic refresh keep delivering meanwhile.
    final shift = _streamAttempts < 5 ? _streamAttempts : 5;
    _streamAttempts++;
    _streamReconnect = Timer(Duration(seconds: 1 << shift), () {
      _streamReconnect = null;
      if (!_streamCurrent(transport, epoch, generation)) return;
      unawaited(transport.closeStream());
      _startEventStream();
    });
  }

  void _stopEventStream() {
    _streamEpoch++;
    _streamConnecting = false;
    _streamReady = false;
    _streamAttempts = 0;
    _streamReconnect?.cancel();
    _streamReconnect = null;
    final transport = _streamConnection;
    _streamConnection = null;
    if (transport != null) unawaited(transport.closeStream());
  }

  /// Merges one pushed message like a sync row: seq order, dedupe and gap
  /// repair all stay with the shell cursor. Conversations this session cannot
  /// see are left to the periodic refresh.
  Future<void> _applyStreamMessage(
    HostConnection transport,
    int generation,
    Map<String, Object?> payload,
  ) async {
    final conversationId = payload['conversationId'];
    if (conversationId is! String || conversationId.isEmpty) return;
    if (!_current(generation) || !identical(connection, transport)) return;
    if (conversationId != _selected &&
        !_conversations.any(
          (conversation) => conversation.id == conversationId,
        )) {
      return;
    }
    final MessageEventFrame message;
    try {
      message = transport.decodeMessage(payload);
    } on FormatException {
      return;
    }
    final sessionShell = shell;
    final MergeOutcome outcome;
    try {
      outcome = await sessionShell.acceptMessage(
        message,
        checkActive: () {
          if (!_canSync(generation, _historySyncEpoch)) {
            throw const _SyncInterrupted();
          }
        },
      );
    } catch (_) {
      return;
    }
    if (!_current(generation)) return;
    _reconcileOptimisticSends(conversationId);
    _clearAiDraftsForRow(message);
    // M2：只有真正可见的打开聊天才推进已读；后台/隐藏接收不产生读位点。
    await _advanceVisibleRead(conversationId);
    notifyListeners();
    if (outcome != MergeOutcome.applied) return;
    // M2「撤回早于原文」：通知必须读取 pending 修订合并后的有效行，而不是
    // 事件里的旧载荷；撤回的消息绝不以旧正文进入通知预览。缺口行由随后的
    // 差集页负责通知，这里不重复发送。
    final stored = sessionShell
        .messagesFor(conversationId)
        .where((row) => row.seq == message.seq)
        .firstOrNull;
    if (stored != null && stored.body['recalled'] != true) {
      // R3/N2: the effective persisted row is a `received` fact (only foreign,
      // non-recalled rows are recorded). The hint that may have woken the
      // client is not delivery; this row is.
      final receiptAccount = connectedAccountId;
      if (receiptAccount != null) {
        await _recordReceivedMessages(
          [stored],
          accountId: receiptAccount,
          generation: generation,
        );
      }
      if (!_current(generation)) return;
      unawaited(_maybeNotifyMessage(stored));
    }
  }

  /// Merges one pushed edit/recall row (P1-03).
  ///
  /// Revisions keep the original `seq`, so they never advance the read cursor and
  /// are merged by message identity + revision instead. A recall is terminal:
  /// a stale or out-of-order older event can never make the removed text
  /// reappear. The revision cursor is not advanced here: the next sync reads the
  /// same revision again and is idempotent, so a dropped event cannot leave a
  /// permanent hole.
  Future<void> _applyStreamRevision(
    HostConnection transport,
    int generation,
    Map<String, Object?> payload,
  ) async {
    final conversationId = payload['conversationId'];
    if (conversationId is! String || conversationId.isEmpty) return;
    if (!_current(generation) || !identical(connection, transport)) return;
    if (conversationId != _selected &&
        !_conversations.any(
          (conversation) => conversation.id == conversationId,
        )) {
      return;
    }
    final MessageEventFrame row;
    try {
      row = transport.decodeMessage(payload);
    } on FormatException {
      return;
    }
    if (row.revision < 1) return;
    final sessionShell = shell;
    try {
      await sessionShell.applyMessageRevisions(
        conversationId,
        [row],
        checkActive: () {
          if (!_canSync(generation, _historySyncEpoch)) {
            throw const _SyncInterrupted();
          }
        },
      );
    } catch (_) {
      return;
    }
    if (!_current(generation)) return;
    // R3/N1 撤回/编辑联动：通知行按合并后的有效行收敛。
    await _applyNotificationRevision(sessionShell, row);
    notifyListeners();
  }

  /// Merges one pushed account+conversation merged read upper bound (P2-01).
  ///
  /// The event only moves the unread ceiling (monotonically, stale values are
  /// ignored); it never marks this user as having read on this device and never
  /// queues a receipt. A conversation this session does not know yet is left
  /// to the next sync/refresh, which carries the same bound.
  Future<void> _applyStreamRead(
    HostConnection transport,
    int generation,
    Map<String, Object?> payload,
  ) async {
    final conversationId = payload['conversationId'];
    final accountReadSeq = payload['accountReadSeq'];
    if (conversationId is! String ||
        conversationId.isEmpty ||
        accountReadSeq is! int ||
        accountReadSeq < 0) {
      return;
    }
    if (!_current(generation) || !identical(connection, transport)) return;
    if (conversationId != _selected &&
        !_conversations.any(
          (conversation) => conversation.id == conversationId,
        )) {
      return;
    }
    final sessionShell = shell;
    try {
      await sessionShell.applyAccountRead(
        conversationId,
        accountReadSeq,
        checkActive: () {
          if (!_canSync(generation, _historySyncEpoch)) {
            throw const _SyncInterrupted();
          }
        },
      );
    } catch (_) {
      return;
    }
    if (!_current(generation)) return;
    // R3/N1 已读联动：另一台设备的账号已读上界同样清掉被覆盖的通知行。
    await _applyNotificationRead(conversationId, accountReadSeq);
    notifyListeners();
  }

  // ---- S1 Android message notifications ------------------------------------

  Future<void> _ensureForegroundService() async {
    if (!_androidNative ||
        _foregroundServiceStarted ||
        !authenticated ||
        locked) {
      return;
    }
    _foregroundServiceStarted = true;
    try {
      await native.invoke<bool>('setForegroundService', {'enabled': true});
    } catch (_) {
      // A platform that refuses the start is not evidence that the host is
      // unreachable; a later refresh retries.
      _foregroundServiceStarted = false;
    }
  }

  void _recordSyncNotificationCandidate(MessageEventFrame message) {
    final previous = _syncNotificationCandidates[message.conversationId];
    if (previous == null || message.seq >= previous.seq) {
      _syncNotificationCandidates[message.conversationId] = message;
    }
  }

  Future<void> _flushSyncNotificationCandidates() async {
    if (_syncNotificationCandidates.isEmpty) return;
    final pending = Map<String, MessageEventFrame>.of(
      _syncNotificationCandidates,
    );
    _syncNotificationCandidates.clear();
    final sessionShell = shell;
    for (final message in pending.values) {
      // M2：整轮同步结束前，后续页的修订/撤回可能已经改了这条消息；通知
      // 只能使用最终缓存里的有效行。被撤回或已不在缓存的行绝不预览旧正文。
      final stored = sessionShell
          .messagesFor(message.conversationId)
          .where((row) => row.seq == message.seq)
          .firstOrNull;
      if (stored == null || stored.body['recalled'] == true) continue;
      await _maybeNotifyMessage(stored);
    }
  }

  Future<void> _maybeNotifyMessage(MessageEventFrame message) async {
    // 撤回是终态，且撤回后的行不是用户可见的新消息：通知无论来自哪条路径
    // 都不得预览旧正文。
    if (message.body['recalled'] == true) return;
    final decision = _notificationCenter.offerMessage(
      conversationId: message.conversationId,
      seq: message.seq,
      messageId: message.messageId,
      revision: message.revision,
      senderId: message.senderId,
      selfAccountId: connectedAccountId ?? '',
      kindWire: message.kind.wire,
      body: message.body,
      conversationTitle: _conversationTitleFor(message.conversationId),
      appForeground: _voiceFlutterResumed,
      locked: locked,
      hideNotificationBody: appLock.hideNotificationBody,
      unread: _unreadFor(message.conversationId),
      // R3/N1 当前会话免弹：目标会话确实在屏（前台+未锁+聊天可见+选中）时
      // 连系统通知都不发，去重水位仍推进；后台/其它会话才允许弹出。
      inCurrentConversation: _chatOnScreen(message.conversationId),
      systemAllowed: _androidNative && _notificationPermission != false,
    );
    await _applyNotificationDecision(decision);
  }

  Future<void> _applyNotificationDecision(NotificationDecision decision) async {
    final effect = decision.effect;
    if (effect == null) return;
    await _applyNotificationEffect(effect);
  }

  Future<void> _applyNotificationEffect(NotificationEffect effect) async {
    switch (effect.kind) {
      case NotificationEffectKind.show:
        final intent = effect.intent;
        if (intent != null) {
          await _postNotificationIntent(intent, silent: effect.silent);
        }
      case NotificationEffectKind.cancel:
        await _cancelNotificationEffect(effect);
    }
    // R3/N2: the N1 ledger is the single authority for which rows may still
    // surface; publish the resulting neutral snapshot to the native worker.
    _schedulePushNativePublish();
  }

  /// Posts or updates one conversation-target intent through
  /// `showMessageNotificationVerified` (preferred) with a legacy
  /// `showMessageNotification` fallback for older native builds. Only verified
  /// `posted` evidence (or the legacy `true`) records a `displayed` receipt; a
  /// denial, a duplicate, `submitted` without an active row, or an exception
  /// records nothing. The payload carries the N1 channel, dedupe key, revision,
  /// account and locate fields; message copy never enters the receipt queue.
  Future<void> _postNotificationIntent(
    NotificationIntent intent, {
    bool silent = false,
  }) async {
    if (!_androidNative || _notificationPermission == false) return;
    if (intent.target.kind != NotificationTargetKind.conversation) return;
    final payload = <String, Object?>{
      ...intent.toPlatformPayload(),
      if (silent) 'silent': true,
    };
    Object? verified;
    try {
      verified = await native.invoke<Object?>(
        'showMessageNotificationVerified',
        payload,
      );
    } on MissingPluginException {
      verified = null;
    } on PlatformException {
      // A refused platform call is not display evidence.
      return;
    } catch (_) {
      return;
    }
    if (verified is Map) {
      final status = verified['status'];
      if (status == 'posted') {
        await _recordDisplayedReceipt(intent);
      }
      // duplicate / denied / channel_disabled / invalid / failed / submitted:
      // no displayed evidence; never retried as a replay.
      return;
    }
    if (verified != null) return;
    // Older native build: fall back to the S1 boolean method and treat true
    // as the (comparatively weaker) display evidence it always meant.
    try {
      final shown = await native.invoke<bool>(
        'showMessageNotification',
        payload,
      );
      if (shown == true) {
        await _recordDisplayedReceipt(intent);
      }
    } on PlatformException {
      // A denied/revoked permission or a platform race is not an error the
      // user must see; the next candidate retries after the callback arrives.
    } catch (_) {
      // Local notification is best-effort and must never disturb delivery.
    }
  }

  Future<void> _cancelNotificationEffect(NotificationEffect effect) async {
    if (!_androidNative) return;
    final conversationId = effect.conversationId;
    if (conversationId == null || conversationId.isEmpty) return;
    try {
      await native.invoke<void>('cancelMessageNotifications', {
        'conversationId': conversationId,
        if (effect.channel != null) 'channel': effect.channel!.wire,
      });
    } catch (_) {
      // Clearing a vanished notification is not an error.
    }
  }

  /// Clears every message row; used when the active account changes so the
  /// old account's previews never stay on the lock screen.
  Future<void> _cancelAllMessageNotifications() async {
    if (!_androidNative) return;
    try {
      await native.invoke<void>(
        'cancelMessageNotifications',
        const <String, Object?>{},
      );
    } catch (_) {
      // Clearing vanished rows is not an error.
    }
  }

  /// R3/N1 撤回/编辑联动：按合并后的有效行处理一条修订。撤回是终态，直接登记
  /// 并取消被展示的行；编辑只在该消息正是当前展示行时原地静默更新。编辑早于
  /// 原文（行尚未入缓存）时不产生任何行，也不占用去重修订。
  Future<void> _applyNotificationRevision(
    ClientShellController sessionShell,
    MessageEventFrame row,
  ) async {
    final stored = sessionShell
        .messagesFor(row.conversationId)
        .where((entry) => entry.seq == row.seq)
        .firstOrNull;
    final effective = stored ?? row;
    if (effective.body['recalled'] == true) {
      await _applyNotificationRecall(
        row.conversationId,
        row.seq,
        effective.revision,
      );
      return;
    }
    if (stored == null) return;
    final effect = _notificationCenter.onEditMessage(
      conversationId: stored.conversationId,
      seq: stored.seq,
      messageId: stored.messageId,
      revision: stored.revision,
      senderId: stored.senderId,
      selfAccountId: connectedAccountId ?? '',
      kindWire: stored.kind.wire,
      body: stored.body,
      conversationTitle: _conversationTitleFor(stored.conversationId),
      locked: locked,
      hideNotificationBody: appLock.hideNotificationBody,
      unread: _unreadFor(stored.conversationId),
      inCurrentConversation: _chatOnScreen(stored.conversationId),
    );
    if (effect != null) await _applyNotificationEffect(effect);
  }

  Future<void> _applyNotificationRecall(
    String conversationId,
    int seq,
    int revision,
  ) async {
    final cancel = _notificationCenter.onRecall(
      conversationId: conversationId,
      seq: seq,
      revision: revision,
    );
    if (cancel != null) await _applyNotificationEffect(cancel);
  }

  /// R3/N1 已读联动：读上界（本机真实阅读或跨设备账号已读）推进后清掉被覆盖
  /// 的通知行，并让之后到达的被覆盖消息保持抑制。
  Future<void> _applyNotificationRead(
    String conversationId,
    int readSeq,
  ) async {
    if (readSeq < 1) return;
    final cancels = _notificationCenter.onRead(conversationId, readSeq);
    for (final cancel in cancels) {
      await _applyNotificationEffect(cancel);
    }
  }

  // ---- R3/N2 push delivery, receipts and native compensation ----------------

  /// Serializes native push-state mutations (clear / adopt / publish) so a
  /// slow publish of an old account can never land after the new account's
  /// clear or overwrite its snapshot.
  Future<void> _pushSerial(Future<void> Function() action) {
    final next = _pushChain.then((_) => action());
    _pushChain = next.then((_) {}, onError: (Object _) {});
    return next;
  }

  void _schedulePushNativePublish() {
    if (!_androidNative || _pushDisposed) return;
    unawaited(_pushSerial(_publishPushNativeNow));
  }

  void _rememberPushHint(String ref) {
    _handledPushHints.remove(ref);
    _handledPushHints.add(ref);
    while (_handledPushHints.length > 128) {
      _handledPushHints.removeAt(0);
    }
  }

  void _bufferPushHint(PushIncomingHint hint) {
    if (_pendingPushHints.any((entry) => entry.ref == hint.ref)) return;
    if (_pendingPushHints.length >= 16) _pendingPushHints.removeAt(0);
    _pendingPushHints.add(hint);
  }

  /// Inbound vendor channel hints. While no usable session exists the hint is
  /// buffered (bounded) and handled once the session becomes ready; a hint for
  /// an old account is dropped by the host's 404 on the delivery lookup.
  void _onPushHint(PushIncomingHint hint) {
    if (_pushDisposed) return;
    final account = connectedAccountId;
    if (account == null ||
        connection == null ||
        _pushActiveAccount != account ||
        locked) {
      if (account != null) _bufferPushHint(hint);
      return;
    }
    unawaited(_handlePushHint(hint));
  }

  /// Applies one account transition (login, account switch, logout) to the
  /// local push state. Network unregistration of the previous binding is done
  /// by the caller that still owns the old connection before it closes.
  Future<void> _onPushAccountChanged({
    required String? previousAccount,
    required String? nextAccount,
  }) async {
    if (_pushDisposed) return;
    if (previousAccount != null) {
      _pendingPushHints.clear();
      _pushHintsInFlight.clear();
      _handledPushHints.clear();
      // Immediate local invalidation: the old account's durable receipt queue,
      // native binding/snapshot/pending hints/worker receipts are cleared
      // before any new-account state is written.
      await _pushLedger?.clear();
      await _pushBridge.clear();
      await _pushChannel.detach();
    }
    final ledger = _pushLedger;
    if (nextAccount == null || ledger == null || _pushDisposed) return;
    if (_pushActiveAccount != nextAccount) return;
    await ledger.adoptAccount(nextAccount);
    if (_pushDisposed || _pushActiveAccount != nextAccount) return;
    await _pushChannel.attach();
    await _publishPushNativeNow();
    unawaited(_consumeNativePushPending());
    unawaited(_ensurePushBinding());
  }

  /// Publishes the current binding + neutral N1 snapshot to the native store.
  /// `generation` is the active binding generation, or 0 when the channel is
  /// unavailable and only sync-path receipts are possible.
  Future<void> _publishPushNativeNow() async {
    if (_pushDisposed || !_androidNative) return;
    final account = connectedAccountId;
    final ledger = _pushLedger;
    if (account == null || ledger == null || _pushActiveAccount != account) {
      return;
    }
    final now = DateTime.now().toUtc();
    final binding = _pushBinding;
    final activeBinding =
        binding != null && binding.isActive && binding.accountId == account
        ? binding
        : null;
    final snapshot = PushSnapshotCodec.build(
      accountId: account,
      generation: activeBinding?.generation ?? 0,
      nowMs: now.millisecondsSinceEpoch,
      rows: _notificationCenter.activeRows,
    );
    // Only neutral metadata leaves Dart here; the snapshot builder has no
    // title/body field and the worker never reads copy from it.
    await _pushBridge.publish(
      binding: activeBinding?.toJson(),
      snapshot: snapshot,
    );
  }

  Future<String> _readPushAppVersion() async {
    if (_pushAppVersionRead) return _pushAppVersion;
    _pushAppVersionRead = true;
    try {
      final raw = await native.invoke<Object?>('getAppVersion');
      if (raw is Map && raw['versionName'] is String) {
        final name = raw['versionName'] as String;
        if (name.isNotEmpty && name.length <= 64) _pushAppVersion = name;
      }
    } catch (_) {
      // Version is optional metadata for the binding.
    }
    return _pushAppVersion;
  }

  /// Probes/refreshes the vendor token and registers (or rotates) the current
  /// device binding when — and only when — the channel reports available.
  /// Unavailable means no binding at all; a failed registration is retried on
  /// the next proven-online refresh. A token rotation produces a new binding
  /// generation and a freshly published snapshot.
  Future<void> _ensurePushBinding() async {
    if (_pushDisposed || !_androidNative || _pushBindingInFlight) return;
    final account = connectedAccountId;
    final conn = connection;
    if (account == null || conn == null || _pushActiveAccount != account) {
      return;
    }
    _pushBindingInFlight = true;
    try {
      final state = await _pushChannel.refreshToken();
      if (_pushDisposed ||
          connectedAccountId != account ||
          !identical(connection, conn) ||
          _pushActiveAccount != account) {
        return;
      }
      if (!state.available) return;
      final registration = state.registration(
        appVersion: await _readPushAppVersion(),
      );
      if (registration == null) return;
      if (_pushDisposed ||
          connectedAccountId != account ||
          !identical(connection, conn) ||
          _pushActiveAccount != account) {
        return;
      }
      final existing = _pushBinding;
      if (existing != null &&
          existing.isActive &&
          existing.accountId == account &&
          _pushRegisteredToken == state.token) {
        return;
      }
      final binding = await PushApi(conn).registerDevice(registration);
      if (_pushDisposed ||
          connectedAccountId != account ||
          !identical(connection, conn) ||
          _pushActiveAccount != account) {
        return;
      }
      if (binding.accountId != account) return;
      _pushBinding = binding;
      _pushRegisteredToken = state.token;
      _schedulePushNativePublish();
    } catch (_) {
      // Offline / host error / malformed reply: keep no local binding and retry
      // on a later refresh. No receipt or notification is fabricated here.
    } finally {
      _pushBindingInFlight = false;
    }
  }

  /// Best-effort DELETE of the old device binding on the old connection, run
  /// before that connection is closed on logout / account switch. Bounded so
  /// an unreachable host cannot stall the transition for long.
  Future<void> _unregisterPushOnOldConnection(
    HostConnection? oldConnection,
  ) async {
    if (oldConnection == null) return;
    try {
      await PushApi(oldConnection)
          .unregisterDevice(retryAuthentication: false)
          .timeout(const Duration(seconds: 2));
    } catch (_) {
      // Best effort: the old connection may already be offline or closing.
    }
  }

  /// Housekeeping after a proven-online refresh or a (re)connected stream:
  /// register/rotate the binding if the channel is available, consume worker
  /// receipts/hints, upload the offline receipt queue and drain buffered
  /// hints. Every step is contained; none turns a push problem into "offline".
  Future<void> _runPushOnline(int generation) async {
    if (_pushDisposed || !_current(generation)) return;
    await _ensurePushBinding();
    if (_pushDisposed || !_current(generation)) return;
    await _consumeNativePushPending();
    if (_pushDisposed || !_current(generation)) return;
    await _flushPushReceipts(force: true);
    if (_pushDisposed || !_current(generation)) return;
    await _drainPendingPushHints();
    _schedulePushNativePublish();
  }

  /// Consumes receipts/hints the native WorkManager worker left for this
  /// account while Dart was stopped. Entries of another account were already
  /// dropped natively; anything whose intent key is not this account's message
  /// is ignored here as a second boundary.
  Future<void> _consumeNativePushPending() async {
    if (_pushDisposed || !_androidNative || _pushConsuming) return;
    final account = connectedAccountId;
    final ledger = _pushLedger;
    if (account == null || ledger == null || _pushActiveAccount != account) {
      return;
    }
    _pushConsuming = true;
    try {
      final pending = await _pushBridge.consumePending(accountId: account);
      if (pending == null || _pushDisposed) return;
      if (connectedAccountId != account || _pushActiveAccount != account) {
        return;
      }
      if (pending.receipts.isNotEmpty) {
        final facts = <PushReceiptFact>[];
        for (final fact in pending.receipts) {
          if (fact.deliveryId != null) continue;
          if (fact.kind != PushReceiptKind.displayed &&
              fact.kind != PushReceiptKind.received) {
            continue;
          }
          final intentKey = fact.intentKey;
          if (intentKey == null || !intentKey.startsWith('msg:$account:')) {
            continue;
          }
          facts.add(fact);
        }
        if (facts.isNotEmpty) {
          final accepted = await ledger.recordBusinessAll(account, facts);
          if (accepted > 0) unawaited(_flushPushReceipts());
        }
      }
      if (pending.hints.isNotEmpty) {
        for (final hint in pending.hints) {
          if (!_handledPushHints.contains(hint.ref)) _bufferPushHint(hint);
        }
        unawaited(_drainPendingPushHints());
      }
      if (pending.needsSync) unawaited(_refresh());
    } catch (_) {
      // A malformed or blocked native reply never disturbs message delivery.
    } finally {
      _pushConsuming = false;
    }
  }

  /// Uploads due receipt facts in bounded batches. Never throws; a transient
  /// failure stays in the durable queue with bounded backoff. Only an explicitly
  /// online, unlocked, accepted session talks to the host.
  Future<void> _flushPushReceipts({bool force = false}) async {
    if (_pushDisposed) return;
    final account = connectedAccountId;
    final conn = connection;
    final ledger = _pushLedger;
    if (account == null ||
        conn == null ||
        ledger == null ||
        _pushActiveAccount != account) {
      return;
    }
    if (!_offlineOnline) return;
    try {
      await ledger.flush(PushApi(conn), force: force, accountId: account);
    } catch (_) {
      // The ledger keeps every unsettled fact for the next flush.
    }
  }

  /// Records `displayed` only after native evidence proves the row is active
  /// (verified `posted` or legacy `true`); a denial, a `submitted` reply with
  /// no active row, or an exception records nothing.
  Future<void> _recordDisplayedReceipt(NotificationIntent intent) async {
    final account = connectedAccountId;
    final ledger = _pushLedger;
    if (account == null || ledger == null || intent.accountId != account) {
      return;
    }
    final conversationId = intent.target.conversationId;
    final seq = intent.target.seq;
    final messageId = intent.target.messageId;
    if (conversationId == null ||
        conversationId.isEmpty ||
        seq < 1 ||
        messageId.isEmpty) {
      return;
    }
    if (intent.dedupeKey !=
        pushMessageIntentKey(account, conversationId, seq)) {
      return;
    }
    try {
      final accepted = await ledger.recordBusiness(
        accountId: account,
        kind: PushReceiptKind.displayed,
        intentKey: intent.dedupeKey,
        revision: intent.revision,
        conversationId: conversationId,
        messageId: messageId,
        seq: seq,
        occurredAt: DateTime.now().toUtc(),
      );
      if (accepted) unawaited(_flushPushReceipts());
    } on FormatException {
      // A fact that cannot satisfy the wire contract is not queued.
    }
  }

  /// Records `received` for every effective foreign message that was persisted
  /// by this sync page / stream apply. Recalled tombstones and the account's
  /// own messages never produce a delivery fact. `received` is only ever
  /// derived from a persisted effective row — never from a hint or from the
  /// gateway's acceptance.
  Future<void> _recordReceivedMessages(
    Iterable<MessageEventFrame> rows, {
    required String accountId,
    required int generation,
  }) async {
    final ledger = _pushLedger;
    if (ledger == null ||
        !_current(generation) ||
        connectedAccountId != accountId ||
        _pushActiveAccount != accountId) {
      return;
    }
    final now = DateTime.now().toUtc();
    final facts = <PushReceiptFact>[];
    for (final row in rows) {
      if (row.body['recalled'] == true) continue;
      if (row.senderId.isEmpty || row.senderId == accountId) continue;
      if (row.conversationId.isEmpty || row.seq < 1 || row.messageId.isEmpty) {
        continue;
      }
      facts.add(
        PushReceiptFact(
          kind: PushReceiptKind.received,
          occurredAt: now,
          intentKey: pushMessageIntentKey(
            accountId,
            row.conversationId,
            row.seq,
          ),
          revision: row.revision < 0 ? 0 : row.revision,
          conversationId: row.conversationId,
          messageId: row.messageId,
          seq: row.seq,
        ),
      );
    }
    if (facts.isEmpty) return;
    final accepted = await ledger.recordBusinessAll(accountId, facts);
    if (accepted > 0) unawaited(_flushPushReceipts());
  }

  Future<void> _drainPendingPushHints() async {
    if (_pendingPushHints.isEmpty || _pushDisposed) return;
    final account = connectedAccountId;
    if (account == null ||
        connection == null ||
        _pushActiveAccount != account ||
        locked) {
      return;
    }
    final pending = List<PushIncomingHint>.of(_pendingPushHints);
    _pendingPushHints.clear();
    for (final hint in pending) {
      if (_pushDisposed || connectedAccountId != account) {
        // The account ended mid-drain: drop instead of attributing the hint to
        // a different account.
        break;
      }
      await _handlePushHint(hint);
    }
  }

  /// Handles one neutral wake hint: look up the authorized delivery timeline;
  /// only a 200 records `hint` (with the opaque delivery id) and triggers a
  /// diff sync. A 404 means the delivery is unknown or belongs to another
  /// account and is ignored. No `received` fact is produced here.
  Future<void> _handlePushHint(PushIncomingHint hint) async {
    if (_pushDisposed) return;
    final account = connectedAccountId;
    final conn = connection;
    final ledger = _pushLedger;
    if (account == null ||
        conn == null ||
        ledger == null ||
        _pushActiveAccount != account) {
      return;
    }
    if (_handledPushHints.contains(hint.ref)) return;
    if (!_pushHintsInFlight.add(hint.ref)) return;
    PushDeliveryTimeline? timeline;
    try {
      timeline = await PushApi(conn).getDelivery(hint.ref);
    } on FormatException {
      // A malformed timeline is never trusted; remember the ref so it cannot
      // loop, but record nothing.
      _pushHintsInFlight.remove(hint.ref);
      _rememberPushHint(hint.ref);
      return;
    } on HostRequestException catch (error) {
      _pushHintsInFlight.remove(hint.ref);
      if (error.failure.code == FailureCode.forbidden ||
          error.failure.code == FailureCode.notFound) {
        _rememberPushHint(hint.ref);
        return;
      }
      if (!_pushDisposed &&
          connectedAccountId == account &&
          _pushActiveAccount == account) {
        // Transient failure: keep the hint for the next proven-online pass.
        _bufferPushHint(hint);
      }
      return;
    } catch (_) {
      _pushHintsInFlight.remove(hint.ref);
      if (!_pushDisposed &&
          connectedAccountId == account &&
          _pushActiveAccount == account) {
        _bufferPushHint(hint);
      }
      return;
    }
    _pushHintsInFlight.remove(hint.ref);
    if (timeline == null || timeline.deliveryId != hint.ref) {
      _rememberPushHint(hint.ref);
      return;
    }
    if (_pushDisposed ||
        connectedAccountId != account ||
        !identical(connection, conn) ||
        _pushActiveAccount != account) {
      return;
    }
    if (!timeline.intentKey.startsWith('msg:$account:')) {
      _rememberPushHint(hint.ref);
      return;
    }
    _rememberPushHint(hint.ref);
    final recorded = await ledger.recordHint(
      accountId: account,
      deliveryId: hint.ref,
      occurredAt: hint.receivedAt,
    );
    if (_pushDisposed ||
        connectedAccountId != account ||
        _pushActiveAccount != account) {
      return;
    }
    if (recorded) unawaited(_flushPushReceipts());
    // The hint only wakes the client; the effective message still arrives via
    // the diff sync / event stream, and only its persisted row becomes a
    // `received` fact.
    unawaited(_refresh());
  }

  String _conversationTitleFor(String conversationId) {
    for (final conversation in _conversations) {
      if (conversation.id == conversationId) return conversation.title;
    }
    return '新消息';
  }

  /// Opens a consumed notification tap once the session can show it.
  ///
  /// A tap belongs to the account that owned the row: a non-empty account id
  /// that does not match the current session is stale and dropped. While the
  /// app is locked, unauthenticated or the conversation is not known yet the
  /// tap stays pending (a cold start or unlock applies it). Applying publishes
  /// a [NotificationOpenRequest] so the shell performs the same navigation as
  /// a normal select and the chat pane locates the tapped message; it never
  /// marks anything read by itself.
  Future<void> _applyPendingNotificationTarget() async {
    final target = _pendingNotificationTarget;
    if (target == null) return;
    if (!_controllersReady || !authenticated || locked || _sessionRejected) {
      return;
    }
    final account = connectedAccountId;
    if (account == null) return;
    if (target.accountId.isNotEmpty && target.accountId != account) {
      _pendingNotificationTarget = null;
      return;
    }
    // R3/G5: a task-row tap recalls the same run/schedule. It never selects a
    // conversation and never enables the DSH runtime.
    if (target.isTask) {
      _pendingNotificationTarget = null;
      unawaited(agentTaskRecovery.handleTaskTap(target));
      return;
    }
    if (!_conversations.any(
      (conversation) => conversation.id == target.conversationId,
    )) {
      return;
    }
    _pendingNotificationTarget = null;
    if (target.hasLocate) {
      _beginLocate(
        conversationId: target.conversationId,
        messageId: target.messageId,
        seq: target.seq,
      );
    } else {
      // A legacy conversation-only tap has no locate target: any previous
      // ceiling for this conversation is genuinely over. It still publishes an
      // open request so the shell opens the chat.
      if (_locate?.conversationId == target.conversationId) _clearLocate();
      final revision = ++_notificationOpenRevision;
      _notificationOpenRequest = NotificationOpenRequest(
        conversationId: target.conversationId,
        revision: revision,
      );
    }
    await selectConversation(target.conversationId);
    notifyListeners();
  }

  /// Applies one streamed AI reply frame to its preview bubble.
  ///
  /// The host announces a decided reply with an empty start frame, streams
  /// deltas, then ends the attempt exactly once: `done` without an error code
  /// means the canonical row replaces the preview, while an error code (a
  /// missing terminal, revocation, cancellation, truncation) ends the attempt
  /// without a publishable reply, so the unfinished preview is cleared instead
  /// of lingering as a partial assistant row. The host never re-dispatches it.
  void _applyAiReplyDelta(Map<String, Object?> payload) {
    final conversationId = payload['conversationId'];
    final requestId = payload['requestId'];
    final senderId = payload['senderId'];
    final delta = payload['delta'];
    final done = payload['done'];
    if (conversationId is! String ||
        requestId is! String ||
        senderId is! String ||
        delta is! String ||
        done is! bool) {
      return;
    }
    final key = '$conversationId|$requestId';
    final errorCode = payload['errorCode'];
    if (done && errorCode == null) {
      if (_aiReplyDrafts.remove(key) != null) notifyListeners();
      return;
    }
    final now = DateTime.now();
    _aiReplyDrafts.removeWhere(
      (_, draft) =>
          now.difference(draft.startedAt) > const Duration(minutes: 10),
    );
    while (_aiReplyDrafts.length >= 24) {
      _aiReplyDrafts.remove(_aiReplyDrafts.keys.first);
    }
    final created = !_aiReplyDrafts.containsKey(key);
    final draft = _aiReplyDrafts.putIfAbsent(
      key,
      () => _AiReplyDraft(
        conversationId: conversationId,
        requestId: requestId,
        senderId: senderId,
        startedAt: now,
      ),
    );
    if (created) {
      // A new attempt supersedes an earlier failure of the same conversation.
      _removeOtherFailedAiDrafts(conversationId, key);
      if (errorCode == null) _scheduleAiDraftStaleSweep();
    }
    if (errorCode != null) {
      // A failed attempt has no publishable answer. Its preview (partial text
      // included) is unfinished, so clear it rather than leaving a half reply
      // that looks like a finished assistant message. A failure can arrive
      // before the first delta; in that case there is nothing to show.
      _aiReplyDrafts.remove(key);
      _removeOtherFailedAiDrafts(conversationId, key);
      notifyListeners();
      return;
    }
    if (delta.isEmpty) {
      // The host's start frame: the waiting row appears before the first token.
      if (created) notifyListeners();
      return;
    }
    if (!draft.append(delta)) return;
    notifyListeners();
  }

  /// Drops the failed previews of one conversation except [keepKey]: the host
  /// has no re-dispatch route, so a stale failure must not linger beside a
  /// newer attempt.
  void _removeOtherFailedAiDrafts(String conversationId, String keepKey) {
    _aiReplyDrafts.removeWhere(
      (key, draft) =>
          key != keepKey &&
          draft.conversationId == conversationId &&
          draft.failed,
    );
  }

  /// Safety net for a preview that never receives its terminal frame (for
  /// example a dropped event stream): a waiting row must not stay forever.
  /// The sweep looks at the last frame, not at the start, so a long reply that
  /// keeps streaming is never dropped mid-stream.
  void _scheduleAiDraftStaleSweep() {
    _aiDraftStaleTimer?.cancel();
    _aiDraftStaleTimer = Timer(const Duration(minutes: 3), () {
      _aiDraftStaleTimer = null;
      final now = DateTime.now();
      final before = _aiReplyDrafts.length;
      _aiReplyDrafts.removeWhere(
        (_, draft) =>
            !draft.failed &&
            now.difference(draft.lastActivityAt) > const Duration(minutes: 3),
      );
      if (_aiReplyDrafts.length != before) notifyListeners();
      // A preview that is still receiving frames stays; keep watching it.
      if (_aiReplyDrafts.values.any((draft) => !draft.failed)) {
        _scheduleAiDraftStaleSweep();
      }
    });
  }

  /// Removes the preview a canonical row replaces: exactly the one whose
  /// request id the row carries, or the oldest preview of that sender.
  void _clearAiDraftsForRow(MessageEventFrame row) {
    if (_aiReplyDrafts.isEmpty) return;
    final clientMsgId = _clientMsgIdOf(row);
    final keys = [
      for (final entry in _aiReplyDrafts.entries)
        if (entry.value.conversationId == row.conversationId &&
            (clientMsgId != null
                ? entry.value.requestId == clientMsgId
                : entry.value.senderId == row.senderId))
          entry.key,
    ];
    if (keys.isEmpty) return;
    if (clientMsgId == null && keys.length > 1) {
      keys.removeRange(1, keys.length);
    }
    for (final key in keys) {
      _aiReplyDrafts.remove(key);
    }
  }

  /// Drops every local-only send state. Session changes, logout and disposal
  /// must never leave an echo, an acknowledgement row or a preview behind.
  void _resetLocalSendState() {
    _optimisticSends.clear();
    _acknowledgedRows.clear();
    _supersededDrops.clear();
    _aiReplyDrafts.clear();
    _aiDraftStaleTimer?.cancel();
    _aiDraftStaleTimer = null;
    _syncNotificationCandidates.clear();
    // R3/N1：通知去重/渠道/账号状态属于已发布账号，不随本地发送状态清空；
    // 账号变化由 _publishSnapshot 的 setAccount 统一收敛并取消旧账号通知。
    // A tap that arrived during a cold start must survive _publishSnapshot's
    // local-send reset: it is navigation intent, not send state. Logout still
    // clears it explicitly.
    _stopEventStream();
  }

  @override
  Future<void> sendMessage() => _run(() async {
    if (locked || _selected == null || _draft.trim().isEmpty) return;
    final queuedMention = shell.outbox.items.any(
      (item) =>
          item.conversationId == _selected &&
          item.body['text'] == _draft &&
          item.body['mentionAccountIds'] is List,
    );
    final pending = _pendingMention;
    if (queuedMention) {
      throw const FormatException('本条提及已排队，请重试原提及以确认保存，避免重复发送');
    }
    if (pending != null &&
        pending.generation == _generation &&
        identical(pending.shell, shell) &&
        pending.group == _selected &&
        pending.text == _draft) {
      throw const FormatException('本条提及已排队，请重试原提及以确认保存，避免重复发送');
    }
    final generation = _generation;
    final sessionShell = shell;
    final selected = _selected!;
    final text = _draft;
    final draftRevision = _draftRevisions[selected] ?? 0;
    // The user's own bubble appears in this frame: the local echo is added
    // before the checkpoint, the flush and any history read.
    final echo = _beginOptimisticSend(selected, MessageKind.text, {
      'text': text,
    });
    // Empty the composer in this frame, so typing during the checkpoint or the
    // flush starts a new draft instead of extending the sent text. The durable
    // draft is still consumed by the checkpoint itself.
    _draft = '';
    notifyListeners();
    try {
      echo.clientMsgId = await sessionShell.enqueueTextDraft(selected, text);
    } catch (_) {
      _optimisticSends.remove(echo);
      _restoreUnsentDraft(generation, selected, text, draftRevision);
      rethrow;
    }
    if (!_current(generation)) return;
    // Switching away and back during the checkpoint reads the old durable
    // draft into the composer again.
    if (_selected == selected &&
        _draft == text &&
        (_draftRevisions[selected] ?? 0) == draftRevision) {
      _draft = '';
      notifyListeners();
    }
    if (_online && !locked) {
      final report = await sessionShell.flush();
      // The acknowledgement may already carry the canonical row; merging it
      // here replaces the echo without waiting for the history read below.
      await _applyAcknowledgedRows(sessionShell, generation);
      _reconcileOptimisticSends(selected);
      notifyListeners();
      // A successful submit only acknowledges the send; the canonical row is
      // merged locally by a history sync. Read this conversation right away so
      // the just-sent row is present before the send returns, instead of
      // waiting for the periodic refresh. The chat follows that row itself; a
      // failed read is retried by the next refresh and must not turn an
      // accepted send into a visible error.
      if (report.remaining == 0 &&
          _current(generation) &&
          identical(shell, sessionShell) &&
          _selected == selected &&
          _online &&
          !locked &&
          connection != null) {
        try {
          await _syncConversation(
            connection!,
            sessionShell,
            SyncRequestFrame(
              id: 'send-${sessionShell.lastSeqFor(selected)}',
              at: DateTime.now().toUtc(),
              conversationId: selected,
              afterSeq: sessionShell.lastSeqFor(selected),
            ),
            generation,
            _historySyncEpoch,
          );
        } catch (_) {
          // The send stays accepted; the next refresh retries the read.
        }
      }
    }
  });

  /// Puts the text of a send that did not complete back into an empty
  /// composer. Text typed meanwhile is kept instead, and nothing is restored
  /// once the session or the selected chat has changed.
  void _restoreUnsentDraft(
    int generation,
    String conversationId,
    String text,
    int draftRevision,
  ) {
    if (!_current(generation) ||
        _selected != conversationId ||
        _draft.isNotEmpty) {
      return;
    }
    if ((_draftRevisions[conversationId] ?? 0) == draftRevision) {
      // Nothing has rewritten the durable draft since the send began.
      _draft = text;
      notifyListeners();
    } else {
      // Typing replaced the durable draft and erased it again; save the
      // restored text as well.
      updateDraft(text);
    }
  }

  @override
  bool get canMentionAi =>
      authenticated &&
      !locked &&
      !_busy &&
      _draft.trim().isNotEmpty &&
      _conversations.any(
        (item) => item.id == _selected && item.kind == 'group',
      );

  @override
  Future<void> sendMentionedMessage({
    required String conversationId,
    required String expectedDraft,
    required String aiAccountId,
  }) => _run(() async {
    if (!authenticated ||
        _sessionRejected ||
        locked ||
        _switching ||
        _selected != conversationId ||
        _draft != expectedDraft ||
        expectedDraft.trim().isEmpty ||
        !_conversations.any(
          (item) => item.id == conversationId && item.kind == 'group',
        )) {
      throw const FormatException('聊天状态已变化，请重新确认本条提及');
    }
    final target = AccountId.parse(aiAccountId).value;
    final draftRevision = _draftRevisions[conversationId] ?? 0;
    final generation = _generation;
    final sessionShell = shell;
    var pending = _pendingMention;
    if (pending == null ||
        pending.generation != generation ||
        !identical(pending.shell, sessionShell)) {
      for (final item in sessionShell.outbox.items) {
        final ids = item.body['mentionAccountIds'];
        if (item.conversationId == conversationId &&
            item.body['text'] == expectedDraft &&
            ids is List &&
            ids.length == 1 &&
            ids.single is String) {
          pending = (
            shell: sessionShell,
            generation: generation,
            group: conversationId,
            text: expectedDraft,
            target: ids.single as String,
            id: item.clientMsgId,
          );
          _pendingMention = pending;
          break;
        }
      }
    }
    final sameIntent =
        pending != null &&
        pending.generation == generation &&
        identical(pending.shell, sessionShell) &&
        pending.group == conversationId &&
        pending.text == expectedDraft;
    if (pending != null &&
        pending.generation == generation &&
        identical(pending.shell, sessionShell) &&
        (!sameIntent || pending.target != target)) {
      throw const FormatException('上一条提及保存尚未确认，请返回原会话重试原提及，避免重复发送');
    }
    // As with an ordinary send, the composer empties now; a failure below
    // puts the text back unless something new was typed meanwhile.
    _draft = '';
    // The mention bubble appears in this frame too; a queued item of the same
    // intent already represents itself from the outbox.
    final echo = sameIntent
        ? null
        : _beginOptimisticSend(conversationId, MessageKind.text, {
            'text': expectedDraft,
            'mentionAccountIds': <String>[target],
          });
    notifyListeners();
    if (!sameIntent) {
      final previousIds = sessionShell.outbox.items
          .map((item) => item.clientMsgId)
          .toSet();
      try {
        final id = await sessionShell.enqueue(
          conversationId,
          MessageKind.text,
          {
            'text': expectedDraft,
            'mentionAccountIds': <String>[target],
          },
        );
        pending = (
          shell: sessionShell,
          generation: generation,
          group: conversationId,
          text: expectedDraft,
          target: target,
          id: id,
        );
        echo?.clientMsgId = id;
        if (_current(generation)) _pendingMention = pending;
      } catch (_) {
        // enqueue retains its item when the durable checkpoint fails. Capture
        // that original identity so confirm/recovery cannot enqueue a duplicate.
        for (final item in sessionShell.outbox.items) {
          final mentions = item.body['mentionAccountIds'];
          if (!previousIds.contains(item.clientMsgId) &&
              item.conversationId == conversationId &&
              item.body['text'] == expectedDraft &&
              mentions is List &&
              mentions.length == 1 &&
              mentions.single == target) {
            if (_current(generation)) {
              _pendingMention = (
                shell: sessionShell,
                generation: generation,
                group: conversationId,
                text: expectedDraft,
                target: target,
                id: item.clientMsgId,
              );
            }
            break;
          }
        }
        // A retained outbox item represents the send; a clean failure has none.
        if (echo != null) _optimisticSends.remove(echo);
        _restoreUnsentDraft(
          generation,
          conversationId,
          expectedDraft,
          draftRevision,
        );
        throw const FormatException('本条提及仍保留待发送；保存未确认，请重试原提及，勿重复普通发送');
      }
    }
    if (!_current(generation)) return;
    if ((_draftRevisions[conversationId] ?? 0) != draftRevision) return;
    try {
      await sessionShell.saveDraft(conversationId, '');
    } catch (_) {
      _restoreUnsentDraft(
        generation,
        conversationId,
        expectedDraft,
        draftRevision,
      );
      rethrow;
    }
    if (!_current(generation)) return;
    if (_selected == conversationId &&
        _draft == expectedDraft &&
        (_draftRevisions[conversationId] ?? 0) == draftRevision) {
      _draft = '';
      notifyListeners();
    }
    if (_pendingMention?.id == pending.id) _pendingMention = null;
    if (_online && !locked && authenticated) {
      await sessionShell.flush();
      await _applyAcknowledgedRows(sessionShell, generation);
      _reconcileOptimisticSends(conversationId);
      notifyListeners();
    }
  });

  @override
  Future<void> setAiConsent(bool allowed) => _run(() async {
    if (_selected == null) return;
    if (allowed) {
      await consent.grant(_selected!);
    } else {
      await consent.revoke(_selected!);
    }
  });

  @override
  String? get selectedAttachmentName {
    final draft = _attachmentDraft;
    return draft != null && !locked && _isAttachmentDraftCurrent(draft)
        ? draft.name
        : null;
  }

  @override
  Future<void> attachFile(String kind) => _run(() async {
    if (kind != 'image' && kind != 'file') {
      throw const FormatException('不支持的附件类型');
    }
    final generation = _generation;
    final sessionConnection = connection;
    final selected = _selected;
    if (sessionConnection == null ||
        selected == null ||
        locked ||
        !_attachmentContext(generation, sessionConnection, selected) ||
        !aiConsentGranted) {
      throw const FormatException('请先解锁并确认当前会话的附件设置');
    }
    final revision = _attachmentSelectionRevision;
    final PickedAttachment? picked;
    try {
      picked = await native.pickAttachment(kind);
    } catch (_) {
      throw const FormatException('无法选择附件，未发送内容');
    }
    if (picked == null) return;

    // Android's system picker can pause and lock the app. Its result is only
    // staged in memory for the same chat, hidden until unlock, never uploaded.
    if (revision != _attachmentSelectionRevision ||
        !_attachmentContext(generation, sessionConnection, selected)) {
      await _releasePickedAttachment(picked);
      return;
    }
    final name = FileAttachmentContent.safeDisplayName(picked.name);
    final previous = _attachmentDraft;
    _attachmentDraft = _AttachmentDraft(
      picked: picked,
      name: name,
      kind: kind,
      generation: generation,
      connection: sessionConnection,
      conversationId: selected,
    );
    if (previous != null) await _releasePickedAttachment(previous.picked);
  });

  @override
  Future<void> discardSelectedAttachment() => _run(_clearAttachmentSelection);

  @override
  Future<void> sendSelectedAttachment() {
    final draft = _attachmentDraft;
    final lockEpoch = _historySyncEpoch;
    return _run(() async {
      if (draft == null || !_isAttachmentDraftCurrent(draft) || locked) return;
      if (!aiConsentGranted) {
        throw const FormatException('请确认当前会话的附件设置后再发送');
      }
      final sessionShell = shell;
      void checkActive() {
        if (!_isAttachmentDraftCurrent(draft) ||
            !identical(shell, sessionShell) ||
            _historySyncEpoch != lockEpoch ||
            locked ||
            !_online ||
            !aiConsentGranted) {
          throw const AttachmentSendCancelled();
        }
      }

      final FileAttachmentContent content;
      try {
        content = await FileAttachmentContent.load(
          draft.picked.path,
          kind: draft.kind,
          displayName: draft.name,
          declaredMime: draft.picked.mime,
        );
      } on FormatException {
        rethrow;
      } catch (_) {
        throw const FormatException('所选文件不可用，未发送内容');
      }

      final AttachmentSendResult uploaded;
      if (!_online) {
        // The host is unreachable but the picker file is already local. Keep a
        // private copy and queue it; the next online refresh uploads and sends.
        await _stageOfflineAttachment(draft, content);
        if (identical(_attachmentDraft, draft)) {
          await _clearAttachmentSelection();
        }
        return;
      }
      try {
        uploaded =
            await AttachmentSendFlow(
              AttachmentUploadApi(draft.connection),
              abortOnFailure: true,
            ).upload(
              source: content,
              conversationId: draft.conversationId,
              checkActive: checkActive,
            );
      } on AttachmentSendCancelled {
        return;
      } catch (_) {
        throw const FormatException('附件上传失败，未发送内容');
      }

      try {
        checkActive();
        await sessionShell.enqueueDurable(draft.conversationId, uploaded.kind, {
          'attachmentId': uploaded.attachmentId,
          'name': content.displayName,
        }, checkActive: checkActive);
      } catch (error) {
        await _deleteUnsentAttachment(draft.connection, uploaded.attachmentId);
        if (error is AttachmentSendCancelled) return;
        throw const FormatException('附件消息保存失败，请重试发送');
      }
      if (identical(_attachmentDraft, draft)) await _clearAttachmentSelection();
      if (_current(draft.generation) && _online && !locked) {
        await sessionShell.flush();
      }
    });
  }

  bool _isAttachmentDraftCurrent(_AttachmentDraft draft) =>
      identical(_attachmentDraft, draft) &&
      _attachmentContext(
        draft.generation,
        draft.connection,
        draft.conversationId,
      );

  String get _pendingAttachmentDirectory =>
      '${_dataRoot.path}/pending_attachments';

  String _pendingAttachmentPath(PendingAttachment attachment) =>
      '$_pendingAttachmentDirectory/${attachment.fileName}';

  Future<void> _persistPendingAttachments(
    ClientShellController sessionShell,
    List<PendingAttachment> next,
  ) => writeClientSection(
    sessionShell.persistence,
    'pendingAttachments',
    encodePendingAttachments(next),
  );

  List<PendingAttachment> _replacePendingAttachment(
    PendingAttachment from,
    PendingAttachment to,
  ) => [
    for (final row in _pendingAttachments)
      if (row.localId == from.localId) to else row,
  ];

  /// Copies the picked file into private storage and persists one queue row.
  /// On Android the bytes go into the Keystore vault; other platforms keep the
  /// existing private file. The local copy is removed if the checkpoint fails
  /// or the session changes.
  Future<void> _stageOfflineAttachment(
    _AttachmentDraft draft,
    FileAttachmentContent content,
  ) async {
    final generation = _generation;
    final sessionShell = shell;
    final localId =
        'a${DateTime.now().microsecondsSinceEpoch}-${++_pendingAttachmentSequence}';
    final fileName = '$localId.bin';
    final vaultKey = _localVault == null ? null : 'pending-attachment|$localId';
    File? copied;
    var blobWritten = false;
    Future<void> cleanup() async {
      if (blobWritten) {
        try {
          await VaultBlobStore(_localVault!).remove(vaultKey!);
        } catch (_) {}
      }
      if (copied != null) {
        try {
          await copied.delete();
        } catch (_) {}
      }
    }

    try {
      if (vaultKey != null) {
        final bytes = await File(content.path).readAsBytes();
        if (bytes.length != content.size ||
            sha256.convert(bytes).toString() != content.sha256) {
          throw const FormatException('所选文件在读取时发生变化');
        }
        await VaultBlobStore(_localVault!).write(vaultKey, bytes);
        blobWritten = true;
      } else {
        final directory = Directory(_pendingAttachmentDirectory);
        await directory.create(recursive: true);
        copied = await File(content.path).copy('${directory.path}/$fileName');
      }
      final row = PendingAttachment(
        localId: localId,
        conversationId: draft.conversationId,
        kind: content.kind,
        displayName: content.displayName,
        mime: content.mime,
        size: content.size,
        sha256: content.sha256,
        fileName: fileName,
        vaultKey: vaultKey,
        queuedAt: DateTime.now().toUtc(),
      );
      final next = [..._pendingAttachments, row];
      await _persistPendingAttachments(sessionShell, next);
      if (!_current(generation) || !identical(shell, sessionShell) || locked) {
        // The checkpoint already holds the row; restore the previous section
        // so a dead session does not leave an invisible pending attachment.
        try {
          await _persistPendingAttachments(sessionShell, _pendingAttachments);
        } catch (_) {}
        await cleanup();
        return;
      }
      _pendingAttachments = next;
      notifyListeners();
    } catch (_) {
      await cleanup();
      throw const FormatException('附件保存失败，未发送');
    }
  }

  /// Uploads staged attachments in queue order, then queues their messages with
  /// the local client ids. A transient failure stops this pass; the rows stay
  /// queued for the next online refresh.
  Future<void> _flushPendingAttachments(
    HostConnection sessionConnection,
    ClientShellController sessionShell,
    int generation,
    int epoch,
  ) async {
    bool current() =>
        _canSync(generation, epoch) &&
        identical(shell, sessionShell) &&
        identical(connection, sessionConnection);

    var index = 0;
    while (index < _pendingAttachments.length) {
      if (!current()) return;
      final pending = _pendingAttachments[index];
      if (pending.failed) {
        index++;
        continue;
      }
      final kind = pending.kind == 'image'
          ? MessageKind.image
          : MessageKind.file;
      if (consent.requiresConsent(pending.conversationId, kind, isAi: true)) {
        await _markPendingFailed(sessionShell, pending);
        if (!current()) return;
        index++;
        continue;
      }

      var row = pending;
      if (!row.uploaded) {
        final AttachmentContentSource content;
        try {
          final vaultKey = row.vaultKey;
          if (vaultKey != null) {
            final vault = _localVault;
            if (vault == null) throw const FormatException('加密库不可用');
            final bytes = await VaultBlobStore(vault).read(vaultKey);
            if (bytes == null ||
                bytes.length != row.size ||
                sha256.convert(bytes).toString() != row.sha256) {
              throw const FormatException('待发附件校验失败');
            }
            content = InjectedBytesContent(
              kind: row.kind,
              mime: row.mime,
              sha256: row.sha256,
              bytes: bytes,
            );
          } else {
            content = await FileAttachmentContent.load(
              _pendingAttachmentPath(row),
              kind: row.kind,
              displayName: row.displayName,
              declaredMime: row.mime,
            );
          }
        } catch (_) {
          await _markPendingFailed(sessionShell, row);
          if (!current()) return;
          index++;
          continue;
        }
        final AttachmentSendResult uploaded;
        try {
          uploaded =
              await AttachmentSendFlow(
                AttachmentUploadApi(sessionConnection),
                abortOnFailure: true,
              ).upload(
                source: content,
                conversationId: row.conversationId,
                messageKind: kind,
                checkActive: () {
                  if (!current()) throw const _SyncInterrupted();
                },
              );
        } on _SyncInterrupted {
          return;
        } on AttachmentSendCancelled {
          return;
        } catch (error) {
          if (_isTransientAttachmentFailure(error)) {
            final updated = row.copyWith(attempts: row.attempts + 1);
            final next = _replacePendingAttachment(row, updated);
            try {
              await _persistPendingAttachments(sessionShell, next);
            } catch (_) {}
            if (!current()) return;
            _pendingAttachments = next;
            return;
          }
          await _markPendingFailed(sessionShell, row);
          if (!current()) return;
          index++;
          continue;
        }
        if (!current()) return;
        row = row.copyWith(
          attachmentId: uploaded.attachmentId,
          attempts: row.attempts + 1,
        );
        final next = _replacePendingAttachment(pending, row);
        try {
          await _persistPendingAttachments(sessionShell, next);
        } catch (_) {
          return;
        }
        if (!current()) return;
        _pendingAttachments = next;
      }

      if (!await _enqueuePendingAttachment(
        sessionShell,
        row,
        generation,
        epoch,
      )) {
        return;
      }
      if (!current()) return;
      final remaining = [
        for (final item in _pendingAttachments)
          if (item.localId != row.localId) item,
      ];
      try {
        await _persistPendingAttachments(sessionShell, remaining);
      } catch (_) {
        return;
      }
      if (!current()) return;
      _pendingAttachments = remaining;
      notifyListeners();
      await _deletePendingAttachmentBytes(row);
      // The row was removed, so the next one is at the same [index].
    }
  }

  Future<bool> _enqueuePendingAttachment(
    ClientShellController sessionShell,
    PendingAttachment pending,
    int generation,
    int epoch,
  ) async {
    final attachmentId = pending.attachmentId;
    if (attachmentId == null || attachmentId.isEmpty) return false;
    try {
      await sessionShell.enqueueWithClientId(
        pending.conversationId,
        pending.localId,
        pending.kind == 'image' ? MessageKind.image : MessageKind.file,
        {'attachmentId': attachmentId, 'name': pending.displayName},
        checkActive: () {
          if (!_canSync(generation, epoch) || !identical(shell, sessionShell)) {
            throw const _SyncInterrupted();
          }
        },
      );
      return true;
    } on _SyncInterrupted {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _markPendingFailed(
    ClientShellController sessionShell,
    PendingAttachment pending,
  ) async {
    final next = _replacePendingAttachment(
      pending,
      pending.copyWith(failed: true, attempts: pending.attempts + 1),
    );
    try {
      await _persistPendingAttachments(sessionShell, next);
    } catch (_) {
      return;
    }
    if (!identical(shell, sessionShell)) return;
    _pendingAttachments = next;
    notifyListeners();
    await _deletePendingAttachmentBytes(pending);
  }

  Future<void> _deletePendingAttachmentBytes(PendingAttachment pending) async {
    final vaultKey = pending.vaultKey;
    final vault = _localVault;
    if (vaultKey != null && vault != null) {
      try {
        await VaultBlobStore(vault).remove(vaultKey);
      } catch (_) {}
      return;
    }
    try {
      await File(_pendingAttachmentPath(pending)).delete();
    } catch (_) {}
  }

  static bool _isTransientAttachmentFailure(Object error) =>
      error is HostRequestException
      ? const {
          FailureCode.unavailable,
          FailureCode.rateLimited,
          FailureCode.internal,
        }.contains(error.failure.code)
      : error is! FormatException;

  bool _attachmentContext(
    int generation,
    HostConnection sessionConnection,
    String conversationId,
  ) =>
      _current(generation) &&
      authenticated &&
      !_sessionRejected &&
      !_switching &&
      identical(connection, sessionConnection) &&
      _selected == conversationId &&
      _conversations.any((entry) => entry.id == conversationId);

  Future<void> _clearAttachmentSelection() async {
    _attachmentSelectionRevision++;
    final previous = _attachmentDraft;
    _attachmentDraft = null;
    if (previous != null) await _releasePickedAttachment(previous.picked);
  }

  Future<void> _releasePickedAttachment(PickedAttachment picked) async {
    if (!picked.temporary) return;
    try {
      await File(picked.path).delete();
    } catch (_) {}
  }

  Future<void> _deleteUnsentAttachment(
    HostConnection sessionConnection,
    String attachmentId,
  ) async {
    try {
      await AttachmentApi(sessionConnection)
          .deleteAttachment(attachmentId, retryAuthentication: false);
    } catch (_) {}
  }

  @override
  Future<void> setAppLock(bool enabled, String pin) => _run(() async {
    if (enabled) {
      await appLock.enable(pin);
    } else {
      if (!await appLock.disable(pin)) throw const FormatException('PIN 不正确');
    }
  });
  @override
  Future<void> unlock(String pin) => _run(() async {
    _invalidateSharedTextContext();
    if (!await appLock.unlockWithPin(pin)) {
      throw const FormatException('PIN 不正确');
    }
    // The lock epoch dropped the decrypted offline caches; restore them for the
    // still-published session before the post-unlock refresh.
    _rebuildOfflineSessions();
    await _applyPendingNotificationTarget();
    // M2：解锁后聊天重新可见时，用户此刻才看到锁屏期间同步/缓存的消息；
    // 锁屏期间不推进已读，解锁且聊天可见才推进并合并回执。
    unawaited(_advanceVisibleRead(_selected));
    if (connection == null) return;
    final generation = _generation;
    final previous = _refreshWork;
    if (previous == null) {
      unawaited(_refresh());
    } else {
      // The superseded flight must stop before refresh takes a new cursor.
      unawaited(
        previous.then((_) async {
          if (_current(generation)) await _refresh();
        }),
      );
    }
  });
  @override
  Future<void> setHideNotificationBody(bool value) => _run(() async {
    _invalidateOwnAiDirect();
    await appLock.setHideNotificationBody(value);
  });

  @override
  Future<void> setAgentNotificationsEnabled(bool value) => _run(() async {
    final previous = preferences['agentNotificationsEnabled'];
    preferences['agentNotificationsEnabled'] = value;
    try {
      await _savePreferences();
    } catch (_) {
      if (previous == null) {
        preferences.remove('agentNotificationsEnabled');
      } else {
        preferences['agentNotificationsEnabled'] = previous;
      }
      rethrow;
    }
    // R3/N1: turning the switch off cancels existing task rows and records
    // them for the task page; turning it back on never replays old intents.
    final cancels = _notificationCenter.setAgentNotificationsEnabled(value);
    for (final cancel in cancels) {
      await _applyNotificationEffect(cancel);
    }
    // R3/G5: also withdraw native task rows (the N1 cancel effect has no
    // conversation target) and stop/restart the compensation worker. This never
    // touches the runtime switch.
    if (_androidNative) {
      final coordinator = agentTaskRecovery;
      unawaited(
        coordinator.withdrawTaskRows(<String>[
          for (final cancel in cancels)
            if (cancel.channel == NotificationChannel.task) cancel.rowKey,
        ]),
      );
      unawaited(coordinator.onNotificationsPreferenceChanged());
    }
  });

  @override
  Future<void> setAutoStart(bool value) => _run(() async {
    await native.invoke<void>('setAutostart', {'enabled': value});
    preferences['autoStart'] = value;
    await _savePreferences();
  });

  @override
  Future<void> setThemeMode(ThemeMode value) =>
      _applyPreference('theme', value.name);

  @override
  Future<void> setFontScale(double value) =>
      _applyPreference('fontScale', value);

  @override
  Future<void> setReduceMotion(bool value) =>
      _applyPreference('reduceMotion', value);

  @override
  Future<void> setPalettePreset(JyPalettePreset value) =>
      _applyPreference('appearancePalette', value.wire);

  @override
  Future<void> setCustomAccent(Color value) =>
      _applyPreference('appearanceAccent', value.toARGB32());

  /// Saves the local display name. An empty value clears the override and
  /// returns to the default name; a non-empty value must fit the same bound
  /// the screen shows.
  @override
  Future<void> setProfileDisplayName(String value) => _run(() async {
    final String trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _writeProfilePreference(profileDisplayNamePreferenceKey, null);
      return;
    }
    final String? error = profileDisplayNameError(trimmed);
    if (error != null) throw FormatException(error);
    await _writeProfilePreference(
      profileDisplayNamePreferenceKey,
      normalizeProfileDisplayName(trimmed),
    );
  });

  /// Saves the local signature. An empty value clears the override.
  @override
  Future<void> setProfileSignature(String value) => _run(() async {
    final String trimmed = value.trim();
    if (trimmed.isEmpty) {
      await _writeProfilePreference(profileSignaturePreferenceKey, null);
      return;
    }
    final String? error = profileSignatureError(trimmed);
    if (error != null) throw FormatException(error);
    await _writeProfilePreference(
      profileSignaturePreferenceKey,
      normalizeProfileSignature(trimmed),
    );
  });

  /// Saves the chosen built-in avatar style. An empty value restores the
  /// default style; an unknown id is refused instead of being stored.
  @override
  Future<void> setProfileAvatarStyle(String value) => _run(() async {
    final String id = value.trim();
    if (id.isEmpty) {
      await _writeProfilePreference(
        profileAvatarStylePreferenceKey,
        ProfileAvatarStyleIds.defaultStyle,
      );
      return;
    }
    if (!ProfileAvatarStyleIds.isValid(id)) {
      throw FormatException('未知的头像样式');
    }
    await _writeProfilePreference(profileAvatarStylePreferenceKey, id);
  });

  /// Saves this device's private remark for one direct-chat peer. The value is
  /// validated and bounded here, written only into this account's encrypted
  /// local snapshot under an opaque peer-key hash (never the account id) and
  /// never sent to the host, so nobody else can see it. An empty value clears
  /// the remark and brings the default name back. A refused value or a failed
  /// write throws a [FormatException] whose message is final user-readable
  /// copy.
  @override
  Future<void> setPeerRemark(String accountId, String remark) async {
    if (_disposed) return;
    if (connectedAccountId == null || !_controllersReady || _sessionRejected) {
      throw const FormatException('请先登录宿主后再设置备注');
    }
    final String id;
    try {
      id = AccountId.parse(accountId).value;
    } on FormatException {
      throw const FormatException('账号标识非法');
    }
    final String trimmed = remark.trim();
    final String? problem = peerRemarkError(trimmed);
    if (problem != null) throw FormatException(problem);
    final Map<String, String> previous = _peerRemarks;
    final Map<String, String> next = Map<String, String>.of(previous);
    final String key = _peerKey(id);
    if (trimmed.isEmpty) {
      next.remove(key);
    } else {
      next[key] = normalizePeerRemark(trimmed);
    }
    _peerRemarks = Map<String, String>.unmodifiable(next);
    notifyListeners();
    try {
      await _cachePeerDirectory();
    } catch (_) {
      _peerRemarks = previous;
      notifyListeners();
      throw const FormatException('备注保存失败，请稍后重试');
    }
  }

  @override
  void clearError() {
    _error = null;
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _diagnostics?.dispose();
    _discardVoice();
    _dropOfflineSessions();
    _invalidateSharedTextContext(discard: true);
    ++_generation;
    _invalidateOwnAiDirect();
    _pendingMention = null;
    _resetLocalSendState();
    _notificationCenter.reset();
    // R3/N2: stop listening for hints and release the adapter, but keep the
    // native snapshot/binding and the durable receipt queue: the WorkManager
    // worker may still compensate rows and the next session resumes the queue.
    _pushDisposed = true;
    _pendingPushHints.clear();
    _pushHintsInFlight.clear();
    final pushSubscription = _pushHintSubscription;
    _pushHintSubscription = null;
    unawaited(pushSubscription?.cancel());
    unawaited(_pushChannel.dispose());
    unawaited(_clearAttachmentSelection());
    _credentials = null;
    _pendingRenewal = null;
    reconnect?.cancel();
    _visibleSync?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _pluginController?.dispose();
    unawaited(_agentTaskStatusSubscription?.cancel());
    _agentTaskRecovery?.dispose();
    NativePlatform.channel.setMethodCallHandler(null);
    unawaited(connection?.close());
    unawaited(_submissionTransport?.close());
    connection = null;
    _submissionTransport = null;
    super.dispose();
  }
}

/// One local echo of a send that has not reached a canonical row yet. It is
/// device-local presentation state only: nothing here is persisted, and the
/// host row replaces it as soon as it is cached.
class _OptimisticSend {
  _OptimisticSend({
    required this.localId,
    required this.conversationId,
    required this.kind,
    required this.body,
    required this.baselineSeq,
  });

  final String localId;
  final String conversationId;
  final MessageKind kind;
  final Map<String, Object?> body;

  /// The conversation's known head when the send started; only a canonical row
  /// above it can be the row this echo is waiting for.
  final int baselineSeq;

  /// The outbox idempotency key, known once the durable checkpoint returned.
  String? clientMsgId;
}

/// One streamed AI reply preview. Untrusted preview text only: it is never
/// written to the local cache or the outbox and never re-sent anywhere.
class _AiReplyDraft {
  _AiReplyDraft({
    required this.conversationId,
    required this.requestId,
    required this.senderId,
    required this.startedAt,
  }) : lastActivityAt = startedAt;

  static const int maxCharacters = 32768;

  final String conversationId;
  final String requestId;
  final String senderId;
  final DateTime startedAt;
  final StringBuffer _text = StringBuffer();

  /// When the latest frame of this attempt was applied. The stale sweep uses
  /// it instead of [startedAt], so a long reply that keeps streaming stays.
  DateTime lastActivityAt;

  /// Safe failure code of the terminal frame, or null while the attempt runs.
  String? _failureCode;

  String get text => _text.toString();

  String? get failureCode => _failureCode;

  /// The attempt ended with a failure: the preview stays visible, because the
  /// host never re-dispatches a failed reply.
  bool get failed => _failureCode != null;

  /// No text and no failure yet: the host only announced the attempt.
  bool get pending => _text.length == 0 && !failed;

  /// Records the terminal failure code; the buffered text is kept as is.
  void fail(String code) {
    _failureCode = code;
    lastActivityAt = DateTime.now();
  }

  /// Appends one fragment; false when the bounded preview is already full.
  bool append(String delta) {
    if (delta.isEmpty) return false;
    if (_text.length + delta.length > maxCharacters) return false;
    _text.write(delta);
    lastActivityAt = DateTime.now();
    return true;
  }
}

/// Safe user-facing copy for one terminal AI reply failure code. The host never
/// re-dispatches a failed reply, so this is the only place the user learns why
/// nothing arrived; an unknown or missing code never shows raw host text.
String _aiReplyFailureReason(String? code) => switch (code) {
  'modelUnavailable' => '模型服务暂时不可用',
  'unavailable' => '服务暂时不可用',
  'rateLimited' => '调用太频繁，请稍后再试',
  'budgetExhausted' => 'AI 的用量额度已用完',
  'unauthenticated' => '登录已失效，AI 无法回复',
  'forbidden' => 'AI 没有权限回复这条消息',
  'conflict' => '这条消息已在处理中',
  'invalidArgument' => '这条消息无法处理',
  'notFound' => '找不到这条消息',
  'internal' => 'AI 回复出错',
  _ => 'AI 回复没有完成',
};

class _VoiceRecording {
  const _VoiceRecording({
    required this.generation,
    required this.connection,
    required this.conversationId,
    required this.startedAt,
  });

  final int generation;
  final HostConnection connection;
  final String conversationId;
  final DateTime startedAt;
}

class _VoiceAttempt {
  _VoiceAttempt({
    required this.kind,
    required this.requestId,
    required this.epoch,
    required this.generation,
    required this.connection,
    required this.shell,
    required this.conversationId,
    required this.messageId,
    this.attachmentId,
    this.text,
    required this.viewIsCurrent,
  });

  final _VoiceKind kind;
  final int requestId, epoch, generation;
  final HostConnection connection;
  final ClientShellController shell;
  final String conversationId, messageId;

  /// Exactly one of [attachmentId]/[text] is set, according to [kind].
  final String? attachmentId;
  final String? text;
  final bool Function() viewIsCurrent;
  final read = HostReadCancellation();
  final stopped = Completer<void>();
  ShellVoicePhase phase = ShellVoicePhase.loading;
  bool nativeStarted = false;

  bool get active =>
      phase == ShellVoicePhase.loading || phase == ShellVoicePhase.playing;
}

enum _VoiceKind { attachment, assistant }

class _SharedTextInterrupted implements Exception {
  const _SharedTextInterrupted();
}

class _ShareInteractionContext {
  const _ShareInteractionContext(this.epoch, this.credentials, this.share);
  final Object epoch;
  final ClientCredentials? credentials;
  final ShellIncomingShare share;
}

/// Capture even direct appLock.lock() calls without changing lock behavior or
/// notifying listeners reentrantly from the lock callback.
class _OwnAiEpochAppLock extends AppLockController {
  _OwnAiEpochAppLock({
    required super.persistence,
    required super.auth,
    required this.invalidate,
  });
  final void Function() invalidate;
  @override
  void lock() {
    super.lock();
    invalidate();
  }
}

class _AttachmentDraft {
  const _AttachmentDraft({
    required this.picked,
    required this.name,
    required this.kind,
    required this.generation,
    required this.connection,
    required this.conversationId,
  });
  final PickedAttachment picked;
  final String name;
  final String kind;
  final int generation;
  final HostConnection connection;
  final String conversationId;
}

class _SyncInterrupted implements Exception {
  const _SyncInterrupted();
}

/// One generated room layout waiting for confirmation. It is bound to the
/// session that generated it, so it can never be confirmed by another one.
class _RoomDraft {
  const _RoomDraft({
    required this.generation,
    required this.accountId,
    required this.style,
    required this.preview,
  });

  final int generation;
  final String accountId;

  /// Host `RoomStyle` wire value to save on confirmation.
  final String style;

  /// Readable description of exactly the layout that will be saved.
  final String preview;
}

class _ReadInterrupted implements Exception {
  const _ReadInterrupted();
}

class _PreparedSnapshot {
  _PreparedSnapshot(
    this.storage,
    this.shell,
    this.consent,
    this.transport,
    this.chatEntered,
    this.conversations,
    this.lastHostConversation,
    this.pendingAttachments,
    this.ownAiAccounts,
    this.stickyDirectAccounts,
    this.peerNames,
    this.peerRemarks,
  );
  final ClientPersistence storage;
  final ClientShellController shell;
  final ConversationConsentController consent;
  final HostConnection? transport;
  final bool chatEntered;
  final String? lastHostConversation;

  /// Last-known conversation list restored from the account snapshot. It lets
  /// an offline Android launch open cached chats before the host answers.
  final List<ShellConversation> conversations;

  /// Attachments staged while the host was unreachable, in queue order.
  final List<PendingAttachment> pendingAttachments;

  /// Last accepted own-AI directory restored from the account snapshot. The
  /// offline world cache only knows which villas are the owner's own through
  /// this list; it is never another account's data.
  final List<ShellOwnedAi> ownAiAccounts;

  /// Restored encrypted owner+own-AI fixed member pairs, used only to prove the
  /// canonical sticky chat banner offline. Friend/other-AI pairs are never
  /// persisted or restored.
  final Map<String, Set<String>> stickyDirectAccounts;

  /// Restored default names for direct-chat peers, keyed by account id.
  final Map<String, String> peerNames;

  /// Restored private remarks for direct-chat peers, keyed by account id.
  final Map<String, String> peerRemarks;
}
