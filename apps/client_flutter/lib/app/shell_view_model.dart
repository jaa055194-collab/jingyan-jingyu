import 'package:material_ui/material_ui.dart';

import '../features/chat/peer_identity.dart';
import '../features/official_agent/official_runtime_mode.dart';
import '../features/profile/profile_preferences.dart';
import '../ui/jy_palette.dart';
import '../net/attachment_api.dart';
import '../net/chat_pins_api.dart';
import '../net/flash_photo_api.dart';
import '../net/host_connection.dart' show HostReadCancellation;
import '../net/favorites_api.dart' show FavoriteSaveOutcome;
import '../net/image_generation_api.dart';
import '../net/message_operations_api.dart'
    show MessageWriteOutcome, MessageWriteCancelled;
import '../net/message_reactions_api.dart';
import '../net/mood_api.dart';
import '../net/scheduled_messages_scope.dart';
import 'android_private_ai_chat_port.dart';
import 'notifications/notification_tap.dart';

/// UI-only contract. The runtime owns persistence, network and platform access.
abstract class ShellViewModel extends ChangeNotifier {
  bool get ready;
  bool get busy;
  bool get onboarded;

  /// True when an authenticated host session is available.
  bool get authenticated => connectedAccountId != null;

  /// R3/G7: which official runtime is active. The default keeps every
  /// pre-existing view-model double host-bound, so host-bound behaviour is
  /// unchanged; only the real runtime resolves a local-only mode.
  OfficialRuntimeMode get officialRuntimeMode => OfficialRuntimeMode.hostBound;

  /// R3/G7: true only when the official runtime runs on the stable synthetic
  /// local owner (no signed-in account / no host config).
  bool get officialLocalOnly => officialRuntimeMode.isLocalOnly;

  /// R3/G7: the account that owns official-agent material, mappings, sessions
  /// and runtime switches. Host-bound: the signed-in account. Local-only: the
  /// stable synthetic `local_<...>` owner (never a host account).
  String? get officialOwnerAccountId => connectedAccountId;

  /// True once the user chose to use chat before optional world setup.
  bool get chatEntered;
  bool get locked;
  bool get online;
  String? get error;

  /// R3/N1: the pending notification open request (a consumed tap), or null.
  /// The shell turns it into the same navigation as a normal conversation
  /// select; the chat pane uses it to locate the tapped message.
  NotificationOpenRequest? get notificationOpenRequest => null;

  /// R3/N1: the chat pane reports that it reached the newest edge, so a read
  /// ceiling set while locating a tapped message can be released and the read
  /// position may advance to the head.
  void chatReachedNewestEdge(String conversationId) {}

