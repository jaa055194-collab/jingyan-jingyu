/// 闪照（FR-20 / 决策 C-6）：消息级一次性查看，权威状态在宿主。
///
/// 每个查看者独立的状态机：
/// * 未打开：`flash_photo_views` 无行，差集同步返回该消息（客户端只显示占位）。
/// * 已打开：记录 `opened_at` 并下发一次有界图片字节；`opened_at + 5s` 之前
///   同步仍返回该消息。
/// * 焚毁：5 秒窗口到期或显式 [FlashPhotoService.consume]；此后该查看者的差集
///   同步不再返回这条消息。`messages` 行与 `flash_photos` 行保留（发送者的
///   「已发送」占位，seq 稳定）。
/// * 过期：`expires_at = created_at + 7d` 视为全员焚毁；惰性清理删除附件文件。
///
/// C-2：图片字节只在显式 [FlashPhotoService.open] 时下发；本服务不返回文件
/// 路径、不写搜索索引，也不把图片内容放进响应元数据或审计（审计只由路由层
/// 记录 id）。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'attachments.dart';
import 'message_store.dart';

/// 一次成功打开的有界图片内容。
class FlashOpen {
  const FlashOpen({
    required this.mime,
    required this.size,
    required this.sha256,
    required this.bytes,
  });

  final String mime;
  final int size;
  final String sha256;
  final List<int> bytes;

  /// 对外的有界信封；5 秒展示窗口由客户端倒计时。
  Map<String, Object?> toJson() => {
    'mime': mime,
    'size': size,
    'sha256': sha256,
    'dataBase64': base64Encode(bytes),
    'expiresInMs': FlashPhotoService.viewWindow.inMilliseconds,
  };
}

