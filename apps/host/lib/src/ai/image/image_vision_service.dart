import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../../storage/image_vision_ports.dart';

/// Safe, content-free states for one image understanding attempt.
enum ImageVisionStatus {
  ok,
  notAuthorized,
  noVisionBinding,
  unsupportedFormat,
  tooLarge,
  readFailed,
  revoked,
  deleted,
  modelFailed,
  rateLimited,

  /// Budget/unknown-usage denial (T4): the image was not processed; nothing
  /// was sent when the ledger refused the reservation.
  budget,
}

/// One in-memory result. The description never leaves this object: it is not
/// written to any table, log, event or cache.
final class ImageVisionOutcome {
  const ImageVisionOutcome({required this.status, this.description});

  final ImageVisionStatus status;
  final String? description;
  final String evidence = ImageVisionService.evidence;

  bool get isOk => status == ImageVisionStatus.ok;
}

/// T4 metering identity for one reply-chain image-vision attempt. Derived from
/// trusted host context (owner/AI/source message), never from message text.
final class ImageVisionUsage {
  const ImageVisionUsage({
    required this.requestId,
    required this.taskId,
    this.origin = 'owner',
    this.budgetLayer = 'b2DeepChat',
    this.allowDegradedLayer = true,
  });

  final String requestId;
  final String taskId;
  final String origin;
  final String budgetLayer;
  final bool allowDegradedLayer;
}

/// Metered describe callback supplied by composition; tests keep using the
/// legacy [ImageDescribePort] only.
typedef ImageDescribeUsageCall =
    Future<Result<String>> Function({
      required String ownerId,
      required String aiProfileId,
      required List<int> bytes,
      required String mime,
      required bool allowRemote,
      required String? remoteRecipient,
      required ImageVisionUsage usage,
    });

/// Host-side image visual understanding (P5 first slice).
///
/// Scope: authorization, accept-time provenance stamp, bounded and verified
/// bytes, recipient gating (local first, remote only with its own grant) and an
/// in-memory description marked as unverified. It never writes long-term
/// memory, never injects into a reply chain and never persists a description.
final class ImageVisionService {
  ImageVisionService({
    required Database database,
    required Clock clock,
    required ImageBytesReader readBytes,
    required ImageRecipientResolver recipient,
    required ImageDescribePort describe,
    ImageDescribeUsageCall? describeWithUsage,
  }) : _database = database,
       _clock = clock,
       _readBytes = readBytes,
       _recipient = recipient,
       _describe = describe,
       _describeWithUsage = describeWithUsage;

  final Database _database;
  final Clock _clock;
  final ImageBytesReader _readBytes;
  final ImageRecipientResolver _recipient;
  final ImageDescribePort _describe;
  final ImageDescribeUsageCall? _describeWithUsage;

  static const int maxBytes = 2 * 1024 * 1024;
  static const Set<String> allowedMimes = {'image/jpeg', 'image/png'};
  static const String evidence = '视觉理解（未经事实核验）';
  static const int maxDescriptionRunes = 1000;
  static const String disclosure =
      '开启后，本会话的图片会在本轮临时交给视觉接收方处理；'
      '远程接收方属于明文外发，需单独授权并可能产生费用；'
      '描述仅本轮使用、不写长期记忆，撤回或撤权后立即失效。';

  static final RegExp _id = RegExp(r'^[A-Za-z0-9_:.@-]{1,160}$');

