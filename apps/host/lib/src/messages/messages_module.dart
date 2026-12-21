/// 消息模块：装配 [MessageStore] 并暴露发送与差集路由。
///
/// Membership is required for sending and reading. A missing policy fails closed.
/// Social services register visibility and optional history boundaries.
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../audit/audit_log.dart';
import '../references/content_references.dart';
import '../runtime/single_flight_tick.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import 'attachments.dart';
import 'accepted_message_dispatcher.dart';
import 'accepted_message_observer.dart';
import 'blind_index.dart';
import 'favorites.dart';
import 'flash_photos.dart';
import '../storage/message_seq_deletions.dart';
import 'message_dispatch.dart';
import 'message_store.dart';
import 'sqlite_message_store.dart';
import 'pins.dart';
import 'reactions.dart';
import 'scheduled.dart';
import 'search.dart';
import 'search_cursor.dart';
import 'search_domains.dart';

/// 会话成员校验。未登记真实策略时拒绝读取和发送。
abstract class MembershipCheck {
  Future<bool> canPost(String accountId, String conversationId);
  Future<bool> canRead(String accountId, String conversationId);
}

/// Optional server-side lower bound for visible message history.
abstract class HistoryMembershipCheck implements MembershipCheck {
  /// Null means the conversation is not visible; otherwise the first visible seq.
  Future<int?> firstVisibleSeq(String accountId, String conversationId);
}

class _DenyAll implements MembershipCheck {
  @override
  Future<bool> canPost(String accountId, String conversationId) async => false;
  @override
  Future<bool> canRead(String accountId, String conversationId) async => false;
}

/// Trusted composition hook for HTTP sends, called after existing prechecks.
///
/// A successful result must represent an already committed append before it is
/// returned: indexing and accepted-message observers run afterwards. A failure
/// is returned without falling back to the default store. Authorization and
/// transaction ownership remain the caller's responsibility.
typedef IncomingMessageAppend =
    Future<Result<AppendResult>> Function({
      required String conversationId,
      required String senderId,
      required String clientMsgId,
      required MessageKind kind,
      required Map<String, Object?> body,
    });

/// 消息模块。
class MessagesModule extends HostModule {
  MessagesModule({
    MessageStore? store,
    IncomingMessageAppend? appendIncoming,
    Authenticator? authenticate,
    ScheduledMessageService? scheduled,
    ReactionsService? reactions,
    MessageSearchService? search,
    PinsService? pins,
    BlindIndexService? blind,
    FavoritesService? favorites,
    AttachmentService? attachments,
    FlashPhotoService? flash,
    AcceptedMessageDispatcher? acceptedDispatch,
    MessageDeletionLog? deletions,
    ContentReferenceService? references,
    MomentSearchPage? momentSearch,
    OwnerAiDirectReadableInTx? ownerAiDirectReadable,
    Database? database,
    ColumnCipher? cipher,
    this.clock = const SystemClock(),
  }) : _store = store ?? InMemoryMessageStore(),
       _appendIncoming = appendIncoming,
       _authenticate = authenticate,
       _scheduled = scheduled,
       _reactions = reactions,
       _searchService = search,
       _pins = pins,
       _blind = blind,
       _favorites = favorites,
       _attachments = attachments,
       _flash = flash,
       _dispatch = acceptedDispatch,
       _deletions = deletions,
       _references = references,
       _momentSearch = momentSearch,
       _ownerAiDirectReadable = ownerAiDirectReadable,
       _database = database,
       _cipher = cipher;

  final MessageStore _store;
  final IncomingMessageAppend? _appendIncoming;
  final Authenticator? _authenticate;
  final ScheduledMessageService? _scheduled;
  final ReactionsService? _reactions;
  final MessageSearchService? _searchService;
  final PinsService? _pins;
  final BlindIndexService? _blind;
  final FavoritesService? _favorites;
  final AttachmentService? _attachments;
  final FlashPhotoService? _flash;
  final AcceptedMessageDispatcher? _dispatch;

  /// R3/M4 FR-17：动态域分页搜索端口（composition root 注入
  /// `MomentService.searchPage`，`messages` 模块不反向依赖 `moments`）。
  /// 未注入时动态域搜索 fail-closed（内部错误），不返回空结果冒充无命中。
  final MomentSearchPage? _momentSearch;

  /// R3/M4 FR-17：owner-AI 直聊可见性裁决端口（composition root 注入
  /// `OwnerAiDirectConsent` 适配；`messages` 模块不依赖 `social`）。
  final OwnerAiDirectReadableInTx? _ownerAiDirectReadable;

  /// R3/M4 FR-17：会话/链接域搜索与签名游标需要数据库与列加密；未装配
  /// （隔离夹具）时会话/链接域返回内部不可用，文件/收藏旧路径不受影响。
  final Database? _database;
  final ColumnCipher? _cipher;
  SearchCursorCodec? _searchCursorCodec;
  ConversationSearchService? _conversationSearch;
  LinkSearchService? _linkSearch;

  /// 账号离开后的合法删除标记（P1-01）；未装配时保持严格连续语义。
  final MessageDeletionLog? _deletions;

  /// R3/A1 unified reference decision used by message attachment bytes, file
  /// search and favorites. Unwired fixtures keep the pre-A1 per-source rules;
  /// the default host always wires it.
  final ContentReferenceService? _references;
  final Clock clock;
  late HostServices _services;
  Timer? _deliveryTimer;
  final SingleFlightTick _deliveryTick = SingleFlightTick(
    'messages.deliverDue',
  );

  /// 同步翻页上限：闪照被整页隐藏时最多继续向后取这么多页，避免一次请求
  /// 长时间占用；超过时如实返回 `hasMore:false`，绝不返回空页 + hasMore。
  static const int _maxFlashSyncPages = 100;

  @override
  String get name => 'messages';

  @override
  Future<void> configure(HostServices services) async {
    _services = services;
    services.provide<MessageStore>(_store, owner: name);
    final dispatch = _dispatch;
    if (dispatch != null) {
      services.provide<AcceptedMessageDispatcher>(dispatch, owner: name);
      // R3 M1: appends and edit/recall through the SQLite store register their
      // per-destination dispatch jobs inside the same transaction.
      final store = _store;
      if (store is SqliteMessageStore) {
        store.followUps = dispatch;
      }
    }
    _scheduled?.onDelivered = _publishScheduledDelivered;
  }