/// 闪照领域服务。
class FlashPhotoService {
  FlashPhotoService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required AttachmentService attachments,
    String Function()? newId,
  }) : _database = database,
       _clock = clock,
       _attachments = attachments;

  final Database _database;
  final Clock _clock;
  final AttachmentService _attachments;

  /// 打开后客户端展示/服务端自动焚毁的窗口。
  static const Duration viewWindow = Duration(seconds: 5);

  /// 闪照的绝对有效期（发送后 7 天）。
  static const Duration lifetime = Duration(days: 7);

  /// 单个闪照图片的字节上限（与消息图片预览一致）。
  static const int maxImageBytes = 8 * 1024 * 1024;

  /// 允许作为闪照下发的光栅图片 MIME（与附件预览白名单一致）。
  static const Set<String> imageMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  static Result<T> _notFound<T>() =>
      err(FailureCode.notFound, 'flash photo not found');

  static bool _validId(String id) {
    try {
      validateId(id);
      return true;
    } on FormatException {
      return false;
    }
  }

  static bool _expired(Map<String, Object?> photo, DateTime now) {
    final raw = photo['expires_at'];
    if (raw is! String) return true;
    final expiresAt = DateTime.tryParse(raw);
    // 损坏的过期时刻按过期处理（失败关闭，绝不延长可见期）。
    return expiresAt == null || !expiresAt.toUtc().isAfter(now);
  }

  static bool _burned(Map<String, Object?> view, DateTime now) {
    if (view['consumed_at'] != null) return true;
    final raw = view['opened_at'];
    if (raw is! String) return false;
    final openedAt = DateTime.tryParse(raw);
    return openedAt == null ||
        !openedAt.toUtc().add(viewWindow).isAfter(now);
  }

  /// 发送前校验：body 只允许 `{attachmentId}`，且附件是发送者本人、图片
  /// 类型、白名单 MIME、≤8 MiB 且绑定到同一会话。任何其它形状都拒绝。
  Future<Result<void>> validateSend({
    required String senderId,
    required String conversationId,
    required Map<String, Object?> body,
  }) async {
    if (!_validId(senderId) || !_validId(conversationId)) {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    if (body.length != 1 || body['attachmentId'] is! String) {
      return err(
        FailureCode.invalidArgument,
        'flash body must be exactly {attachmentId}',
      );
    }
    final attachmentId = body['attachmentId']! as String;
    if (!_validId(attachmentId)) {
      return err(FailureCode.invalidArgument, 'bad attachmentId');
    }
    final rows = await _database.query(
      'SELECT owner_account_id, conversation_id, kind, mime, size '
      'FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (rows.isEmpty) return _notFound();
    final row = rows.single;
    if (row['owner_account_id'] != senderId) return _notFound();
    final mime = row['mime'];
    final size = row['size'];
    if (row['conversation_id'] != conversationId ||
        row['kind'] != 'image' ||
        mime is! String ||
        !imageMimeTypes.contains(mime) ||
        size is! int ||
        size < 0 ||
        size > maxImageBytes) {
      return err(FailureCode.invalidArgument, 'attachment is not a flash image');
    }
    return const Ok(null);
  }

  /// 消息 append 成功后登记（幂等：同一 `messageId` 重复登记返回 Ok）。
  Future<Result<void>> register({
    required String messageId,
    required String conversationId,
    required String senderId,
    required String attachmentId,
  }) async {
    if (!_validId(messageId) ||
        !_validId(conversationId) ||
        !_validId(senderId) ||
        !_validId(attachmentId)) {
      return err(FailureCode.invalidArgument, 'invalid id');
    }
    final existing = await _database.query(
      'SELECT 1 FROM flash_photos WHERE message_id = ?',
      [messageId],
    );
    if (existing.isNotEmpty) return const Ok(null);
    final now = _clock.now().toUtc();
    await _database.execute(
      'INSERT OR IGNORE INTO flash_photos('
      'message_id, conversation_id, sender_id, attachment_id, created_at, '
      'expires_at) VALUES (?, ?, ?, ?, ?, ?)',
      [
        messageId,
        conversationId,
        senderId,
        attachmentId,
        now.toIso8601String(),
        now.add(lifetime).toIso8601String(),
      ],
    );
    return const Ok(null);
  }

  /// 差集同步过滤：该查看者已焚毁/已过期的闪照消息不返回；发送者自己的行
  /// 在焚毁前保留（客户端显示「已发送」占位）。无法确认登记行的闪照消息按
  /// 不可见处理（失败关闭）。
  Future<List<StoredMessage>> filterVisible({
    required String conversationId,
    required String viewerId,
    required List<StoredMessage> messages,
  }) async {
    final flashIds = [
      for (final message in messages)
        if (message.kind == MessageKind.flash) message.messageId,
    ];
    if (flashIds.isEmpty) return messages;
    final placeholders = List.filled(flashIds.length, '?').join(',');
    final rows = await _database.query(
      'SELECT message_id, sender_id, attachment_id, expires_at '
      'FROM flash_photos WHERE conversation_id = ? AND message_id IN '
      '($placeholders)',
      [conversationId, ...flashIds],
    );
    final photos = {for (final row in rows) row['message_id'] as String: row};
    final viewRows = await _database.query(
      'SELECT message_id, opened_at, consumed_at FROM flash_photo_views '
      'WHERE viewer_id = ? AND message_id IN ($placeholders)',
      [viewerId, ...flashIds],
    );
    final views = {
      for (final row in viewRows) row['message_id'] as String: row,
    };
    final now = _clock.now().toUtc();
    final visible = <StoredMessage>[];
    for (final message in messages) {
      if (message.kind != MessageKind.flash) {
        visible.add(message);
        continue;
      }
      final photo = photos[message.messageId];
      // 没有登记行的闪照消息永远无法打开，不能把死引用下发给客户端。
      if (photo == null) continue;
      if (_expired(photo, now)) {
        await _cleanup(photo);
        continue;
      }
      final view = views[message.messageId];
      if (view != null && _burned(view, now)) continue;
      visible.add(message);
    }
    return visible;
  }

  /// 打开：每个查看者只有第一次成功，返回有界图片内容 + 5 秒展示窗口。
  ///
  /// 调用方（路由）负责成员资格与历史边界；本方法只处理闪照自身的
  /// 打开/焚毁状态。重复打开、已焚毁、已过期、附件不可读一律 404。
  Future<Result<FlashOpen>> open({
    required String viewerId,
    required String conversationId,
    required String messageId,
  }) async {
    if (!_validId(viewerId) ||
        !_validId(conversationId) ||
        !_validId(messageId)) {
      return _notFound();
    }
    final rows = await _database.query(
      'SELECT * FROM flash_photos WHERE message_id = ? AND conversation_id = ?',
      [messageId, conversationId],
    );
    if (rows.isEmpty) return _notFound();
    final photo = rows.single;
    final now = _clock.now().toUtc();
    if (_expired(photo, now)) {
      await _cleanup(photo);
      return _notFound();
    }
    final existing = await _database.query(
      'SELECT 1 FROM flash_photo_views WHERE message_id = ? AND viewer_id = ?',
      [messageId, viewerId],
    );
    // 每个查看者只有第一次打开下发字节；展示窗口内的重复请求也不重发。
    if (existing.isNotEmpty) return _notFound();
    final content = await _attachments.readImageContent(
      attachmentId: photo['attachment_id'] as String,
      conversationId: conversationId,
      senderId: photo['sender_id'] as String,
    );
    if (content.isErr) return _notFound();
    // 原子地占用这一次查看：并发打开只有一个成功，另一个拿不到字节。
    final claimed = await _database.transaction((tx) async {
      final claimed = await tx.query(
        'SELECT 1 FROM flash_photo_views WHERE message_id = ? AND viewer_id = ?',
        [messageId, viewerId],
      );
      if (claimed.isNotEmpty) return false;
      await tx.execute(
        'INSERT INTO flash_photo_views('
        'message_id, viewer_id, opened_at, consumed_at) VALUES (?, ?, ?, NULL)',
        [messageId, viewerId, now.toIso8601String()],
      );
      return true;
    });
    if (!claimed) return _notFound();
    final media = content.value;
    return Ok(
      FlashOpen(
        mime: media.mime,
        size: media.size,
        sha256: media.sha256,
        bytes: media.bytes,
      ),
    );
  }

  /// 焚毁：置 `consumed_at`（幂等：重复调用返回 Ok）；未打开过返回 409。
  Future<Result<void>> consume({
    required String viewerId,
    required String conversationId,
    required String messageId,
  }) async {
    if (!_validId(viewerId) ||
        !_validId(conversationId) ||
        !_validId(messageId)) {
      return _notFound();
    }
    final rows = await _database.query(
      'SELECT * FROM flash_photos WHERE message_id = ? AND conversation_id = ?',
      [messageId, conversationId],
    );
    if (rows.isEmpty) return _notFound();
    final photo = rows.single;
    final now = _clock.now().toUtc();
    final views = await _database.query(
      'SELECT opened_at, consumed_at FROM flash_photo_views '
      'WHERE message_id = ? AND viewer_id = ?',
      [messageId, viewerId],
    );
    if (views.isEmpty) {
      return err(FailureCode.conflict, 'flash photo was not opened');
    }
    if (_expired(photo, now)) {
      // 已全员过期：该查看者的状态已经是焚毁，幂等成功。
      await _cleanup(photo);
      return const Ok(null);
    }
    if (views.single['consumed_at'] == null) {
      await _database.execute(
        'UPDATE flash_photo_views SET consumed_at = ? '
        'WHERE message_id = ? AND viewer_id = ? AND consumed_at IS NULL',
        [now.toIso8601String(), messageId, viewerId],
      );
    }
    if (await _allMembersBurned(messageId, conversationId, now)) {
      await _cleanup(photo);
    }
    return const Ok(null);
  }

  /// 当前会话每个成员都已焚毁（或 7 天过期）时，附件不再有任何可读面。
  /// 社交表缺失的部署无法判定「全员」，保守地不清理。
  Future<bool> _allMembersBurned(
    String messageId,
    String conversationId,
    DateTime now,
  ) async {
    final List<Map<String, Object?>> members;
    try {
      members = await _database.query(
        'SELECT account_id FROM social_members WHERE conversation_id = ?',
        [conversationId],
      );
    } catch (_) {
      return false;
    }
    if (members.isEmpty) return false;
    final views = await _database.query(
      'SELECT viewer_id, opened_at, consumed_at FROM flash_photo_views '
      'WHERE message_id = ?',
      [messageId],
    );
    final burned = {
      for (final view in views)
        if (_burned(view, now)) view['viewer_id'] as String,
    };
    return members.every(
      (member) => burned.contains(member['account_id'] as String),
    );
  }

  /// 惰性清理：删除附件行与磁盘文件（消息行与闪照行保留）。失败不影响
  /// 失败关闭语义，下一次同步会重试。
  Future<void> _cleanup(Map<String, Object?> photo) async {
    try {
      await _attachments.deleteAttachment(
        ownerAccountId: photo['sender_id'] as String,
        attachmentId: photo['attachment_id'] as String,
      );
    } catch (_) {
      // 行已保留；孤立 blob 由后续清理负责。
    }
  }
}