  Future<Result<Map<String, Object?>>> status({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx.query, owner, aiId);
    if (resolved == null) return err(FailureCode.notFound, 'AI not found');
    final row = await _grant(tx, owner, resolved.profile, resolved.conversation);
    return Ok(_render(resolved.conversation, row));
  });

  Future<Result<Map<String, Object?>>> configure({
    required String owner,
    required String aiId,
    required int expectedRevision,
    required bool enabled,
    required bool allowRemote,
    String? remoteRecipient,
    required bool acknowledgeDisclosure,
  }) async {
    if (expectedRevision < 0) {
      return err(FailureCode.invalidArgument, 'Invalid image vision grant');
    }
    if (enabled && !acknowledgeDisclosure) {
      return err(FailureCode.invalidArgument, 'Disclosure not acknowledged');
    }
    if (allowRemote && (remoteRecipient == null || remoteRecipient.isEmpty)) {
      return err(FailureCode.invalidArgument, 'Remote recipient required');
    }
    // The recipient resolver reads the outer database, which refuses calls made
    // inside a transaction, so snapshot it before opening the write transaction.
    // The CAS below still rejects a grant that changed in between.
    final snapshot = enabled
        ? await _snapshotRecipient(owner: owner, aiId: aiId)
        : null;
    if (enabled && snapshot == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    return _database.transaction((tx) async {
      final resolved = await _resolve(tx.query, owner, aiId);
      if (resolved == null) return err(FailureCode.notFound, 'AI not found');
      final row = await _grant(tx, owner, resolved.profile, resolved.conversation);
      final current = (row?['revision'] as int?) ?? 0;
      if (current != expectedRevision) {
        return err(FailureCode.conflict, 'Image vision grant changed');
      }
      final now = _clock.now().millisecondsSinceEpoch;
      if (!enabled) {
        // 先推进失效代际，再清派生。
        await tx.execute(
          'UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1, '
          'allow_remote=0, remote_recipient=NULL, vision_epoch=0, chat_epoch=0, '
          'updated_at=? WHERE owner_id=? AND ai_profile_id=? AND conversation_id=?',
          [now, owner, resolved.profile, resolved.conversation],
        );
        await tx.execute(
          'DELETE FROM owner_ai_image_sources WHERE owner_id=? AND '
          'ai_profile_id=? AND conversation_id=?',
          [owner, resolved.profile, resolved.conversation],
        );
      } else {
        await tx.execute(
          'INSERT INTO owner_ai_image_grants(owner_id,ai_profile_id,'
          'conversation_id,revision,enabled,allow_remote,remote_recipient,'
          'vision_epoch,chat_epoch,created_at,updated_at) '
          'VALUES(?,?,?,?,1,?,?,?,?,?,?) '
          'ON CONFLICT(owner_id,ai_profile_id,conversation_id) DO UPDATE SET '
          'revision=excluded.revision, enabled=1, allow_remote=excluded.allow_remote,'
          'remote_recipient=excluded.remote_recipient,'
          'vision_epoch=excluded.vision_epoch, chat_epoch=excluded.chat_epoch,'
          'updated_at=excluded.updated_at',
          [
            owner,
            resolved.profile,
            resolved.conversation,
            current + 1,
            allowRemote ? 1 : 0,
            allowRemote ? remoteRecipient : null,
            snapshot!.visionEpoch,
            snapshot.chatEpoch,
            now,
            now,
          ],
        );
      }
      final updated = await _grant(tx, owner, resolved.profile, resolved.conversation);
      return Ok(_render(resolved.conversation, updated));
    });
  }

  /// Reads the recipient snapshot outside any transaction. Returns null when the
  /// AI or its direct grant cannot be resolved.
  Future<ImageRecipient?> _snapshotRecipient({
    required String owner,
    required String aiId,
  }) async {
    final resolved = await _resolve(_database.query, owner, aiId);
    if (resolved == null) return null;
    return _recipient(ownerId: owner, aiProfileId: resolved.profile);
  }

  Future<Result<Map<String, Object?>>> revoke({
    required String owner,
    required String aiId,
    required int expectedRevision,
  }) => configure(
    owner: owner,
    aiId: aiId,
    expectedRevision: expectedRevision,
    enabled: false,
    allowRemote: false,
    acknowledgeDisclosure: true,
  );

  /// Accept-time provenance. Runs inside the message-accept transaction and
  /// never fails the message: an unstamped image is simply not eligible.
  Future<void> stampInTx({
    required Tx tx,
    required String sourceMessageId,
    required String ownerAccountId,
    required String aiProfileId,
    required String aiAccountId,
    required String conversationId,
    required int grantRevision,
    required Map<String, Object?> body,
  }) async {
    final attachmentId = body['attachmentId'];
    if (attachmentId is! String || !_id.hasMatch(attachmentId)) return;
    if (!_id.hasMatch(sourceMessageId) ||
        !_id.hasMatch(ownerAccountId) ||
        !_id.hasMatch(aiProfileId) ||
        !_id.hasMatch(conversationId)) {
      return;
    }
    final grant = await _grant(tx, ownerAccountId, aiProfileId, conversationId);
    // 接受戳绑定的是“图片许可”自己的代际；[grantRevision] 只是文本直连授权
    // 代际（调用上下文），不能替代图片许可的代际。
    if (grant == null || (grant['enabled'] as int) != 1) return;
    final attachment = (await tx.query(
      'SELECT owner_account_id,conversation_id,kind,mime,size,sha256 '
      'FROM attachments WHERE id=?',
      [attachmentId],
    )).singleOrNull;
    if (attachment == null ||
        attachment['owner_account_id'] != ownerAccountId ||
        attachment['conversation_id'] != conversationId ||
        attachment['kind'] != 'image' ||
        !allowedMimes.contains(attachment['mime']) ||
        attachment['sha256'] is! String ||
        (attachment['size'] as int) < 1 ||
        (attachment['size'] as int) > maxBytes) {
      return;
    }
    await tx.execute(
      'INSERT OR IGNORE INTO owner_ai_image_sources(source_message_id,owner_id,'
      'ai_profile_id,ai_account_id,conversation_id,grant_revision,attachment_id,'
      'attachment_sha256,mime,size,vision_epoch,chat_epoch,accepted_at) '
      'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        sourceMessageId,
        ownerAccountId,
        aiProfileId,
        aiAccountId,
        conversationId,
        grant['revision'],
        attachmentId,
        attachment['sha256'],
        attachment['mime'],
        attachment['size'],
        grant['vision_epoch'],
        grant['chat_epoch'],
        _clock.now().millisecondsSinceEpoch,
      ],
    );
  }

  Future<ImageVisionOutcome> describe({
    required String ownerId,
    required String aiProfileId,
    required String conversationId,
    required String sourceMessageId,
  }) async {
    final pre = await _database.transaction(
      (tx) => _precheck(tx, ownerId, aiProfileId, conversationId, sourceMessageId),
    );
    if (pre.status != null) return ImageVisionOutcome(status: pre.status!);

    final current = await _recipient(ownerId: ownerId, aiProfileId: aiProfileId);
    if (current.visionEpoch != pre.visionEpoch ||
        current.chatEpoch != pre.chatEpoch) {
      await _invalidate(ownerId, aiProfileId, conversationId);
      return const ImageVisionOutcome(status: ImageVisionStatus.revoked);
    }

    final read = await _readBytes(
      attachmentId: pre.attachmentId,
      ownerId: ownerId,
      conversationId: conversationId,
    );
    if (read.isErr) {
      return ImageVisionOutcome(
        status: read.failureOrNull!.code == FailureCode.notFound
            ? ImageVisionStatus.deleted
            : ImageVisionStatus.readFailed,
      );
    }
    final bytes = read.value;
    if (bytes.bytes.length > maxBytes || bytes.size > maxBytes) {
      return const ImageVisionOutcome(status: ImageVisionStatus.tooLarge);
    }
    if (!allowedMimes.contains(bytes.mime) || !_magicMatches(bytes)) {
      return const ImageVisionOutcome(status: ImageVisionStatus.unsupportedFormat);
    }
    if (bytes.bytes.length != bytes.size ||
        bytes.sha256 != pre.attachmentSha256 ||
        sha256.convert(bytes.bytes).toString() != pre.attachmentSha256) {
      return const ImageVisionOutcome(status: ImageVisionStatus.readFailed);
    }
    if (!await _stillValid(
      ownerId,
      aiProfileId,
      conversationId,
      sourceMessageId,
      pre.grantRevision,
    )) {
      return const ImageVisionOutcome(status: ImageVisionStatus.revoked);
    }
    if (!current.available) {
      return const ImageVisionOutcome(status: ImageVisionStatus.noVisionBinding);
    }
    // 远程接收方属于明文外发：没有独立授权一律不出站。
    if (current.remote && (!pre.allowRemote || pre.remoteRecipient != current.label)) {
      return const ImageVisionOutcome(status: ImageVisionStatus.notAuthorized);
    }
    // T4: derive the trusted task id from the source image message + AI profile
    // (the same `od_<hash>` shape as the reply claim request id) so the
    // provider attempt is attributed to this message's vision task. One image
    // message is described at most once per reply turn.
    final taskId =
        'od_${sha256.convert(utf8.encode(jsonEncode([sourceMessageId, aiProfileId]))).toString().substring(0, 56)}';
    final usage = ImageVisionUsage(
      requestId: '${taskId}_vision',
      taskId: taskId,
    );
    final allowRemote = current.remote && pre.allowRemote;
    final remoteRecipient = current.remote ? pre.remoteRecipient : null;
    final metered = _describeWithUsage;
    final Result<String> described;
    if (metered == null) {
      described = await _describe(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        bytes: bytes.bytes,
        mime: bytes.mime,
        allowRemote: allowRemote,
        remoteRecipient: remoteRecipient,
      );
    } else {
      described = await metered(
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        bytes: bytes.bytes,
        mime: bytes.mime,
        allowRemote: allowRemote,
        remoteRecipient: remoteRecipient,
        usage: usage,
      );
    }
    if (described.isErr) {
      final failure = described.failureOrNull!;
      final status = failure.code == FailureCode.rateLimited
          ? ImageVisionStatus.rateLimited
          : failure.code == FailureCode.budgetExhausted ||
                failure.details['reason'] == 'boundUnavailable' ||
                failure.details['sourceUsageUnknown'] == true
          ? ImageVisionStatus.budget
          : ImageVisionStatus.modelFailed;
      return ImageVisionOutcome(status: status);
    }
    final summary = described.value.trim();
    if (summary.isEmpty) {
      return const ImageVisionOutcome(status: ImageVisionStatus.modelFailed);
    }
    if (!await _stillValid(
      ownerId,
      aiProfileId,
      conversationId,
      sourceMessageId,
      pre.grantRevision,
    )) {
      return const ImageVisionOutcome(status: ImageVisionStatus.revoked);
    }
    final runes = summary.runes.toList();
    final clipped = runes.length <= maxDescriptionRunes
        ? summary
        : String.fromCharCodes(runes.take(maxDescriptionRunes));
    return ImageVisionOutcome(
      status: ImageVisionStatus.ok,
      description: clipped,
    );
  }

  Future<_Precheck> _precheck(
    Tx tx,
    String ownerId,
    String aiProfileId,
    String conversationId,
    String sourceMessageId,
  ) async {
    final grant = await _grant(tx, ownerId, aiProfileId, conversationId);
    if (grant == null || (grant['enabled'] as int) != 1) {
      return const _Precheck.failure(ImageVisionStatus.notAuthorized);
    }
    final message = (await tx.query(
      'SELECT m.sender_id, m.kind, m.conversation_id, m.recalled_at, '
      '(SELECT COUNT(*) FROM message_edits e WHERE e.message_id=m.message_id) '
      'AS edits FROM messages m WHERE m.message_id=?',
      [sourceMessageId],
    )).singleOrNull;
    if (message == null) {
      return const _Precheck.failure(ImageVisionStatus.deleted);
    }
    if (message['sender_id'] != ownerId ||
        message['kind'] != 'image' ||
        message['conversation_id'] != conversationId) {
      return const _Precheck.failure(ImageVisionStatus.notAuthorized);
    }
    if (message['recalled_at'] != null || (message['edits']! as int) > 0) {
      return const _Precheck.failure(ImageVisionStatus.revoked);
    }
    final stamp = (await tx.query(
      'SELECT * FROM owner_ai_image_sources WHERE source_message_id=?',
      [sourceMessageId],
    )).singleOrNull;
    if (stamp == null ||
        stamp['owner_id'] != ownerId ||
        stamp['ai_profile_id'] != aiProfileId ||
        stamp['conversation_id'] != conversationId ||
        (stamp['grant_revision'] as int) != (grant['revision'] as int)) {
      return const _Precheck.failure(ImageVisionStatus.notAuthorized);
    }
    return _Precheck(
      grantRevision: grant['revision']! as int,
      attachmentId: stamp['attachment_id']! as String,
      attachmentSha256: stamp['attachment_sha256']! as String,
      visionEpoch: stamp['vision_epoch']! as int,
      chatEpoch: stamp['chat_epoch']! as int,
      allowRemote: (grant['allow_remote'] as int) == 1,
      remoteRecipient: grant['remote_recipient'] as String?,
    );
  }

  Future<bool> _stillValid(
    String ownerId,
    String aiProfileId,
    String conversationId,
    String sourceMessageId,
    int grantRevision,
  ) => _database.transaction((tx) async {
    final grant = await _grant(tx, ownerId, aiProfileId, conversationId);
    if (grant == null ||
        (grant['enabled'] as int) != 1 ||
        (grant['revision'] as int) != grantRevision) {
      return false;
    }
    final message = (await tx.query(
      'SELECT m.recalled_at, '
      '(SELECT COUNT(*) FROM message_edits e WHERE e.message_id=m.message_id) '
      'AS edits FROM messages m WHERE m.message_id=?',
      [sourceMessageId],
    )).singleOrNull;
    if (message == null ||
        message['recalled_at'] != null ||
        (message['edits']! as int) > 0) {
      return false;
    }
    final stamp = (await tx.query(
      'SELECT grant_revision FROM owner_ai_image_sources WHERE source_message_id=?',
      [sourceMessageId],
    )).singleOrNull;
    return stamp != null && (stamp['grant_revision'] as int) == grantRevision;
  });

  /// 先推进失效代际，再清派生。
  Future<void> _invalidate(
    String ownerId,
    String aiProfileId,
    String conversationId,
  ) => _database.transaction((tx) async {
    await tx.execute(
      'UPDATE owner_ai_image_grants SET enabled=0, revision=revision+1, '
      'allow_remote=0, remote_recipient=NULL, vision_epoch=0, chat_epoch=0, '
      'updated_at=? WHERE owner_id=? AND ai_profile_id=? AND conversation_id=?',
      [
        _clock.now().millisecondsSinceEpoch,
        ownerId,
        aiProfileId,
        conversationId,
      ],
    );
    await tx.execute(
      'DELETE FROM owner_ai_image_sources WHERE owner_id=? AND ai_profile_id=? '
      'AND conversation_id=?',
      [ownerId, aiProfileId, conversationId],
    );
  });

  Future<({String profile, String conversation})?> _resolve(
    Future<List<Map<String, Object?>>> Function(String, [List<Object?>]) query,
    String owner,
    String aiId,
  ) async {
    if (!_id.hasMatch(owner) || !_id.hasMatch(aiId)) return null;
    final profiles = await query(
      'SELECT id FROM ai_profile WHERE id=? OR account_id=?',
      [aiId, aiId],
    );
    if (profiles.length != 1) return null;
    final profile = profiles.single['id']! as String;
    final operator = await query(
      'SELECT 1 FROM ai_operator o JOIN ai_profile p ON p.account_id=o.ai_id '
      'WHERE p.id=? AND o.operator_id=?',
      [profile, owner],
    );
    if (operator.isEmpty) return null;
    final grants = await query(
      'SELECT conversation_id FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    );
    if (grants.length != 1) return null;
    return (
      profile: profile,
      conversation: grants.single['conversation_id']! as String,
    );
  }

  Future<Map<String, Object?>?> _grant(
    Tx tx,
    String owner,
    String profile,
    String conversation,
  ) async =>
      (await tx.query(
        'SELECT * FROM owner_ai_image_grants WHERE owner_id=? AND '
        'ai_profile_id=? AND conversation_id=?',
        [owner, profile, conversation],
      )).singleOrNull;

  Map<String, Object?> _render(String conversation, Map<String, Object?>? row) => {
    'conversationId': conversation,
    'enabled': row != null && (row['enabled'] as int) == 1,
    'revision': (row?['revision'] as int?) ?? 0,
    'allowRemote': row != null && (row['allow_remote'] as int) == 1,
    'remoteRecipient': row?['remote_recipient'],
    'disclosure': disclosure,
  };

  static bool _magicMatches(ImageAttachmentBytes bytes) {
    final head = bytes.bytes;
    if (head.length < 4) return false;
    if (bytes.mime == 'image/png') {
      return head[0] == 0x89 &&
          head[1] == 0x50 &&
          head[2] == 0x4E &&
          head[3] == 0x47;
    }
    return head[0] == 0xFF && head[1] == 0xD8;
  }
}

final class _Precheck {
  const _Precheck({
    required this.grantRevision,
    required this.attachmentId,
    required this.attachmentSha256,
    required this.visionEpoch,
    required this.chatEpoch,
    required this.allowRemote,
    required this.remoteRecipient,
  }) : status = null;

  const _Precheck.failure(ImageVisionStatus status)
    : status = status,
      grantRevision = 0,
      attachmentId = '',
      attachmentSha256 = '',
      visionEpoch = 0,
      chatEpoch = 0,
      allowRemote = false,
      remoteRecipient = null;

  final ImageVisionStatus? status;
  final int grantRevision;
  final String attachmentId;
  final String attachmentSha256;
  final int visionEpoch;
  final int chatEpoch;
  final bool allowRemote;
  final String? remoteRecipient;
}