  @override
  Future<void> start() async {
    final dispatch = _dispatch;
    if (dispatch != null) {
      await dispatch.start(_services);
    }
    final scheduled = _scheduled;
    if (scheduled == null) return;
    _deliveryTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      unawaited(
        _deliveryTick.run(() async {
          await scheduled.deliverDue(
            onDelivered: _publishScheduledDelivered,
          );
        }),
      );
    });
  }

  /// Scheduled rows commit inside [ScheduledMessageService]; this runs only
  /// after that transaction returns. When the durable dispatcher has registered
  /// the scheduled message's index/event lanes in that same transaction, this
  /// callback becomes a no-op so the queue is the single post-commit path. Older
  /// delivered rows without queued jobs keep the inline recovery path.
  Future<void> _publishScheduledDelivered(StoredMessage message) async {
    final dispatch = _dispatch;
    if (dispatch != null &&
        await dispatch.hasDispatchJobs(message.messageId)) {
      return;
    }
    _publishAccepted(message);
    final blind = _blind;
    if (blind != null && message.kind != MessageKind.flash) {
      try {
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: message.conversationId,
          body: message.body,
        );
      } catch (_) {
        // Search indexing is best-effort after the message is committed.
      }
    }
  }

  @override
  Future<void> stop() async {
    _deliveryTimer?.cancel();
    _deliveryTimer = null;
    await _dispatch?.stop();
  }

  /// Best-effort real-time fan-out. Polling remains the compatibility fallback,
  /// so a missing or failing publisher never changes send semantics.
  void _publishAccepted(StoredMessage message) {
    if (message.kind == MessageKind.flash) {
      // Flash bodies must not enter any broadcast/search/model surface (C-2).
      return;
    }
    try {
      _services.maybeGet<MessageEventPublisher>()?.publishMessageEvent(
        message.toPayload(),
      );
    } catch (_) {
      // Optional real-time delivery; the client still syncs.
    }
  }

  /// 编辑/撤回的实时扇出（P1-03）。失败只影响实时性：差集同步的
  /// `revisions` 仍会让另一端收敛，因此绝不改变写入结果。
  void _publishRevision(StoredMessage message) {
    if (message.revision < 1 || message.kind == MessageKind.flash) return;
    try {
      _services.maybeGet<MessageRevisionPublisher>()?.publishMessageRevision(
        message.toPayload(),
      );
    } catch (_) {
      // Optional real-time delivery; the client still syncs.
    }
  }

  /// 账号+会话合并已读上界的实时扇出（P2-01）。只在最大值前进时发布；
  /// 失败只影响实时性，差集同步的 `accountReadSeq` 仍会让另一端收敛。
  void _publishRead(String conversationId, String accountId, int readSeq) {
    try {
      _services.maybeGet<MessageReadPublisher>()?.publishMessageRead(
        conversationId: conversationId,
        accountId: accountId,
        accountReadSeq: readSeq,
      );
    } catch (_) {
      // Optional real-time delivery; the client still syncs.
    }
  }

  MembershipCheck get _members =>
      _services.maybeGet<MembershipCheck>() ?? _DenyAll();

  @override
  void mount(Router router) {
    router.post(Routes.messages, _send);
    router.post(Routes.messageRecall, _recall);
    router.post(Routes.messageEdit, _edit);
    router.get(Routes.messageEdits, _editHistory, access: Access.admin);
    router.post(Routes.scheduledMessages, _schedule);
    router.get(Routes.scheduledMessages, _listScheduled);
    router.delete(Routes.scheduledMessage, _cancelScheduled);
    router.post(Routes.messageReactions, _react);
    router.get(Routes.messageReactions, _reactionsList);
    router.get(Routes.search, _search);
    router.post(Routes.favorites, _addFavorite);
    router.get(Routes.favorites, _listFavorites);
    router.delete(Routes.favorite, _removeFavorite);
    router.add('PATCH', Routes.favorite, _updateFavorite);
    router.post(Routes.messagePin, _pin);
    router.delete(Routes.messagePin, _unpin);
    router.get(Routes.conversationPins, _pinsList);
    router.post(Routes.messageAck, _ack);
    router.get(Routes.sync, _sync);
    router.get(
      Routes.messageAttachment,
      (request) => _messageAttachment(request, MessageKind.image),
    );
    router.get(
      Routes.messageVoiceAttachment,
      (request) => _messageAttachment(request, MessageKind.audio),
    );
    router.post(Routes.messageFlashPhoto, _openFlash);
    router.post(Routes.messageFlashPhotoConsume, _consumeFlash);
  }

  /// 闪照消息不进入任何模型/搜索/互动面（C-2）。消息作用域的操作在改动前
  /// 先证明目标不是闪照行；未接闪照服务时保持既有行为。
  Future<bool> _isFlashMessage(String conversationId, String messageId) async {
    if (_flash == null) return false;
    final message = await _store.read(
      conversationId: conversationId,
      messageId: messageId,
    );
    return message.isOk && message.value.kind == MessageKind.flash;
  }

  /// 闪照打开：成员 + 历史边界后下发一次性图片字节，并记录一次查看。
  Future<HostResponse> _openFlash(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    final flash = _flash;
    if (flash == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'flash photos unavailable'),
      );
    }
    final notFound = HostResponse.failure(
      const Failure(FailureCode.notFound, 'not visible'),
    );
    if (!await _members.canRead(principal.accountId, conversationId)) {
      return notFound;
    }
    final history = _services.maybeGet<HistoryMembershipCheck>();
    // Byte-serving must fail closed without the history boundary.
    if (history == null) return notFound;
    final first = await history.firstVisibleSeq(
      principal.accountId,
      conversationId,
    );
    if (first == null) return notFound;
    final message = await _store.read(
      conversationId: conversationId,
      messageId: messageId,
    );
    if (message.isErr ||
        message.value.kind != MessageKind.flash ||
        message.value.seq < first ||
        message.value.body['recalled'] == true) {
      return notFound;
    }
    final opened = await flash.open(
      viewerId: principal.accountId,
      conversationId: conversationId,
      messageId: messageId,
    );
    if (opened.isErr) return HostResponse.failure(opened.failureOrNull!);
    // 焚毁审计在第一次打开（一次性查看被消耗）时记录：5 秒窗口后的自动焚毁
    // 没有请求上下文，不能补记；这里只记 id，不记图片内容/文件名。
    final audit = _services.maybeGet<AuditLog>();
    if (audit != null) {
      try {
        await audit.record(
          AuditEntry(
            at: clock.now(),
            actorId: principal.accountId,
            action: 'message.flash.consume',
            targetKind: 'message',
            targetId: messageId,
            meta: {
              'conversationId': conversationId,
              'viewerId': principal.accountId,
            },
          ),
        );
      } catch (_) {}
    }
    return HostResponse(
      200,
      json: opened.value.toJson(),
      headers: const {
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      },
    );
  }

  /// 闪照焚毁：幂等；从未打开过返回 409。成员/历史边界外统一 404。
  Future<HostResponse> _consumeFlash(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    final flash = _flash;
    if (flash == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'flash photos unavailable'),
      );
    }
    final notFound = HostResponse.failure(
      const Failure(FailureCode.notFound, 'not visible'),
    );
    if (!await _members.canRead(principal.accountId, conversationId)) {
      return notFound;
    }
    final history = _services.maybeGet<HistoryMembershipCheck>();
    if (history == null) return notFound;
    final first = await history.firstVisibleSeq(
      principal.accountId,
      conversationId,
    );
    if (first == null) return notFound;
    final message = await _store.read(
      conversationId: conversationId,
      messageId: messageId,
    );
    if (message.isErr ||
        message.value.kind != MessageKind.flash ||
        message.value.seq < first) {
      return notFound;
    }
    final consumed = await flash.consume(
      viewerId: principal.accountId,
      conversationId: conversationId,
      messageId: messageId,
    );
    return HostResponse.fromResult(consumed, (_) => {'consumed': true});
  }

  /// Message-scoped bounded attachment bytes. Authorization precedes any read:
  /// membership, history floor, then the message, then the attachment. Every
  /// authorization/missing/invalid-content failure is a uniform 404.
  Future<HostResponse> _messageAttachment(
    HostRequest request,
    MessageKind kind,
  ) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    final notFound = HostResponse.failure(
      const Failure(FailureCode.notFound, 'not visible'),
    );
    final attachments = _attachments;
    if (attachments == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'attachments unavailable'),
      );
    }
    final refs = _references;
    if (refs != null) {
      // R3/A1 unified decision: current membership + history floor + live,
      // non-recalled/non-flash message + slot still pointing at the object +
      // original sender/conversation grant + active reference state.
      final visible = await refs.resolveSource(
        principal: principal.accountId,
        sourceKind: ContentRefKind.message,
        sourceId: messageId,
        slot: 'attachment',
        purpose: 'preview',
      );
      if (visible.isErr) return notFound;
      final resolved = visible.value;
      if (resolved.messageKind != kind.wire) return notFound;
      if (resolved.conversationId != conversationId) return notFound;
      final senderId = resolved.senderId;
      if (senderId == null) return notFound;
      final readContent = kind == MessageKind.audio
          ? attachments.readVoiceContent
          : attachments.readImageContent;
      final content = await readContent(
        attachmentId: resolved.attachmentId,
        conversationId: conversationId,
        senderId: senderId,
      );
      if (content.isErr) return notFound;
      final media = content.value;
      return HostResponse(
        200,
        json: {
          'mime': media.mime,
          'size': media.size,
          'sha256': media.sha256,
          'dataBase64': base64Encode(media.bytes),
        },
        headers: const {
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
        },
      );
    }
    if (!await _members.canRead(principal.accountId, conversationId)) {
      return notFound;
    }
    final history = _services.maybeGet<HistoryMembershipCheck>();
    // Byte-serving must fail closed: without the history boundary we cannot
    // prove the message is inside the viewer's visible range.
    if (history == null) return notFound;
    final first = await history.firstVisibleSeq(
      principal.accountId,
      conversationId,
    );
    if (first == null) return notFound;
    final message = await _store.read(
      conversationId: conversationId,
      messageId: messageId,
    );
    if (message.isErr || message.value.seq < first) return notFound;
    final stored = message.value;
    final body = stored.body;
    if (body['recalled'] == true || stored.kind != kind) {
      return notFound;
    }
    final attachmentId = body['attachmentId'];
    if (attachmentId is! String) return notFound;
    final readContent = kind == MessageKind.audio
        ? attachments.readVoiceContent
        : attachments.readImageContent;
    final content = await readContent(
      attachmentId: attachmentId,
      conversationId: stored.conversationId,
      senderId: stored.senderId,
    );
    if (content.isErr) return notFound;
    final media = content.value;
    return HostResponse(
      200,
      json: {
        'mime': media.mime,
        'size': media.size,
        'sha256': media.sha256,
        'dataBase64': base64Encode(media.bytes),
      },
      headers: const {
        'Cache-Control': 'no-store',
        'X-Content-Type-Options': 'nosniff',
      },
    );
  }

  Future<int?> _favoriteVisibility(String owner, String conversationId) async {
    if (!await _members.canRead(owner, conversationId)) return null;
    return _services.maybeGet<HistoryMembershipCheck>()?.firstVisibleSeq(
      owner,
      conversationId,
    );
  }

  Future<HostResponse> _addFavorite(HostRequest request) async {
    final favorites = _favorites;
    final principal = request.principal!;
    if (favorites == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'favorites unavailable'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final kind = json['kind'];
    final tagsRaw = json['tags'];
    const fields = {
      'kind',
      'messageId',
      'conversationId',
      'title',
      'content',
      'tags',
      'note',
    };
    if (kind is! String ||
        json.keys.any((key) => !fields.contains(key)) ||
        json.entries.any(
          (entry) =>
              entry.key != 'tags' &&
              entry.value != null &&
              entry.value is! String,
        ) ||
        (tagsRaw != null &&
            (tagsRaw is! List || tagsRaw.any((tag) => tag is! String)))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad kind'),
      );
    }
    final List<String>? tags = tagsRaw == null
        ? null
        : (tagsRaw as List).cast<String>();
    // C-2：闪照消息不可被收藏（收藏会复制/渲染消息正文）。
    final favoriteMessageId = json['messageId'];
    final favoriteConversationId = json['conversationId'];
    if (favoriteMessageId is String &&
        favoriteConversationId is String &&
        await _isFlashMessage(favoriteConversationId, favoriteMessageId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final result = await favorites.add(
      ownerAccountId: principal.accountId,
      kind: kind,
      messageId: json['messageId'] is String
          ? json['messageId'] as String
          : null,
      conversationId: json['conversationId'] is String
          ? json['conversationId'] as String
          : null,
      title: json['title'] is String ? json['title'] as String : null,
      content: json['content'] is String ? json['content'] as String : null,
      tags: tags,
      note: json['note'] is String ? json['note'] as String : null,
      firstVisibleSeq: _favoriteVisibility,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _listFavorites(HostRequest request) async {
    final favorites = _favorites;
    final principal = request.principal!;
    if (favorites == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'favorites unavailable'),
      );
    }
    final result = await favorites.list(
      ownerAccountId: principal.accountId,
      firstVisibleSeq: _favoriteVisibility,
    );
    final tag = request.query['tag'];
    if (tag == null) {
      return HostResponse.fromResult(result, (items) => {'favorites': items});
    }
    if (result.isErr) return HostResponse.fromResult(result);
    final needle = tag.toLowerCase();
    final filtered = <Map<String, Object?>>[
      for (final item in result.value)
        if (_favoriteHasTag(item, needle)) item,
    ];
    return HostResponse.ok({'favorites': filtered});
  }

  bool _favoriteHasTag(Map<String, Object?> item, String tag) {
    final tags = item['tags'];
    if (tags is! List) return false;
    return tags.any((value) => value is String && value.toLowerCase() == tag);
  }

  Future<HostResponse> _removeFavorite(HostRequest request) async {
    final favorites = _favorites;
    final principal = request.principal!;
    final favoriteId = request.pathParams['favoriteId']!;
    try {
      validateId(favoriteId, kind: 'favorite');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (favorites == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'favorites unavailable'),
      );
    }
    final result = await favorites.remove(
      ownerAccountId: principal.accountId,
      favoriteId: favoriteId,
    );
    return HostResponse.fromResult(result, (_) => {'removed': true});
  }

  Future<HostResponse> _updateFavorite(HostRequest request) async {
    final favorites = _favorites;
    final principal = request.principal!;
    final favoriteId = request.pathParams['favoriteId']!;
    try {
      validateId(favoriteId, kind: 'favorite');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (favorites == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'favorites unavailable'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final tagsRaw = json['tags'];
    const fields = {'tags', 'note'};
    if (json.keys.any((key) => !fields.contains(key)) ||
        (tagsRaw != null &&
            (tagsRaw is! List || tagsRaw.any((tag) => tag is! String))) ||
        (json['note'] != null && json['note'] is! String)) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final List<String>? tags = tagsRaw == null
        ? null
        : (tagsRaw as List).cast<String>();
    final result = await favorites.updateMeta(
      ownerAccountId: principal.accountId,
      favoriteId: favoriteId,
      tags: tags,
      note: json['note'] is String ? json['note'] as String : null,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _pin(HostRequest request) async {
    final pins = _pins;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (pins == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'pins unavailable'),
      );
    }
    // C-2：闪照消息不可置顶（不进入置顶/收藏/模型面）。
    if (await _isFlashMessage(conversationId, messageId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final result = await pins.pin(
      conversationId: conversationId,
      messageId: messageId,
      accountId: principal.accountId,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _unpin(HostRequest request) async {
    final pins = _pins;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (pins == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'pins unavailable'),
      );
    }
    final result = await pins.unpin(
      conversationId: conversationId,
      messageId: messageId,
      accountId: principal.accountId,
    );
    return HostResponse.fromResult(result, (_) => {'pinned': false});
  }

  Future<HostResponse> _pinsList(HostRequest request) async {
    final pins = _pins;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    try {
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (pins == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'pins unavailable'),
      );
    }
    final result = await pins.list(
      conversationId: conversationId,
      accountId: principal.accountId,
    );
    return HostResponse.fromResult(result, (items) => {'pins': items});
  }

  /// R3/M4 FR-17：`GET /search` 接受的查询参数（未知参数一律 400）。
  static const Set<String> _searchParams = {
    'q',
    'limit',
    'type',
    'paged',
    'cursor',
    'from',
    'to',
    'conversationId',
    'senderId',
    'kind',
    'tag',
    'authorId',
  };

  static const Set<String> _searchTypes = {
    'message',
    'conversation',
    'file',
    'link',
    'favorite',
    'moment',
  };

  /// 附件 kind 白名单（与 AttachmentService 上传校验一致）。
  static const Set<String> _fileKinds = {
    'file',
    'image',
    'video',
    'voice',
    'text',
    'live2d',
  };

  /// 收藏 kind 白名单（与 FavoritesService 一致）。
  static const Set<String> _favoriteKinds = {'text', 'message', 'link', 'file'};

  HostResponse _invalidSearch(String message) =>
      HostResponse.failure(Failure(FailureCode.invalidArgument, message));

  SearchCursorCodec get _searchCursors =>
      _searchCursorCodec ??= SearchCursorCodec(
        database: _database,
        cipher: _cipher,
      );

  Future<int?> _searchFirstVisible(
    String accountId,
    String conversationId,
  ) async {
    final history = _services.maybeGet<HistoryMembershipCheck>();
    if (history != null) {
      return history.firstVisibleSeq(accountId, conversationId);
    }
    return await _members.canRead(accountId, conversationId) ? 1 : null;
  }

  Future<Result<Map<String, Object?>?>> _decodeDomainCursor({
    required String? cursor,
    required String accountId,
    required String type,
    required String query,
    required Map<String, Object?> filters,
  }) async {
    if (cursor == null) return const Ok(null);
    final decoded = await _searchCursors.decode(
      raw: cursor,
      accountId: accountId,
      type: type,
      query: query,
      filters: filters,
    );
    if (decoded.isErr) return Err(decoded.failureOrNull!);
    return Ok(decoded.value);
  }

  /// 非 message 域的分页封套：`{type, hits, hasMore, nextCursor?}`；
  /// `hasMore` 为真时必带非空 `nextCursor`，为假时绝不带。
  Future<Result<Map<String, Object?>>> _domainPage({
    required String type,
    required String accountId,
    required String query,
    required Map<String, Object?> filters,
    required Result<Map<String, Object?>> result,
  }) async {
    if (result.isErr) return Err(result.failureOrNull!);
    final page = result.value;
    final hits = (page['hits']! as List).cast<Map<String, Object?>>();
    final hasMore = page['hasMore'] == true;
    final position = page['position'];
    if (!hasMore || position is! Map) {
      return Ok({'type': type, 'hits': hits, 'hasMore': false});
    }
    final encoded = await _searchCursors.encode(
      accountId: accountId,
      type: type,
      query: query,
      filters: filters,
      position: <String, Object?>{
        for (final entry in position.entries)
          if (entry.key is String) entry.key as String: entry.value,
      },
    );
    if (encoded.isErr) return Err(encoded.failureOrNull!);
    return Ok({
      'type': type,
      'hits': hits,
      'hasMore': true,
      'nextCursor': encoded.value,
    });
  }

  Future<HostResponse> _search(HostRequest request) async {
    final principal = request.principal!;
    final params = request.query;
    if (params.keys.any((key) => !_searchParams.contains(key))) {
      return _invalidSearch('bad parameter');
    }
    final query = params['q'];
    if (query == null || query.trim().isEmpty || query.length > 200) {
      return _invalidSearch('bad query');
    }
    final limit = int.tryParse(params['limit'] ?? '50');
    if (limit == null || limit < 1 || limit > 100) {
      return _invalidSearch('bad limit');
    }
    final type = params['type'] ?? 'message';
    if (!_searchTypes.contains(type)) {
      return _invalidSearch('bad type');
    }
    final cursor = params['cursor'];
    final pagedRaw = params['paged'];
    if (pagedRaw != null && pagedRaw != '1') {
      return _invalidSearch('bad paged');
    }
    if (cursor != null &&
        (cursor.isEmpty || cursor.length > SearchCursorCodec.maxCursorLength)) {
      return _invalidSearch('bad cursor');
    }
    final paged = pagedRaw == '1' || cursor != null;
    // 新域（conversation/link/moment）只有分页形态：非分页请求按旧宿主
    // 口径拒绝（旧宿主同样返回 400），客户端据此提示「旧宿主不支持该搜索域」。
    if (!paged &&
        (type == 'conversation' || type == 'link' || type == 'moment')) {
      return _invalidSearch('bad paged');
    }

    // 全部域通用时间筛选：ISO-8601，UTC，含端点。
    DateTime? from;
    DateTime? to;
    final fromRaw = params['from'];
    final toRaw = params['to'];
    if (fromRaw != null) {
      final parsed = DateTime.tryParse(fromRaw);
      if (parsed == null) return _invalidSearch('bad from');
      from = parsed.toUtc();
    }
    if (toRaw != null) {
      final parsed = DateTime.tryParse(toRaw);
      if (parsed == null) return _invalidSearch('bad to');
      to = parsed.toUtc();
    }

    const common = {'q', 'limit', 'type', 'paged', 'cursor', 'from', 'to'};
    final Set<String> allowed;
    switch (type) {
      case 'file':
        allowed = {...common, 'conversationId', 'senderId', 'kind'};
      case 'conversation':
        allowed = {...common, 'kind'};
      case 'link':
        allowed = {...common, 'conversationId', 'senderId'};
      case 'favorite':
        allowed = {...common, 'kind', 'tag'};
      case 'moment':
        allowed = {...common, 'authorId'};
      default:
        allowed = {...common, 'conversationId', 'senderId', 'kind'};
    }
    if (params.keys.any((key) => !allowed.contains(key))) {
      return _invalidSearch('bad filter');
    }

    String? conversationId;
    final conversationIdRaw = params['conversationId'];
    if (conversationIdRaw != null) {
      try {
        validateId(conversationIdRaw, kind: 'conversation');
      } on FormatException {
        return _invalidSearch('bad conversationId');
      }
      conversationId = conversationIdRaw;
    }
    String? senderId;
    final senderIdRaw = params['senderId'];
    if (senderIdRaw != null) {
      try {
        validateId(senderIdRaw, kind: 'account');
      } on FormatException {
        return _invalidSearch('bad senderId');
      }
      senderId = senderIdRaw;
    }
    String? authorId;
    final authorIdRaw = params['authorId'];
    if (authorIdRaw != null) {
      try {
        validateId(authorIdRaw, kind: 'account');
      } on FormatException {
        return _invalidSearch('bad authorId');
      }
      authorId = authorIdRaw;
    }

    final fromIso = from?.toIso8601String();
    final toIso = to?.toIso8601String();

    if (type == 'message') {
      final search = _searchService;
      if (search == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'search unavailable'),
        );
      }
      MessageKind? kind;
      final kindRaw = params['kind'];
      if (kindRaw != null) {
        kind = MessageKind.tryParse(kindRaw);
        if (kind == null) return _invalidSearch('bad kind');
      }
      final members = _members;
      final result = await search.searchPage(
        accountId: principal.accountId,
        query: query,
        canRead: members.canRead,
        firstVisibleSeq: _searchFirstVisible,
        conversationId: conversationId,
        senderId: senderId,
        kind: kind,
        from: from,
        to: to,
        limit: limit,
        cursor: cursor,
      );
      if (result.isErr) return HostResponse.failure(result.failureOrNull!);
      final page = result.value;
      // C-2：闪照消息与撤回占位不进入搜索（服务层已排除，这里防御性复核）。
      final hits = [
        for (final hit in (page['hits']! as List).cast<Map<String, Object?>>())
          if (hit['kind'] != MessageKind.flash.wire &&
              (hit['body'] is! Map ||
                  (hit['body']! as Map)['recalled'] != true))
            hit,
      ];
      if (!paged) return HostResponse.ok({'hits': hits});
      final nextCursor = page['nextCursor'];
      return HostResponse.ok({
        'hits': hits,
        'hasMore': page['hasMore'] == true,
        if (nextCursor is String) 'nextCursor': nextCursor,
      });
    }

    if (type == 'file') {
      final attachments = _attachments;
      if (attachments == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'attachments unavailable'),
        );
      }
      String? kindFilter;
      final kindRaw = params['kind'];
      if (kindRaw != null) {
        if (!_fileKinds.contains(kindRaw)) return _invalidSearch('bad kind');
        kindFilter = kindRaw;
      }
      if (!paged) {
        // 旧宿主形状：`{type, hits}`，命中沿用旧字段（id/…），只查本人附件
        // 的提取正文；新域筛选与 9 键 FileHit 只在分页请求下启用。
        final references = _references;
        final Set<String>? visibleFiles = references == null
            ? null
            : await references.visibleAttachmentIds(
                principal.accountId,
                ownerAccountId: principal.accountId,
                purpose: 'search',
              );
        final result = await attachments.searchOwn(
          ownerAccountId: principal.accountId,
          query: query,
          limit: limit,
          visibleAttachmentIds: visibleFiles,
        );
        return HostResponse.fromResult(
          result,
          (items) => {'type': 'file', 'hits': items},
        );
      }
      final filters = <String, Object?>{
        'conversationId': conversationId,
        'senderId': senderId,
        'kind': kindFilter,
        'from': fromIso,
        'to': toIso,
      };
      final decoded = await _decodeDomainCursor(
        cursor: cursor,
        accountId: principal.accountId,
        type: 'file',
        query: query,
        filters: filters,
      );
      if (decoded.isErr) return HostResponse.failure(decoded.failureOrNull!);
      final result = await attachments.searchPage(
        viewerAccountId: principal.accountId,
        query: query,
        limit: limit,
        conversationId: conversationId,
        senderId: senderId,
        kind: kindFilter,
        from: from,
        to: to,
        after: decoded.value,
      );
      final page = await _domainPage(
        type: 'file',
        accountId: principal.accountId,
        query: query,
        filters: filters,
        result: result,
      );
      return HostResponse.fromResult(page);
    }

    if (type == 'favorite') {
      final favorites = _favorites;
      if (favorites == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'favorites unavailable'),
        );
      }
      String? kindFilter;
      final kindRaw = params['kind'];
      if (kindRaw != null) {
        if (!_favoriteKinds.contains(kindRaw)) {
          return _invalidSearch('bad kind');
        }
        kindFilter = kindRaw;
      }
      String? tagFilter;
      final tagRaw = params['tag'];
      if (tagRaw != null) {
        final trimmed = tagRaw.trim();
        if (trimmed.isEmpty || trimmed.length > 50) {
          return _invalidSearch('bad tag');
        }
        tagFilter = trimmed;
      }
      if (!paged) {
        // 旧宿主形状：`{type, hits}`，命中沿用旧收藏渲染字段（无 mode）。
        final result = await favorites.search(
          ownerAccountId: principal.accountId,
          query: query,
          limit: limit,
          firstVisibleSeq: _favoriteVisibility,
        );
        return HostResponse.fromResult(
          result,
          (items) => {'type': 'favorite', 'hits': items},
        );
      }
      final filters = <String, Object?>{
        'kind': kindFilter,
        'tag': tagFilter,
        'from': fromIso,
        'to': toIso,
      };
      final decoded = await _decodeDomainCursor(
        cursor: cursor,
        accountId: principal.accountId,
        type: 'favorite',
        query: query,
        filters: filters,
      );
      if (decoded.isErr) return HostResponse.failure(decoded.failureOrNull!);
      final result = await favorites.searchPage(
        ownerAccountId: principal.accountId,
        query: query,
        limit: limit,
        kind: kindFilter,
        tag: tagFilter,
        from: from,
        to: to,
        after: decoded.value,
        firstVisibleSeq: _favoriteVisibility,
      );
      final page = await _domainPage(
        type: 'favorite',
        accountId: principal.accountId,
        query: query,
        filters: filters,
        result: result,
      );
      return HostResponse.fromResult(page);
    }

    if (type == 'conversation') {
      final database = _database;
      final ownerAiDirectReadable = _ownerAiDirectReadable;
      if (database == null || ownerAiDirectReadable == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'search unavailable'),
        );
      }
      String? kindFilter;
      final kindRaw = params['kind'];
      if (kindRaw != null) {
        if (kindRaw != 'group' && kindRaw != 'direct') {
          return _invalidSearch('bad kind');
        }
        kindFilter = kindRaw;
      }
      final filters = <String, Object?>{
        'kind': kindFilter,
        'from': fromIso,
        'to': toIso,
      };
      final decoded = await _decodeDomainCursor(
        cursor: cursor,
        accountId: principal.accountId,
        type: 'conversation',
        query: query,
        filters: filters,
      );
      if (decoded.isErr) return HostResponse.failure(decoded.failureOrNull!);
      final service =
          _conversationSearch ??= ConversationSearchService(
            database: database,
            ownerAiDirectReadable: ownerAiDirectReadable,
          );
      final result = await service.searchPage(
        accountId: principal.accountId,
        query: query,
        limit: limit,
        kind: kindFilter,
        from: from,
        to: to,
        after: decoded.value,
      );
      final page = await _domainPage(
        type: 'conversation',
        accountId: principal.accountId,
        query: query,
        filters: filters,
        result: result,
      );
      return HostResponse.fromResult(page);
    }

    if (type == 'link') {
      final database = _database;
      if (database == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'search unavailable'),
        );
      }
      final filters = <String, Object?>{
        'conversationId': conversationId,
        'senderId': senderId,
        'from': fromIso,
        'to': toIso,
      };
      final decoded = await _decodeDomainCursor(
        cursor: cursor,
        accountId: principal.accountId,
        type: 'link',
        query: query,
        filters: filters,
      );
      if (decoded.isErr) return HostResponse.failure(decoded.failureOrNull!);
      final service = _linkSearch ??= LinkSearchService(
        store: _store,
        database: database,
      );
      final result = await service.searchPage(
        accountId: principal.accountId,
        query: query,
        canRead: _members.canRead,
        firstVisibleSeq: _searchFirstVisible,
        limit: limit,
        conversationId: conversationId,
        senderId: senderId,
        from: from,
        to: to,
        after: decoded.value,
      );
      final page = await _domainPage(
        type: 'link',
        accountId: principal.accountId,
        query: query,
        filters: filters,
        result: result,
      );
      return HostResponse.fromResult(page);
    }

    // type == 'moment'
    final momentSearch = _momentSearch;
    if (momentSearch == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'search unavailable'),
      );
    }
    final filters = <String, Object?>{
      'authorId': authorId,
      'from': fromIso,
      'to': toIso,
    };
    final decoded = await _decodeDomainCursor(
      cursor: cursor,
      accountId: principal.accountId,
      type: 'moment',
      query: query,
      filters: filters,
    );
    if (decoded.isErr) return HostResponse.failure(decoded.failureOrNull!);
    final result = await momentSearch(
      viewerAccountId: principal.accountId,
      query: query,
      limit: limit,
      authorId: authorId,
      from: from,
      to: to,
      after: decoded.value,
    );
    final page = await _domainPage(
      type: 'moment',
      accountId: principal.accountId,
      query: query,
      filters: filters,
      result: result,
    );
    return HostResponse.fromResult(page);
  }

  Future<HostResponse> _react(HostRequest request) async {
    final reactions = _reactions;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (reactions == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'reactions unavailable'),
      );
    }
    // C-2：闪照消息不可被表情回应。
    if (await _isFlashMessage(conversationId, messageId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>> || body.value['emoji'] is! String) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final result = await reactions.toggle(
      conversationId: conversationId,
      messageId: messageId,
      accountId: principal.accountId,
      emoji: body.value['emoji']! as String,
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _reactionsList(HostRequest request) async {
    final reactions = _reactions;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (reactions == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'reactions unavailable'),
      );
    }
    // C-2：闪照消息不返回任何互动面。
    if (await _isFlashMessage(conversationId, messageId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final result = await reactions.list(
      conversationId: conversationId,
      messageId: messageId,
      accountId: principal.accountId,
    );
    return HostResponse.fromResult(
      result,
      (items) => {
        'reactions': [
          for (final item in items)
            {'accountId': item['accountId'], 'emoji': item['emoji']},
        ],
      },
    );
  }

  Future<HostResponse> _schedule(HostRequest request) async {
    final scheduled = _scheduled;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    try {
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (scheduled == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'scheduled messages unavailable'),
      );
    }
    if (!await _members.canPost(principal.accountId, conversationId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final kind = json['kind'] is String
        ? MessageKind.tryParse(json['kind']! as String)
        : null;
    final content = json['body'];
    final deliverAt = json['deliverAt'] is String
        ? DateTime.tryParse(json['deliverAt']! as String)
        : null;
    if (kind == null || content is! Map || deliverAt == null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    // 闪照的登记只发生在 _send 的 append 之后；定时投递没有该步骤，拒绝。
    if (kind == MessageKind.flash) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'flash cannot be scheduled'),
      );
    }
    final scheduledBody = content.cast<String, Object?>();
    if (_claimsGeneratedProvenance(scheduledBody)) {
      return HostResponse.failure(
        const Failure(FailureCode.forbidden, 'generated provenance reserved'),
      );
    }
    final attachments = _attachments;
    final result = await scheduled.schedule(
      conversationId: conversationId,
      senderId: principal.accountId,
      kind: kind,
      body: scheduledBody,
      deliverAt: deliverAt,
      attachmentCheck: attachments == null
          ? null
          : (
              tx, {
              required ownerAccountId,
              required attachmentId,
              required conversationId,
            }) => attachments.assertSendableInTransaction(
              tx,
              ownerAccountId: ownerAccountId,
              attachmentId: attachmentId,
              conversationId: conversationId,
            ),
    );
    return HostResponse.fromResult(result);
  }

  Future<HostResponse> _listScheduled(HostRequest request) async {
    final scheduled = _scheduled;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    try {
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (scheduled == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'scheduled messages unavailable'),
      );
    }
    const allowed = {'scheduledId', 'status', 'limit', 'cursor', 'timeZoneId'};
    if (request.query.keys.any((key) => !allowed.contains(key))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final scheduledId = request.query['scheduledId'];
    final timeZoneId = request.query['timeZoneId'];
    // R3/T3: optional display-only IANA zone suggestion; unknown ids are
    // rejected explicitly rather than guessed.
    if (timeZoneId != null &&
        (timeZoneId.length > 64 || !IanaTimeZone.isKnown(timeZoneId))) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad timeZoneId'),
      );
    }
    if (scheduledId != null &&
        request.query.keys.any(
          (key) => key != 'scheduledId' && key != 'timeZoneId',
        )) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final status = request.query['status'];
    final cursor = request.query['cursor'];
    if (cursor != null && status == null) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad cursor'),
      );
    }
    final limitRaw = request.query['limit'];
    final limit = limitRaw == null ? 50 : int.tryParse(limitRaw);
    if (limit == null || limit < 1 || limit > 100) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad limit'),
      );
    }
    if (scheduledId != null) {
      try {
        validateId(scheduledId, kind: 'scheduledMessage');
      } on FormatException {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'bad id'),
        );
      }
    }
    return HostResponse.fromResult(
      await scheduled.readOwn(
        conversationId: conversationId,
        senderId: principal.accountId,
        scheduledId: scheduledId,
        status: status,
        limit: limit,
        cursor: cursor,
        timeZoneId: timeZoneId,
      ),
    );
  }

  Future<HostResponse> _cancelScheduled(HostRequest request) async {
    final scheduled = _scheduled;
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final scheduledId = request.pathParams['scheduledId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(scheduledId, kind: 'scheduledMessage');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (scheduled == null) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'scheduled messages unavailable'),
      );
    }
    final result = await scheduled.cancel(
      conversationId: conversationId,
      scheduledId: scheduledId,
      senderId: principal.accountId,
    );
    return HostResponse.fromResult(result, (_) => {'cancelled': true});
  }

  Future<HostResponse> _send(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    try {
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (!await _members.canPost(principal.accountId, conversationId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }

    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>>) {
      return HostResponse.failure(body.failure);
    }
    final json = body.value;
    final clientMsgId = json['clientMsgId'];
    final kindRaw = json['kind'];
    final content = json['body'];
    final kind = kindRaw is String ? MessageKind.tryParse(kindRaw) : null;
    if (clientMsgId is! String || kind == null || content is! Map) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    if (_claimsGeneratedProvenance(content)) {
      return HostResponse.failure(
        const Failure(FailureCode.forbidden, 'generated provenance reserved'),
      );
    }

    if (content.containsKey('mentionAccountIds')) {
      final mentions = content['mentionAccountIds'];
      var valid =
          kind == MessageKind.text && mentions is List && mentions.length <= 1;
      if (valid) {
        for (final mention in mentions) {
          try {
            if (mention is! String) {
              valid = false;
              break;
            }
            AccountId.parse(mention);
          } on FormatException {
            valid = false;
            break;
          }
        }
      }
      if (!valid) {
        return HostResponse.failure(
          const Failure(
            FailureCode.invalidArgument,
            'Invalid mention metadata',
          ),
        );
      }
    }

    // 闪照：body 只允许 {attachmentId}，且附件必须是发送者本人上传到本会话的
    // 光栅图片（≤8 MiB）。mention 已在上面按 kind==text 拒绝；这里的精确键集
    // 再拒绝任何其它字段（包括 flash + mention 的组合）。
    final flash = _flash;
    if (kind == MessageKind.flash) {
      if (flash == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'flash photos unavailable'),
        );
      }
      final flashCheck = await flash.validateSend(
        senderId: principal.accountId,
        conversationId: conversationId,
        body: content.cast<String, Object?>(),
      );
      if (flashCheck.isErr) {
        return HostResponse.failure(flashCheck.failureOrNull!);
      }
    }

    // A message may reference an attachment (image/file/audio/…). The reference
    // is accepted only for the sender's own attachment uploaded to this same
    // conversation; membership for posting was already checked above.
    final attachmentRef = content['attachmentId'];
    if (attachmentRef != null) {
      if (attachmentRef is! String) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'bad attachmentId'),
        );
      }
      final attachments = _attachments;
      if (attachments == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'attachments unavailable'),
        );
      }
      final check = await attachments.assertSendable(
        ownerAccountId: principal.accountId,
        attachmentId: attachmentRef,
        conversationId: conversationId,
      );
      if (check.isErr) {
        return HostResponse.failure(check.failureOrNull!);
      }
    }

    // R3 M1：分发意图与消息在同一事务内提交（SQLite 存储经 followUps 钩子在
    // append 事务内登记目的地），因此不再需要“先写 pending 意图、提交后再
    // 提升”的两步握手。旧的 accepted_message_jobs pending 恢复保留给升级前
    // 遗留行。HTTP ACK 仍不等待观察者；自定义追加接缝不在 SQLite 事务内时，
    // 提交后按同一目的地键幂等补登记（已登记则无操作）。
    final dispatch = _dispatch;

    final result = await (_appendIncoming ?? _store.append)(
      conversationId: conversationId,
      senderId: principal.accountId,
      clientMsgId: clientMsgId,
      kind: kind,
      body: content.cast<String, Object?>(),
    );
    // 闪照 append 成功后登记一次性查看行；登记失败则撤回刚写入的消息并返回
    // 内部错误，绝不留下无法打开/无法焚毁的死引用。重复发送（幂等命中）不再
    // 登记，首次写入已经登记过。
    if (kind == MessageKind.flash && result.isOk && !result.value.duplicate) {
      final messageId = result.value.message.messageId;
      Result<void> registered;
      try {
        registered = await flash!.register(
          messageId: messageId,
          conversationId: conversationId,
          senderId: principal.accountId,
          attachmentId: content['attachmentId']! as String,
        );
      } catch (_) {
        registered = err(FailureCode.internal, 'flash registration failed');
      }
      if (registered.isErr) {
        try {
          await _store.recall(
            conversationId: conversationId,
            messageId: messageId,
            senderId: principal.accountId,
          );
        } catch (_) {
          // 撤回尽力而为；同步对未登记的闪照行同样失败关闭。
        }
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'flash registration failed'),
        );
      }
      final audit = _services.maybeGet<AuditLog>();
      if (audit != null) {
        try {
          await audit.record(
            AuditEntry(
              at: clock.now(),
              actorId: principal.accountId,
              action: 'message.flash.send',
              targetKind: 'message',
              targetId: messageId,
              meta: {'conversationId': conversationId},
            ),
          );
        } catch (_) {}
      }
    }
    // 延迟 P0：盲索引和 accepted-message fanout（AI 回复、S1、记忆、便签）
    // 由宿主内持久队列在 HTTP ACK 之后执行；消息已经提交，派发失败不回滚、
    // 也不延长发送响应。实时事件仍按普通发送既有语义在 ACK 前同步尽力推送，
    // 丢事件由差集同步补拉。未装配队列的自定义模块列表保留原有同步语义。
    if (result.isOk) {
      if (!result.value.duplicate) {
        _publishAccepted(result.value.message);
        if (dispatch != null) {
          await dispatch.enqueueAfterCommit(
            result.value.message,
            origin: MessageOrigin.human,
          );
        }
      }
      if (dispatch == null) {
        await _dispatchAcceptedInline(result.value, kind: kind);
      }
    }
    return HostResponse.fromResult(
      result,
      (r) => {'duplicate': r.duplicate, 'message': r.message.toPayload()},
    );
  }

  /// Legacy synchronous post-commit path used only when no durable dispatcher
  /// is composed (custom module lists and older tests).
  Future<void> _dispatchAcceptedInline(
    AppendResult result, {
    required MessageKind kind,
  }) async {
    final message = result.message;
    final blind = _blind;
    if (blind != null && kind != MessageKind.flash) {
      try {
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: message.conversationId,
          body: message.body,
        );
      } catch (_) {
        // Search indexing must not fail an accepted send.
      }
    }
    if (!result.duplicate) {
      try {
        await _services.maybeGet<AcceptedMessageObserver>()?.onAccepted(message);
      } catch (_) {
        // Input is already committed. Optional observers cannot undo it.
      }
    }
  }

  /// Post-edit/recall side effects. With the durable dispatcher composed, the
  /// SQLite store has already registered the revision's index and revision-event
  /// jobs inside the mutation transaction; the after-commit call is a no-op for
  /// that store and a idempotent fallback for custom stores. Without a
  /// dispatcher the legacy synchronous publish/index is kept.
  Future<void> _afterRevision(
    StoredMessage message, {
    required String operation,
  }) async {
    final dispatch = _dispatch;
    if (dispatch != null) {
      await dispatch.enqueueRevisionAfterCommit(message, operation: operation);
      return;
    }
    _publishRevision(message);
    final blind = _blind;
    if (blind == null) return;
    try {
      if (operation == MessageOperation.recall) {
        await blind.removeMessage(message.messageId);
      } else {
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: message.conversationId,
          body: message.body,
        );
      }
    } catch (_) {}
  }

  static const _generatedProvenanceFields = {
    'generationId',
    'generated',
    'generatedLabel',
  };

  bool _claimsGeneratedProvenance(Map<Object?, Object?> body) =>
      body.keys.any(_generatedProvenanceFields.contains);

  /// Trusted composition-only generated-image append. The caller must have
  /// already authorized delivery and created the AI-owned conversation copy;
  /// persistence rechecks the owner grant in its final transaction. Normal HTTP
  /// sends cannot reach this method or claim these reserved fields.
  Future<Result<Map<String, Object?>>> appendGeneratedImage({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
    required String generationId,
    required String attachmentId,
  }) async {
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(senderId, kind: 'account');
      validateId(generationId, kind: 'generation');
      validateId(attachmentId, kind: 'attachment');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid generated delivery');
    }
    final body = <String, Object?>{
      'attachmentId': attachmentId,
      'generationId': generationId,
      'generated': true,
      'generatedLabel': '生成',
    };
    final dispatch = _dispatch;
    final result = await (_appendIncoming ?? _store.append)(
      conversationId: conversationId,
      senderId: senderId,
      clientMsgId: clientMsgId,
      kind: MessageKind.image,
      body: body,
    );
    if (result.isErr) return Err(result.failureOrNull!);
    if (!result.value.duplicate) {
      _publishAccepted(result.value.message);
      if (dispatch != null) {
        // Trusted generated-image delivery keeps the existing full observer
        // fanout and index lane; only the fixpoint of registration changes.
        await dispatch.enqueueAfterCommit(result.value.message);
      }
    }
    if (dispatch == null) {
      await _dispatchAcceptedInline(result.value, kind: MessageKind.image);
    }
    return Ok({
      'duplicate': result.value.duplicate,
      'message': result.value.message.toPayload(),
    });
  }

  Future<HostResponse> _edit(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    if (!await _members.canPost(principal.accountId, conversationId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    // C-2：闪照消息不可编辑（正文只允许发送时的那一个附件引用）。
    if (await _isFlashMessage(conversationId, messageId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>> ||
        body.value.length != 1 ||
        body.value['body'] is! Map) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad body'),
      );
    }
    final newBody = (body.value['body']! as Map).cast<String, Object?>();
    if (_claimsGeneratedProvenance(newBody)) {
      return HostResponse.failure(
        const Failure(FailureCode.forbidden, 'generated provenance reserved'),
      );
    }
    // An edit must not introduce a reference to an attachment the editor could
    // not have sent. Reuse the same send-time check as _send; a body without an
    // attachmentId (including one that removes a reference) keeps old behavior.
    final attachmentRef = newBody['attachmentId'];
    if (attachmentRef != null) {
      if (attachmentRef is! String) {
        return HostResponse.failure(
          const Failure(FailureCode.invalidArgument, 'bad attachmentId'),
        );
      }
      final attachments = _attachments;
      if (attachments == null) {
        return HostResponse.failure(
          const Failure(FailureCode.internal, 'attachments unavailable'),
        );
      }
      final check = await attachments.assertSendable(
        ownerAccountId: principal.accountId,
        attachmentId: attachmentRef,
        conversationId: conversationId,
      );
      if (check.isErr) {
        return HostResponse.failure(
          const Failure(FailureCode.notFound, 'not visible'),
        );
      }
    }
    final result = await _store.edit(
      conversationId: conversationId,
      messageId: messageId,
      senderId: principal.accountId,
      body: newBody,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    final edited = result.value;
    await _afterRevision(edited.message, operation: MessageOperation.edit);
    final audit = _services.maybeGet<AuditLog>();
    if (audit != null) {
      try {
        await audit.record(
          AuditEntry(
            at: clock.now(),
            actorId: principal.accountId,
            action: 'message.edit',
            targetKind: 'message',
            targetId: messageId,
            meta: {'editId': edited.editId},
          ),
        );
      } catch (_) {}
    }
    return HostResponse.ok(edited.message.toPayload());
  }

  Future<HostResponse> _editHistory(HostRequest request) async {
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    final result = await _store.editHistory(
      conversationId: conversationId,
      messageId: messageId,
    );
    return HostResponse.fromResult(
      result,
      (versions) => {
        'edits': [
          for (final v in versions)
            {
              'editId': v.editId,
              'editorId': v.editorId,
              'body': v.body,
              'editedAt': v.editedAt.toIso8601String(),
            },
        ],
      },
    );
  }

  /// R3/A3: recall one message for the unified single-reference revoke route.
  /// Keeps the same membership, sender, 24-hour window, dispatch and audit rules
  /// as the HTTP recall route; the store transaction updates the message row
  /// and its content reference atomically and checks [expectedRefRevision].
  Future<Result<RecallResult>> recallMessage({
    required String accountId,
    required String conversationId,
    required String messageId,
    int? expectedRefRevision,
  }) async {
    if (!await _members.canPost(accountId, conversationId)) {
      return err(FailureCode.notFound, 'not visible');
    }
    final result = await _store.recall(
      conversationId: conversationId,
      messageId: messageId,
      senderId: accountId,
      expectedRefRevision: expectedRefRevision,
    );
    if (result.isErr) return result;
    await _afterRevision(result.value.message, operation: MessageOperation.recall);
    final audit = _services.maybeGet<AuditLog>();
    if (audit != null) {
      // The tombstone commit already happened inside the store transaction.
      // Audit is a separate insert sharing the same database; if it fails the
      // recall stays applied, so treat audit failure as non-fatal rather than
      // returning 500 for a mutation that already took effect.
      try {
        await audit.record(
          AuditEntry(
            at: clock.now(),
            actorId: accountId,
            action: 'message.recall',
            targetKind: 'message',
            targetId: messageId,
            meta: {'conversationId': conversationId},
          ),
        );
      } catch (_) {}
    }
    return result;
  }

  Future<HostResponse> _recall(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    final messageId = request.pathParams['messageId']!;
    try {
      validateId(conversationId, kind: 'conversation');
      validateId(messageId, kind: 'message');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad id'),
      );
    }
    final result = await recallMessage(
      accountId: principal.accountId,
      conversationId: conversationId,
      messageId: messageId,
    );
    if (result.isErr) return HostResponse.failure(result.failureOrNull!);
    return HostResponse.ok({'recalled': true});
  }

  Future<HostResponse> _ack(HostRequest request) async {
    final authenticate = _authenticate;
    final principal = request.principal;
    if (authenticate == null || principal == null) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final current = await authenticate(request);
    if (current == null ||
        current.accountId != principal.accountId ||
        current.deviceId != principal.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Invalid credentials'),
      );
    }
    final conversationId = request.pathParams['conversationId']!;
    try {
      validateId(conversationId, kind: 'conversation');
    } on FormatException {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad conversation id'),
      );
    }
    final body = request.jsonObject();
    if (body is Err<Map<String, Object?>> ||
        body.value.length != 1 ||
        body.value['seq'] is! int ||
        (body.value['seq'] as int) < 0) {
      return HostResponse.failure(
        const Failure(
          FailureCode.invalidArgument,
          'seq must be a nonnegative integer',
        ),
      );
    }
    final history = _services.maybeGet<HistoryMembershipCheck>();
    if (history == null ||
        await history.firstVisibleSeq(current.accountId, conversationId) ==
            null) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final previousRead = await _store.accountReadSeq(
      conversationId: conversationId,
      accountId: current.accountId,
    );
    final seq = await _store.ack(
      conversationId: conversationId,
      deviceId: current.deviceId,
      seq: body.value['seq'] as int,
      accountId: current.accountId,
    );
    final accountReadSeq = await _store.accountReadSeq(
      conversationId: conversationId,
      accountId: current.accountId,
    );
    // 保留设备 ACK 响应形状；账号合并上界的变化经事件与后续差集下发。
    if (accountReadSeq > previousRead) {
      _publishRead(conversationId, current.accountId, accountReadSeq);
    }
    return HostResponse.ok({'acknowledgedSeq': seq});
  }

  Future<HostResponse> _sync(HostRequest request) async {
    final principal = request.principal!;
    final conversationId = request.pathParams['conversationId']!;
    if (!await _members.canRead(principal.accountId, conversationId)) {
      return HostResponse.failure(
        const Failure(FailureCode.notFound, 'not visible'),
      );
    }
    final afterSeq = int.tryParse(request.query['afterSeq'] ?? '0');
    final limit = int.tryParse(request.query['limit'] ?? '200');
    final rawRevision = request.query['afterRevision'];
    final afterRevision = rawRevision == null
        ? null
        : int.tryParse(rawRevision);
    // P2-01：新客户端显式请求账号合并已读上界；旧客户端不传时响应保持原样。
    final rawReadState = request.query['readState'];
    if (rawReadState != null && rawReadState != '1') {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    final includeReadState = rawReadState == '1';
    if (afterSeq == null ||
        limit == null ||
        (rawRevision != null && afterRevision == null)) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    if (afterSeq < 0 ||
        limit <= 0 ||
        limit > 1000 ||
        (afterRevision != null && afterRevision < 0)) {
      return HostResponse.failure(
        const Failure(FailureCode.invalidArgument, 'bad query'),
      );
    }
    var visibleAfter = afterSeq;
    int? firstVisibleSeq;
    final history = _services.maybeGet<HistoryMembershipCheck>();
    if (history != null) {
      final first = await history.firstVisibleSeq(
        principal.accountId,
        conversationId,
      );
      if (first == null) {
        return HostResponse.failure(
          const Failure(FailureCode.notFound, 'not visible'),
        );
      }
      if (first - 1 > visibleAfter) visibleAfter = first - 1;
      if (first > 1) firstVisibleSeq = first;
    }
    // 闪照按查看者过滤：已焚毁（5 秒到期/显式 consume）或 7 天过期的消息不再
    // 返回给该查看者；未焚毁的闪照行保留（发送者「已发送」占位）。
    //
    // 严格客户端要求可见消息序号连续；闪照过滤会产生真实序号空洞，因此响应
    // 附带可选 `nextAfterSeq`（已扫描到的存储序号），让客户端跳过隐藏行而不
    // 伪造墓碑或清除既有历史。一个窗口整页隐藏时继续向后翻页。
    final flash = _flash;
    final visible = <StoredMessage>[];
    final hiddenFlashSeqs = <int>{};
    var hasMore = false;
    var pages = 0;
    var filteredFlash = false;
    var scannedAfter = visibleAfter;
    final scanStart = visibleAfter;
    while (true) {
      final page = await _store.since(
        conversationId: conversationId,
        afterSeq: visibleAfter,
        limit: limit,
      );
      if (page.isErr) return HostResponse.fromResult(page);
      final stored = page.value;
      hasMore = stored.hasMore;
      if (stored.messages.isNotEmpty) scannedAfter = stored.messages.last.seq;
      if (flash == null || stored.messages.isEmpty) {
        visible.addAll(stored.messages);
        break;
      }
      final pageVisible = await flash.filterVisible(
        conversationId: conversationId,
        viewerId: principal.accountId,
        messages: stored.messages,
      );
      if (pageVisible.length != stored.messages.length) {
        filteredFlash = true;
        final shown = {for (final message in pageVisible) message.messageId};
        for (final message in stored.messages) {
          if (!shown.contains(message.messageId)) {
            hiddenFlashSeqs.add(message.seq);
          }
        }
      }
      visible.addAll(pageVisible);
      if (pageVisible.isNotEmpty) break;
      // 整页都隐藏了：按本页最后一条已检查消息推进游标，继续向后翻。
      visibleAfter = stored.messages.last.seq;
      pages++;
      if (!stored.hasMore || pages >= _maxFlashSyncPages) {
        // 存储耗尽即结束；单次请求达到扫描翻页上限而存储仍有数据时，如实标明
        // 还有更多并附上本页扫描上界，客户端提交该上界后可继续向后翻页，
        // 而不是谎报没有更多，让后面的可见行干等下一次刷新。
        hasMore = stored.hasMore;
        break;
      }
    }
    // P1-01：账号离开保留群会真实删除离开者的消息但保留 seq，留下序号空洞。
    // 只有存在删除记录的空洞才是合法删除；其余一律按存储损坏显式失败，
    // 绝不把损坏当成分页空洞静默跳过。导出共用同一判定。
    final present = <int>{
      for (final message in visible) message.seq,
      ...hiddenFlashSeqs,
    };
    final unexplained = await unexplainedSeqGaps(
      conversationId: conversationId,
      fromSeq: scanStart + 1,
      toSeq: scannedAfter,
      presentSeqs: present,
      deletions: _deletions,
    );
    if (!unexplained.isEmpty) {
      return HostResponse.failure(
        const Failure(FailureCode.internal, 'message sequence gap'),
      );
    }
    // 扫描到存储末尾（hasMore=false）时，已分配序号头之后可能只剩被删除的
    // 尾空洞：它们不产生可见行，但仍属于缺口。已记录删除的尾空洞维持原语义
    // （随下一次扫描或导出处理），**没有删除记录**的尾空洞同样按损坏显式
    // 失败，否则差集会在末尾损坏时静默返回 200，而导出却报错。
    if (!hasMore) {
      final head = await _store.headSeq(conversationId);
      if (head > scannedAfter) {
        final tail = await unexplainedSeqGaps(
          conversationId: conversationId,
          fromSeq: scannedAfter + 1,
          toSeq: head,
          presentSeqs: const <int>{},
          deletions: _deletions,
        );
        if (!tail.isEmpty) {
          return HostResponse.failure(
            const Failure(FailureCode.internal, 'message sequence gap'),
          );
        }
      }
    }
    List<int> deletedSeqs = const <int>[];
    final deletions = _deletions;
    if (deletions != null && scannedAfter > scanStart) {
      final recorded = await deletions.deletedSeqs(
        conversationId,
        fromSeq: scanStart + 1,
        toSeq: scannedAfter,
      );
      deletedSeqs = [
        for (final seq in recorded)
          if (!present.contains(seq)) seq,
      ]..sort();
    }
    final revisions = <Map<String, Object?>>[];
    if (afterRevision != null) {
      final changed = await _store.changesSince(
        conversationId: conversationId,
        afterRevision: afterRevision,
        limit: 1000,
        // 历史下界之外的消息对当前成员不可见（AC-01）：修订同样不能绕过。
        // 下界过滤必须进入分页查询本身，避免不可见修订占满配额把可见修订
        // 永久挡在 1000 条之外。
        minSeq: firstVisibleSeq ?? 1,
      );
      if (changed.isErr) return HostResponse.fromResult(changed);
      for (final message in changed.value.messages) {
        if (firstVisibleSeq != null && message.seq < firstVisibleSeq) continue;
        revisions.add(message.toPayload());
      }
    }
    int? accountReadSeq;
    if (includeReadState) {
      accountReadSeq = await _store.accountReadSeq(
        conversationId: conversationId,
        accountId: principal.accountId,
      );
    }
    return HostResponse.ok({
      'messages': [for (final m in visible) m.toPayload()],
      'hasMore': hasMore,
      'firstVisibleSeq': ?firstVisibleSeq,
      // P2-01：账号+会话合并已读上界；仅在客户端传 readState=1 时出现。
      'accountReadSeq': ?accountReadSeq,
      // A filtered flash leaves a real sequence gap. Expose the highest scanned
      // stored sequence so the client can advance without inventing a tombstone
      // or treating the visible rows as a contiguous membership-floor reset.
      'nextAfterSeq': ?(filteredFlash ? scannedAfter : null),
      // 账号离开后的合法删除空洞：客户端只跳过这些已证明删除的序号。
      'deletedSeqs': ?(deletedSeqs.isEmpty ? null : deletedSeqs),
      // P1-03：编辑/撤回原地保留 seq，按会话修订号增量下发当前状态。
      'revisions': ?(revisions.isEmpty ? null : revisions),
    });
  }
}