  /// R3/M4: the chat pane reports that the locate target is actually displayed
  /// ([messageId] at [seq], from the open request with [revision]). The runtime
  /// commits the read only through [seq] and keeps the ceiling until the chat
  /// really reaches the newest edge. Default is a no-op so view-model doubles
  /// stay source-compatible.
  void chatLocatedTarget(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {}

  /// R3/M4: the chat pane reports that the locate target cannot be shown even
  /// after the bounded history load (missing or recalled/deleted). The runtime
  /// keeps the previous read position: nothing is marked read and the paused
  /// state is held until the chat reaches the newest edge or the locate/session
  /// changes. Default is a no-op so view-model doubles stay source-compatible.
  void chatLocateFailed(
    String conversationId, {
    required String messageId,
    required int seq,
    required int revision,
  }) {}

  /// R3/M4: bounded history load around [seq] before a locate is declared
  /// unavailable. Returns true only when the target row is now cached. Default
  /// is false so view-model doubles never invent offline history.
  Future<bool> loadMessageHistoryAround({
    required String conversationId,
    required String messageId,
    required int seq,
  }) async => false;

  /// False until the first-launch film has been played once on this device.
  /// The default keeps older view-model doubles source-compatible and shows no
  /// film; the runtime overrides it from the device preferences.
  bool get splashVideoSeen => true;

  /// Records that the first-launch film has been played.
  Future<void> markSplashVideoSeen() async {}

  /// Tells the runtime whether the chat surface is actually on screen. The
  /// foreground low-latency read runs only for a visible chat; otherwise the
  /// periodic full refresh owns delivery.
  void setChatVisible(bool visible) {}

  // Defaults keep older read-only view-model doubles source-compatible. The
  // runtime overrides all of these.
  List<ShellOwnedAi> get ownAiAccounts => const <ShellOwnedAi>[];
  String? get ownAiNotice => null;
  Object? get ownAiSessionContext => null;
  bool get ownAiLoaded => false;
  Future<void> loadOwnAi() async {}
  Future<void> createOwnAi(String displayName) async {}
  Future<void> removeOwnAi(String accountId) async {}

  /// Opaque runtime-issued session/lock epoch for an explicit confirmation.
  Object? get ownAiDirectContext => null;
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      const ShellOwnAiDirectState();
  Future<void> loadOwnAiDirectConsent(String aiAccountId) async {}
  Future<void> setOwnAiDirectConsent(
    String aiAccountId, {
    required String profileId,
    required int expectedRevision,
    required bool enabled,
    required Object interactionContext,
  }) async {}

  /// Read-only host chat-model metadata for the offline direct-chat settings.
  /// The default is honest absence: a view-model double cannot fabricate a
  /// provider and must not imply the host was read.
  Future<PrivateAiHostChatConfig> readOwnAiHostChatConfig(
    String aiAccountId,
  ) async => const PrivateAiHostChatConfig.unavailable('当前入口未连接宿主模型配置读取。');

  /// Conversation id of the user's own AI partner direct chat, or null while
  /// it is unknown. The default takes the first account in [ownAiAccounts]
  /// whose [ownAiDirectState] names a conversation.
  String? get partnerConversationId {
    for (final ai in ownAiAccounts) {
      final id = ownAiDirectState(ai.accountId).conversationId;
      if (id != null && id.isNotEmpty) return id;
    }
    return null;
  }

  /// AC-12 settings and one explicit generation for a canonical owner↔own-AI
  /// conversation. Unsupported view models expose no command affordance.
  Future<ImageGenerationSettings?> imageGenerationSettingsFor(
    String conversationId,
  ) async => null;

  Future<GeneratedImageRecord?> generateImageFor(
    String conversationId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async => null;

  Future<GeneratedImageRecord?> generateImageForFriend(
    String aiProfileId,
    String friendAccountId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async => null;

  /// The AI whose canonical owner-direct chat is [conversationId], or null.
  /// The runtime overrides this with its live ownership/session proof; the
  /// default resolves nothing, so older view-model doubles stay source-
  /// compatible and never fabricate a canonical chat.
  String? stickyAiForConversation(String conversationId) => null;

  /// CR-04 mood weather client for the canonical owner↔own-AI chat. Present
  /// only while the runtime's session is authenticated, online, unlocked and
  /// the account is one of the current owner's enabled AI accounts; the
  /// default returns null so no entry is offered when it cannot be honest.
  MoodApi? moodApiFor(String aiAccountId) => null;

  /// An account-scoped host conversation. Consumed once after the first
  /// authenticated list read, never in place of a notification or share.
  String? takeStartupConversation() => null;

  /// A deliberate return to the overview also clears the next launch target.
  Future<void> forgetStartupConversation() async {}

  String? get selectedConversationId;
  List<ShellConversation> get conversations;

  /// False until the first read of the conversation list has finished, even a
  /// failed one, so the UI can tell "loading" apart from "empty".
  bool get conversationsLoaded => true;
  List<ShellMessage> get messages;
  int get queuedCount;

  /// Sends that are still waiting for the network. An item already submitted is
  /// in flight and must not read as an offline queue; the default keeps older
  /// view-model doubles source-compatible by falling back to [queuedCount].
  int get queuedWaitingCount => queuedCount;
  String get draft;
  bool get aiConsentGranted;
  bool get appLockEnabled;
  bool get hideNotificationBody;

  /// Device-level 「Agent 通知」 preference (default on). When off, task-channel
  /// intents (Agent 定时任务/写回) post no system notification and only reach
  /// the Agent task page.
  bool get agentNotificationsEnabled => true;
  bool get autoStart;
  ThemeMode get themeMode;
  double get fontScale;

  /// Device-local visual palette. New installs use the warm Almond Tea
  /// palette; older theme/font preferences remain independent of this choice.
  JyPalettePreset get palettePreset => JyPalettePreset.almondTea;

  /// Optional custom action color used when [palettePreset] is [custom].
  Color? get customAccent => null;

  /// This device's local profile customisation. The host has no profile or
  /// avatar API yet, so these values never come from or sync to the host.
  ///
  /// Empty [profileDisplayName]/[profileSignature] mean "no local override";
  /// the profile screen falls back to the connected account id or 「我」.
  String get profileDisplayName => '';
  String get profileSignature => '';

  /// Built-in avatar style id; [ProfileAvatarStyleIds.defaultStyle] when unset.
  String get profileAvatarStyle => ProfileAvatarStyleIds.defaultStyle;

  /// Reduce-motion preference; when true the shell also turns off Material's
  /// own animations.
  bool get reduceMotion => false;
  Future<void> setReduceMotion(bool value) async {}

  /// Saves the device-local redesign palette immediately.
  Future<void> setPalettePreset(JyPalettePreset value) async {}

  /// Saves the device-local custom action color immediately.
  Future<void> setCustomAccent(Color value) async {}

  /// Whether the last login explicitly allowed plaintext HTTP. Remembered for
  /// the next login; HTTPS remains the default.
  bool get allowInsecureHttp => false;
  Future<void> setAllowInsecureHttp(bool value) async {}

  /// R3/A3: whether the ordinary Settings entry opens the new "我的附件" list
  /// (default) or the legacy read-only attachment list. Device-local preference;
  /// both entries share the same source authorization. Older doubles default
  /// to the new entry and accept/ignore the setter.
  bool get myAttachmentsNewEntry => true;
  Future<void> setMyAttachmentsNewEntry(bool value) async {}
  String? get roomPreview;
  String? get connectedAccountId => null;

  /// Ends the current host session and returns to host connection onboarding.
  /// The default keeps older UI-only doubles source-compatible.
  Future<void> logout() async {}

  Future<void> connectHost(
    String address,
    String invite, {
    String displayName = '',
    String password = '',
    String deviceName = '',
    String accountId = '',
    bool allowInsecureHttp = false,
  });

  /// Enter the existing chat shell without completing world setup.
  Future<void> enterChat();
  Future<void> chooseCharacter(String characterId);

  /// Mirrors this device's enabled avatar to the host as a reference only
  /// (`kind` + `modelId`, never model bytes). Returns whether the host accepted
  /// it; the default does nothing, so older view-model doubles stay compatible
  /// and the device-local selection is unaffected either way.
  Future<bool> syncAvatarReference({
    required String kind,
    required String modelId,
  }) async => false;

  Future<void> generateRoom(String preset);
  Future<void> confirmRoom();
  Future<void> selectConversation(String id);
  Future<void> createGroup(String name);
  Future<void> refreshConversations();

  /// Opens (or creates) the host's direct conversation with friend
  /// [accountId] and returns its conversation id, or null when the attempt
  /// went stale (logout, lock or account switch mid-request). Only an
  /// authenticated, unlocked, online session may open one; every failure
  /// throws a [DirectChatOpenException] whose message is final user-readable
  /// copy. The mapped row is appended only when the list does not already
  /// know it; nothing is fabricated locally. Older view-model doubles cannot
  /// open direct chats and keep the null default.
  Future<String?> openDirectConversation(String accountId) async => null;

  /// Checks current visibility and consent for this shortcut without sending.
  Future<OwnAiChatEntry> checkOwnAiChatEntry(String aiAccountId) async =>
      OwnAiChatEntry.unavailable;
  Future<void> addGroupMember(String groupId, String accountId);
  bool get canAddMembersToSelectedGroup;
  void updateDraft(String value);
  Future<void> sendMessage();
  bool get canMentionAi;
  Future<void> sendMentionedMessage({
    required String conversationId,
    required String expectedDraft,
    required String aiAccountId,
  });

  /// Queues one permanently failed send again under its original clientMsgId,
  /// so the host's idempotency key keeps a retry from duplicating the row. The
  /// superseded failed row disappears; a retry that fails again shows a new
  /// failure state. Older view-model doubles cannot retry and keep the no-op.
  Future<void> retryFailedMessage(String clientMsgId) async {}
  Future<void> setAiConsent(bool allowed);

  /// Open the picker and stage a selection without uploading it.
  Future<void> attachFile(String kind);

  /// Basename of the attachment staged for the current conversation, if any.
  String? get selectedAttachmentName => null;
  Future<void> sendSelectedAttachment() async {}
  Future<void> discardSelectedAttachment() async {}

  /// The persisted/visible draft for a conversation, without changing selection.
  String draftFor(String conversationId) => '';

  /// Present only for an authenticated, online, unlocked current group chat.
  /// Captured at route open; every read and write rechecks this same scope.
  ScheduledMessagesScope? scheduledMessagesScope(String conversationId) => null;

  /// A transient OS-shared text value; never includes native intent fields.
  ShellIncomingShare? get incomingSharedText => null;
  String? get incomingShareNotice => null;

  /// Changes whenever a pending share or its authenticated target is invalidated.
  Object? get shareInteractionContext => null;

  Future<bool> useSharedTextInDraft(
    String conversationId, {
    required Object interactionContext,
  }) async => false;

  Future<void> discardSharedText() async {}

  /// Explicitly opens the image referenced by a canonical message. Returns
  /// null when the request is stale, refused or unavailable; never throws.
  Future<MessageImage?> openImageAttachment(String messageId) async => null;

  /// True when this platform may send flash photos (Android only in this
  /// slice). The other platforms show the honest unsupported state.
  bool get supportsFlashPhoto => false;

  /// Picks one image, uploads it as an image attachment and sends it as a
  /// `flash` message. The list row shows only a sent placeholder; bytes are
  /// fetched later through [openFlashPhoto]. Nothing is fabricated locally.
  Future<void> sendFlashPhoto() async {}

  /// One explicit view-once open. Returns null when the request is stale,
  /// refused or unavailable; the caller must not cache the bytes.
  Future<FlashPhotoOpen?> openFlashPhoto(String messageId) async => null;

  /// Burns this viewer's copy after the view ends. Hiding the local row must
  /// not depend on this network write succeeding.
  Future<void> consumeFlashPhoto(String messageId) async {}

  /// True when this platform can record voice messages (Android only).
  bool get supportsVoiceRecording => false;

  /// True while one recording is running; the runtime auto-stops at the cap.
  bool get voiceRecording => false;

  Future<void> startVoiceRecording() async {}
  Future<void> stopVoiceRecording() async {}
  Future<void> cancelVoiceRecording() async {}

  /// One explicit transcription of a visible WAV audio message. Returns the
  /// host-confirmed text or null (stale/refused/unavailable). The result stays
  /// in memory for the current session only and never enters AI context.
  Future<String?> transcribeVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
  }) async => null;

  /// A pin for one authenticated, unlocked chat selection. Old controls must
  /// present the context originally rendered, not capture a new one on tap.
  Object? get messageFavoriteContext => null;

  /// An in-memory duplicate guard, not a claim that the host saved the row.
  bool hasSubmittedMessageFavorite(String messageId) => false;

  Future<FavoriteSaveOutcome> saveMessageFavorite({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async => FavoriteSaveOutcome.cancelled;

  bool get supportsVoicePlayback => false;
  ShellVoicePlayback? get voicePlayback => null;

  /// True when this platform can play a host-synthesized reading of one AI text
  /// message through the same single native playback channel. The runtime also
  /// requires the host's local TTS/speaker setup to be complete.
  bool get supportsAssistantVoice => false;

  /// The one explicit reading attempt in flight, or null. Shares the single
  /// playback slot with [voicePlayback]: starting one refuses the other.
  ShellVoicePlayback? get assistantVoicePlayback => null;

  /// Honest reason shown in the pane when reading is unavailable on a platform
  /// that could otherwise play it (for example an unconfigured local voice
  /// vendor). Null when reading is available or simply unsupported.
  String? get assistantVoiceNotice => null;

  /// True when host-backed message operations (edit/recall) can be issued for the
  /// current authenticated, unlocked, online chat session.
  bool get messageOperationsAvailable => false;

  /// Opaque session/selection epoch. A control must pass the context it was
  /// rendered with; the runtime refuses a stale confirmation.
  Object? get messageOperationsContext => null;

  bool get supportsChatPins => false;

  /// Host-confirmed pin IDs intersected with this selection's live history.
  Future<ChatPinsRead> readChatPins({
    required String conversationId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
    HostReadCancellation? cancellation,
  }) async => const ChatPinsUnavailable();

  Future<ChatPinWrite> setMessagePinned({
    required String conversationId,
    required String messageId,
    required bool pinned,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async => ChatPinWrite.cancelled;

  bool get supportsMessageReactions => false;

  /// Only fixed aggregate counts and the current account's active state cross
  /// into the view. The selection, row and route must all still be current.
  Future<ReactionRead> readMessageReactions({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
    HostReadCancellation? cancellation,
  }) async => const ReactionsUnavailable();

  Future<ReactionWrite> toggleMessageReaction({
    required String conversationId,
    required String messageId,
    required ChatReaction choice,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async => const ReactionCancelled();

  /// Replaces one own message body. The runtime validates the current session,
  /// selection and canonical row again before any request.
  Future<MessageWriteOutcome> editMessage({
    required String conversationId,
    required String messageId,
    required String expectedText,
    required String text,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async => const MessageWriteCancelled();

  /// Recalls one own message inside the host's 24h window.
  Future<MessageWriteOutcome> recallMessage({
    required String conversationId,
    required String messageId,
    required Object expectedContext,
    required bool Function() viewIsCurrent,
  }) async => const MessageWriteCancelled();

  /// Starts one explicit play for a visible, sent voice message. The pane
  /// supplies its current-route check and, when present, its frame barrier.
  Future<void> playVoiceMessage(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {}

  /// The pane can stop only playback it started, including when it is removed.
  void stopVoicePlayback({bool Function()? viewIsCurrent}) {}

  /// Starts one explicit reading of a visible, eligible AI text message in the
  /// current owner-private chat. The pane supplies its route check and frame
  /// barrier; the runtime revalidates the session, selection and canonical row.
  Future<void> playAssistantVoice(
    String messageId, {
    required bool Function() viewIsCurrent,
    Future<void> Function()? waitForView,
  }) async {}

  /// The pane can stop only the reading attempt it started, including when the
  /// pane is removed.
  void stopAssistantVoice({bool Function()? viewIsCurrent}) {}

  Future<void> setAppLock(bool enabled, String pin);
  Future<void> unlock(String pin);
  Future<void> setHideNotificationBody(bool value);
  Future<void> setAgentNotificationsEnabled(bool value) async {}
  Future<void> setAutoStart(bool value);
  Future<void> setThemeMode(ThemeMode value);
  Future<void> setFontScale(double value);

  /// Saves the local-only profile fields to this device. Empty values clear
  /// the override and return to the default; the runtime validates and bounds
  /// what it stores. These setters never talk to the host.
  Future<void> setProfileDisplayName(String value) async {}
  Future<void> setProfileSignature(String value) async {}
  Future<void> setProfileAvatarStyle(String value) async {}

  /// Saves this device's private remark for one direct-chat peer. An empty
  /// value clears it and brings the peer's default name back. The remark is
  /// stored only on this device for the signed-in account and is never sent to
  /// the host, so nobody else can see it. Throws a [FormatException] with
  /// final user-readable copy when the value is not acceptable or nothing can
  /// be saved; older view-model doubles accept and ignore the call.
  Future<void> setPeerRemark(String accountId, String remark) async {}

  void clearError();
}

enum ShellVoicePhase { loading, playing, denied, unavailable }

/// Maximum characters the host accepts for one read-aloud synthesis. Mirrors
/// `VoiceApi.maxSpeechCharacters`; the app layer owns the UI eligibility check.
const int assistantVoiceMaxCharacters = 500;

final RegExp _assistantVoiceControl = RegExp(r'[\x00-\x1f\x7f]');

/// Normalizes one canonical plain-text body into the single-line text the host
/// accepts for read-aloud: control characters become spaces and the result is
/// trimmed. Returns null when nothing speakable remains or the text is longer
/// than [assistantVoiceMaxCharacters]; a message is never silently truncated.
String? normalizeAssistantVoiceText(String? text) {
  if (text == null) return null;
  final normalized = _assistantVoiceControl.hasMatch(text)
      ? text.replaceAll(RegExp(r'[\x00-\x1f\x7f]+'), ' ').trim()
      : text.trim();
  if (normalized.isEmpty || normalized.length > assistantVoiceMaxCharacters) {
    return null;
  }
  return normalized;
}

class ShellVoicePlayback {
  const ShellVoicePlayback(this.messageId, this.phase);

  final String messageId;
  final ShellVoicePhase phase;
}

enum OwnAiChatEntry {
  ready,
  busy,
  unavailable,
  notVisible,
  consentChanged,
  cancelled,
}

/// The user-readable failure of an explicit direct-chat open. The message is
/// final UI copy produced by the runtime (never transport or host material);
/// callers display it verbatim and do not rewrap it.
class DirectChatOpenException implements Exception {
  const DirectChatOpenException(this.message);
  final String message;
  @override
  String toString() => message;
}

enum ShellOwnAiDirectPhase { unknown, loading, ready, uncertain }

/// Missing/uncertain state is not an explicit off grant. UI must check phase
/// and obtain a fresh runtime-issued context before an explicit CAS mutation.
class ShellOwnAiDirectState {
  const ShellOwnAiDirectState({
    this.phase = ShellOwnAiDirectPhase.unknown,
    this.profileId,
    this.revision,
    this.enabled,
    this.conversationId,
    this.notice,
  });
  final ShellOwnAiDirectPhase phase;
  final String? profileId;
  final int? revision;
  final bool? enabled;
  final String? conversationId;
  final String? notice;
}

class ShellIncomingShare {
  const ShellIncomingShare({required this.text});

  final String text;
}

class ShellOwnedAi {
  const ShellOwnedAi({
    required this.accountId,
    required this.displayName,
    required this.disabled,
  });
  final String accountId;
  final String displayName;
  final bool disabled;
}

class ShellConversation {
  const ShellConversation({
    required this.id,
    required this.title,
    this.preview = '',
    this.unread = 0,
    this.kind = 'unknown',
    this.ownerAccountId,
    this.lastActivityAt,
    this.peer,
  });
  final String id;
  final String title;
  final String preview;
  final int unread;
  final String kind;
  final String? ownerAccountId;

  /// Latest known activity, for the row's time label; null without data.
  final DateTime? lastActivityAt;

  /// Who the other side of a direct chat is; null for a group, for a chat
  /// whose member pair this device has not read, and for older doubles.
  final ShellPeer? peer;

  /// The name shown for this conversation: the peer's private remark or
  /// default name when a direct chat has one, otherwise the plain [title].
  String get displayTitle {
    final String name = peer?.displayName ?? '';
    return name.isNotEmpty ? name : title;
  }
}

class ShellMessage {
  const ShellMessage({
    required this.id,
    required this.text,
    this.outgoing = false,
    this.status = '已发送',
    this.attachmentId,
    this.attachmentName,
    this.imageAttachment = false,
    this.fileAttachment = false,
    this.generated = false,
    this.generatedLabel,
    this.voiceAttachment = false,
    this.favoriteEligible = false,
    this.senderOwnedAi = false,
    this.copyText,
    this.sentAt,
    this.edited = false,
    this.recalled = false,
    this.operationEligible = false,
    this.viewOnce = false,
    this.viewOnceOpenedLocal = false,
    this.transcript,
    this.transcriptPending = false,
    this.pending = false,
    this.retryable = false,
    this.clientMsgId,
    this.aiDraft = false,
    this.aiDraftFailed = false,
  });
  final String id;
  final String text;
  final bool outgoing;
  final String status;

  /// Canonical synced message only: outbox/dropped rows never carry a ref.
  final String? attachmentId;
  final String? attachmentName;
  final bool imageAttachment;

  /// R3/A3: canonical `file` message with a host attachment id. The chat bubble
  /// renders the shared download card (deterministic refId from [id]) instead
  /// of a plain name; never set for recalled, pending or id-less rows.
  final bool fileAttachment;
  final bool generated;
  final String? generatedLabel;
  final bool voiceAttachment;

  /// Set only for a canonical synced row without a recall marker.
  final bool favoriteEligible;

  /// Set only when the sender is one of the current human's own AI accounts
  /// (and that account is not disabled). Used to gate private-chat read-aloud.
  final bool senderOwnedAi;

  /// Exact text of a live canonical text message; never a display label.
  final String? copyText;
  final DateTime? sentAt;

  /// Locally confirmed edit by this device for a canonical row.
  final bool edited;

  /// Recalled rows render a placeholder only; their body has no plaintext.
  final bool recalled;

  /// Runtime says this canonical row is visible and actionable in the current
  /// session. UI still checks the per-action preconditions.
  final bool operationEligible;

  /// True for a canonical `flash` message row. The bubble renders a
  /// placeholder and an explicit one-shot open action, never a thumbnail.
  final bool viewOnce;

  /// This device already burned the flash row: the open action is hidden and
  /// the host's next sync prunes the row for this viewer.
  final bool viewOnceOpenedLocal;

  /// Host-confirmed transcription of one visible WAV audio message. Held in
  /// memory only and never written to disk or sent to any AI context.
  final String? transcript;

  /// One explicit transcription request is in flight for this row.
  final bool transcriptPending;

  /// Local echo of a send the host has not confirmed yet: the row is shown at
  /// once and is replaced by the canonical row when it arrives. It is never a
  /// canonical message and carries no host identity.
  final bool pending;

  /// A permanently failed send whose row can be queued again under the same
  /// [clientMsgId]; the pane offers an explicit retry for it.
  final bool retryable;

  /// The outbox idempotency key of a local row (pending echo or failed send).
  final String? clientMsgId;

  /// Ephemeral AI reply preview streamed before the canonical AI row exists.
  /// Untrusted preview text only: it is never persisted, copied or re-sent.
  final bool aiDraft;

  /// The preview's attempt ended with a host failure: the row stays visible
  /// with its reason and shows no progress marker. The host never re-dispatches
  /// a failed reply, so there is no retry to offer.
  final bool aiDraftFailed;

  bool get canEdit => operationEligible && outgoing && canCopy;

  /// Client-side preview of the host's 24h window; the host stays authoritative.
  bool get canRecall =>
      operationEligible &&
      outgoing &&
      !recalled &&
      sentAt != null &&
      DateTime.now().difference(sentAt!) <= const Duration(hours: 24);

  bool get canCopy => !recalled && copyText?.trim().isNotEmpty == true;

  /// Text the host accepts for read-aloud, or null when this row is not live,
  /// non-outgoing plain text from one of the human's own enabled AI accounts.
  /// The host still re-checks ownership and consent server-side.
  String? get assistantVoiceText => !outgoing && !recalled && senderOwnedAi
      ? normalizeAssistantVoiceText(copyText)
      : null;

  /// Whether the private-chat read-aloud control may be offered for this row.
  bool get assistantVoiceEligible => assistantVoiceText != null;
}
