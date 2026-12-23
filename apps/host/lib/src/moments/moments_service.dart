import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import '../references/content_references.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

/// M·朋友圈（FR-26/FR-27）动态域服务。
///
/// 边界（本切片）：
/// * 只有当前活跃人类账号可以发布、点赞与评论；AI 自主发动态与 AI 评论受
///   operator 审批约束，尚未实现，这里 fail-closed 拒绝（403）并记录为缺口。
/// * 可见性完全由服务端判定：`self` 仅作者；`friends` 作者或双向好友；`all`
///   圈内任意活跃账号。任一方向的 `account_blocks` 都会让非作者不可见。
/// * 正文/话题/评论正文使用既有 AES-GCM 列加密，AAD 绑定作者与实体 id；
///   删除动态会级联删除话题/点赞/评论。`moment_seq` 计数器单调递增，删除
///   不回收序号（FR-27）。
/// * 审计只写 action/actor/target id（发布额外写 visibility），永远不含正文。
/// * 失败关闭：任一加密列无法按 AAD 解密时整次读取返回 internal，不返回部分
///   数据；不可见/他人资源统一 notFound，避免探测。
class MomentService {
  MomentService({
    required Database database,
    required ColumnCipher cipher,
    required this.clock,
    required Future<void> Function(Tx tx, AuditEntry entry) writeAudit,
    String Function()? newId,
    ContentReferenceService? references,
  }) : _database = database,
       _cipher = cipher,
       _writeAudit = writeAudit,
       _newId = newId ?? _randomId,
       _references = references;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final Future<void> Function(Tx tx, AuditEntry entry) _writeAudit;
  final String Function() _newId;

  /// R3/A1 reference index. When wired, generated moments index their image
  /// reference in the publish transaction, deletion revokes it, and the feed
  /// drops image fields whose reference is no longer visible to the viewer.
  final ContentReferenceService? _references;

  /// 单条动态正文上限（与客户端一致）。
  static const int maxTextLength = 2000;

  /// 单条评论正文上限。
  static const int maxCommentLength = 500;

  /// 一条动态最多话题数。
  static const int maxTopics = 5;

  /// 单个话题长度上限。
  static const int maxTopicLength = 30;

  /// 信息流一页上限。
  static const int maxLimit = 50;

  /// 话题过滤时最多扫描的可见候选行数（有界，不做全表解密扫描）。
  static const int maxTopicScan = 200;

  static const Set<String> _visibilities = {'self', 'friends', 'all'};

  /// 生成配图必须与附件预览的白名单一致，避免发布后永远无法读取字节。
  static const Set<String> _generatedImageMimeTypes = {
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(
      List.generate(24, (_) => random.nextInt(256)),
    ).replaceAll('=', '');
  }

  Result<T> _invalid<T>() => err(FailureCode.invalidArgument, 'Invalid moment');
  Result<T> _notFound<T>() => err(FailureCode.notFound, 'Not found');
  Result<T> _undecodable<T>() =>
      err(FailureCode.internal, 'Stored moment cannot be decoded');

  bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  String? _cleanTopic(String raw) {
    final topic = raw.trim();
    if (topic.isEmpty || topic.length > maxTopicLength) return null;
    return topic;
  }

  Result<List<String>> _normalizeTopics(List<String> raw) {
    if (raw.length > maxTopics) return _invalid();
    final seen = <String>{};
    final topics = <String>[];
    for (final value in raw) {
      final topic = _cleanTopic(value);
      if (topic == null || !seen.add(topic)) return _invalid();
      topics.add(topic);
    }
    return Ok(List<String>.unmodifiable(topics));
  }

  String _momentAad(String author, String momentId) =>
      'moments:body:$author:$momentId';

  String _topicAad(String momentId, int ordinal) =>
      'moments:topic:$momentId:$ordinal';

  String _commentAad(String author, String commentId) =>
      'moment_comments:body:$author:$commentId';

  /// 活跃账号（人类，或 operator 仍活跃的 AI）。本来就是可见性判定的一部分：
  /// 停用账号与失主 AI 既不能读写，也不能作为作者出现在信息流。
  Future<({String kind, String displayName})?> _activeAccount(
    Tx tx,
    String accountId,
  ) async {
    if (!_validId(accountId)) return null;
    final rows = await tx.query(
      '''
SELECT a.kind, a.display_name FROM account a
WHERE a.id=? AND a.disabled=0 AND (a.kind='human' OR EXISTS (
  SELECT 1 FROM ai_operator o JOIN account h ON h.id=o.operator_id
  WHERE o.ai_id=a.id AND h.kind='human' AND h.disabled=0))
''',
      [accountId],
    );
    if (rows.isEmpty) return null;
    return (
      kind: rows.single['kind'] as String,
      displayName: rows.single['display_name'] as String,
    );
  }

  /// 写操作只允许活跃人类账号；AI 自主互动尚未实现，fail-closed。
  Future<Result<({String kind, String displayName})>> _writer(
    Tx tx,
    String accountId,
  ) async {
    if (!_validId(accountId)) return _invalid();
    final account = await _activeAccount(tx, accountId);
    if (account == null) return _notFound();
    if (account.kind != 'human') {
      return err(
        FailureCode.forbidden,
        'AI autonomous moments are not implemented',
      );
    }
    return Ok(account);
  }

  Future<int> _nextSeq(Tx tx) async {
    // 外部重建的库可能缺少计数器行（见迁移 313）：先在同一事务内按既有
    // 动态的最大 seq 自愈回填，保证发布不再因缺行抛 StateError；行已存在
    // 时该 INSERT 不生效，UPDATE+SELECT 与原行为完全一致。按 MAX(seq)+1
    // 回填维持序号单调，不与 moments.seq 的 UNIQUE 约束冲突。守卫用无 FROM
    // 的标量子查询形式——聚合列 + WHERE 的写法在 WHERE 为假时仍输出一行，
    // 会在健康库上撞主键。发布事务以 BEGIN IMMEDIATE 开始，先查后插跨
    // 进程也是串行的。
    await tx.execute(
      "INSERT INTO moment_seq(id, next_seq) "
      "SELECT 'moment', COALESCE((SELECT MAX(seq) FROM moments), 0) + 1 "
      "WHERE NOT EXISTS (SELECT 1 FROM moment_seq WHERE id = 'moment')",
    );
    await tx.execute(
      "UPDATE moment_seq SET next_seq = next_seq + 1 WHERE id = 'moment'",
    );
    final rows = await tx.query(
      "SELECT next_seq - 1 AS seq FROM moment_seq WHERE id = 'moment'",
    );
    return rows.single['seq'] as int;
  }

  /// 单条动态对该查看者是否可见。作者本人始终可见（仍要求作者活跃）；
  /// 其余可见性按 self/friends/all + 双向拉黑判定。
  Future<Map<String, Object?>?> _visibleMoment(
    Tx tx,
    String viewer,
    String momentId,
  ) async {
    final rows = await tx.query(
      '''
SELECT m.*, author.display_name AS author_name FROM moments m
JOIN account author ON author.id=m.author_account_id AND author.disabled=0
WHERE m.id=?
''',
      [momentId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    final author = row['author_account_id'] as String;
    if (author != viewer) {
      final blocked = (await tx.query(
        '''
SELECT 1 FROM account_blocks WHERE (blocker=? AND target=?) OR (blocker=? AND target=?) LIMIT 1
''',
        [viewer, author, author, viewer],
      )).isNotEmpty;
      if (blocked) return null;
      if (row['visibility'] == 'self') return null;
      if (row['visibility'] == 'friends') {
        final pair = viewer.compareTo(author) < 0
            ? [viewer, author]
            : [author, viewer];
        final friends = (await tx.query(
          'SELECT 1 FROM friendships WHERE account_low=? AND account_high=?',
          pair,
        )).isNotEmpty;
        if (!friends) return null;
      }
    }
    return row;
  }

  Future<Result<List<String>>> _decodeTopics(Tx tx, String momentId) async {
    final rows = await tx.query(
      'SELECT ordinal, topic FROM moment_topics WHERE moment_id=? ORDER BY ordinal',
      [momentId],
    );
    final topics = <String>[];
    for (final row in rows) {
      final ordinal = row['ordinal'] as int;
      final decoded = _cipher.decrypt(
        row['topic'] as String,
        aad: _topicAad(momentId, ordinal),
      );
      if (decoded.isErr) return _undecodable();
      topics.add(decoded.value);
    }
    return Ok(List<String>.unmodifiable(topics));
  }

  /// 读取同一作者、同一 `clientMomentId` 的既有动态（离线队列重放时的幂等
  /// 命中）。不存在返回 `Ok(null)`；既有行无法解密时 fail-closed 返回 internal。
  ///
  /// 必须在事务内调用。宿主的事务以 `BEGIN IMMEDIATE` 开始，先查后插在同一
  /// 数据库文件上即使跨进程也是串行的；`moments_client_id` 唯一索引是额外防线。
  Future<Result<Map<String, Object?>?>> _existingByClientMomentId(
    Tx tx,
    String authorAccountId,
    String clientMomentId,
  ) async {
    final rows = await tx.query(
      '''
SELECT m.*, author.display_name AS author_name FROM moments m
JOIN account author ON author.id=m.author_account_id
WHERE m.author_account_id=? AND m.client_moment_id=?
''',
      [authorAccountId, clientMomentId],
    );
    if (rows.isEmpty) return const Ok(null);
    final row = rows.single;
    final momentId = row['id'] as String;
    final topics = await _decodeTopics(tx, momentId);
    if (topics.isErr) return Err(topics.failureOrNull!);
    final text = _cipher.decrypt(
      row['body'] as String,
      aad: _momentAad(authorAccountId, momentId),
    );
    if (text.isErr) return _undecodable();
    final counts = await _counts(tx, momentId, authorAccountId);
    return Ok(
      _momentJson(
        id: momentId,
        authorId: authorAccountId,
        authorName: row['author_name'] as String,
        visibility: row['visibility'] as String,
        text: text.value,
        topics: topics.value,
        seq: row['seq'] as int,
        createdAtMs: row['created_at'] as int,
        likeCount: counts.likes,
        commentCount: counts.comments,
        likedByMe: counts.likedByMe,
        attachmentId: row['attachment_id'] as String?,
        generated: row['generated'] == 1,
        generatedLabel: row['generated_label'] as String?,
      ),
    );
  }

  Future<({int likes, int comments, bool likedByMe})> _counts(
    Tx tx,
    String momentId,
    String viewer,
  ) async {
    final likes =
        (await tx.query(
              'SELECT COUNT(*) AS n FROM moment_likes WHERE moment_id=?',
              [momentId],
            )).single['n']
            as int;
    final comments =
        (await tx.query(
              '''
SELECT COUNT(*) AS n FROM moment_comments c
JOIN account author ON author.id=c.author_account_id AND author.disabled=0
WHERE c.moment_id=?
''',
              [momentId],
            )).single['n']
            as int;
    final liked = (await tx.query(
      'SELECT 1 FROM moment_likes WHERE moment_id=? AND account_id=? LIMIT 1',
      [momentId, viewer],
    )).isNotEmpty;
    return (likes: likes, comments: comments, likedByMe: liked);
  }

  Map<String, Object?> _momentJson({
    required String id,
    required String authorId,
    required String authorName,
    required String visibility,
    required String text,
    required List<String> topics,
    required int seq,
    required int createdAtMs,
    required int likeCount,
    required int commentCount,
    required bool likedByMe,
    String? attachmentId,
    bool generated = false,
    String? generatedLabel,
  }) => {
    'id': id,
    'authorId': authorId,
    'authorName': authorName,
    'visibility': visibility,
    'text': text,
    'topics': topics,
    'seq': seq,
    'createdAt': DateTime.fromMillisecondsSinceEpoch(
      createdAtMs,
      isUtc: true,
    ).toIso8601String(),
    'likeCount': likeCount,
    'commentCount': commentCount,
    'likedByMe': likedByMe,
    'attachmentId': attachmentId,
    'generated': generated,
    'generatedLabel': generatedLabel,
  };

  Map<String, Object?> _commentJson({
    required String id,
    required String momentId,
    required String authorId,
    required String authorName,
    required String text,
    required int createdAtMs,
  }) => {
    'id': id,
    'momentId': momentId,
    'authorId': authorId,
    'authorName': authorName,
    'text': text,
    'createdAt': DateTime.fromMillisecondsSinceEpoch(
      createdAtMs,
      isUtc: true,
    ).toIso8601String(),
  };

  Future<void> _audit(
    Tx tx, {
    required String action,
    required String actor,
    required String targetKind,
    required String targetId,
    required DateTime at,
    Map<String, Object?> meta = const {},
  }) => _writeAudit(
    tx,
    AuditEntry(
      at: at,
      actorId: actor,
      action: action,
      targetKind: targetKind,
      targetId: targetId,
      meta: meta,
    ),
  );

  /// 发布一条动态。作者必须是活跃人类账号；话题去空白后最多 5×30。
  ///
  /// 可选 [clientMomentId] 是客户端离线队列的幂等键（1–64 位
  /// `[A-Za-z0-9_-]`，同一作者内唯一）。重复提交同一 key 直接返回既有动态，
  /// 不新增行、不消耗 `moment_seq`、不重复写审计；缺失时保持旧行为。
  Future<Result<Map<String, Object?>>> publish({
    required String authorAccountId,
    required String text,
    required String visibility,
    List<String> topics = const [],
    String? clientMomentId,
  }) async {
    if (!_validId(authorAccountId) ||
        !_visibilities.contains(visibility) ||
        text.trim().isEmpty ||
        text.length > maxTextLength ||
        (clientMomentId != null && !_validId(clientMomentId))) {
      return _invalid();
    }
    final normalized = _normalizeTopics(topics);
    if (normalized.isErr) return Err(normalized.failureOrNull!);
    final cleanTopics = normalized.value;
    final clientId = clientMomentId;
    return _database.transaction((tx) async {
      final author = await _writer(tx, authorAccountId);
      if (author.isErr) return Err(author.failureOrNull!);
      if (clientId != null) {
        final existing = await _existingByClientMomentId(
          tx,
          authorAccountId,
          clientId,
        );
        if (existing.isErr) return Err(existing.failureOrNull!);
        if (existing.value != null) return Ok(existing.value!);
      }
      final String id;
      try {
        id = validateId(_newId(), kind: 'moment');
      } on FormatException {
        return err(FailureCode.internal, 'Invalid generated moment id');
      }
      final now = clock.now().toUtc();
      final seq = await _nextSeq(tx);
      try {
        await tx.execute(
          '''
INSERT INTO moments(id, author_account_id, visibility, body, seq, created_at, client_moment_id)
VALUES (?, ?, ?, ?, ?, ?, ?)
''',
          [
            id,
            authorAccountId,
            visibility,
            _cipher.encrypt(text, aad: _momentAad(authorAccountId, id)),
            seq,
            now.millisecondsSinceEpoch,
            clientId,
          ],
        );
      } on Exception {
        // 唯一索引兜底：同一 key 的并发请求如果在查重之后才落地，SQLite 的
        // 约束失败只中止当前语句，事务仍可回查既有行并原样返回（不 500）。
        if (clientId != null) {
          final raced = await _existingByClientMomentId(
            tx,
            authorAccountId,
            clientId,
          );
          if (raced.isOk && raced.value != null) return Ok(raced.value!);
        }
        rethrow;
      }
      for (var ordinal = 0; ordinal < cleanTopics.length; ordinal++) {
        await tx.execute(
          'INSERT INTO moment_topics(moment_id, ordinal, topic) VALUES (?, ?, ?)',
          [
            id,
            ordinal,
            _cipher.encrypt(cleanTopics[ordinal], aad: _topicAad(id, ordinal)),
          ],
        );
      }
      await _audit(
        tx,
        action: 'moment.publish',
        actor: authorAccountId,
        targetKind: 'moment',
        targetId: id,
        at: now,
        meta: {'visibility': visibility},
      );
      return Ok(
        _momentJson(
          id: id,
          authorId: authorAccountId,
          authorName: author.value.displayName,
          visibility: visibility,
          text: text,
          topics: cleanTopics,
          seq: seq,
          createdAtMs: now.millisecondsSinceEpoch,
          likeCount: 0,
          commentCount: 0,
          likedByMe: false,
        ),
      );
    });
  }

  /// 审批收件箱通过后由组合层调用：AI 发布一条带生成配图的动态。
  ///
  /// 这是受信任的 Tx 内入口，不从 HTTP 接收 aiAccountId 或 attachmentId。
  /// 必须满足：AI 活跃且 operator 是活跃 owner；附件确实属于该 AI、
  /// kind=image 且是允许预览的光栅 MIME。文本/话题沿用普通发布校验；
  /// 失败返回 notFound/invalid，不泄漏附件路径或生图提示词。
  Future<Result<Map<String, Object?>>> publishGeneratedInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String text,
    required String visibility,
    List<String> topics = const [],
    required String attachmentId,
    required String generationId,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validId(attachmentId) ||
        !_validId(generationId) ||
        !_visibilities.contains(visibility) ||
        text.trim().isEmpty ||
        text.length > maxTextLength) {
      return _invalid();
    }
    final normalized = _normalizeTopics(topics);
    if (normalized.isErr) return Err(normalized.failureOrNull!);
    final cleanTopics = normalized.value;
    final authors = await tx.query(
      '''
SELECT a.id, a.display_name FROM account a
WHERE a.id=? AND a.kind='ai' AND a.disabled=0 AND EXISTS (
  SELECT 1 FROM ai_operator o JOIN account h ON h.id=o.operator_id
  WHERE o.ai_id=a.id AND o.operator_id=? AND h.kind='human' AND h.disabled=0
)
''',
      [aiAccountId, ownerAccountId],
    );
    if (authors.isEmpty) return _notFound();
    final attachments = await tx.query(
      'SELECT owner_account_id, kind, mime FROM attachments WHERE id=?',
      [attachmentId],
    );
    if (attachments.isEmpty) return _notFound();
    final attachment = attachments.single;
    final mime = attachment['mime'];
    if (attachment['owner_account_id'] != aiAccountId ||
        attachment['kind'] != 'image' ||
        mime is! String ||
        !_generatedImageMimeTypes.contains(mime)) {
      return _notFound();
    }
    final String id;
    try {
      id = validateId(_newId(), kind: 'moment');
    } on FormatException {
      return err(FailureCode.internal, 'Invalid generated moment id');
    }
    final now = clock.now().toUtc();
    final seq = await _nextSeq(tx);
    await tx.execute(
      '''
INSERT INTO moments(
  id, author_account_id, visibility, body, seq, created_at, client_moment_id,
  attachment_id, generation_id, generated, generated_label
) VALUES (?, ?, ?, ?, ?, ?, NULL, ?, ?, 1, ?)
''',
      [
        id,
        aiAccountId,
        visibility,
        _cipher.encrypt(text, aad: _momentAad(aiAccountId, id)),
        seq,
        now.millisecondsSinceEpoch,
        attachmentId,
        generationId,
        '生成',
      ],
    );
    await _references?.putRefInTransaction(
      tx,
      sourceKind: ContentRefKind.moment,
      sourceId: id,
      slot: 'content',
      attachmentId: attachmentId,
      scopeId: aiAccountId,
      sourceSeq: seq,
      createdAt: DateTime.fromMillisecondsSinceEpoch(
        now.millisecondsSinceEpoch,
        isUtc: true,
      ),
    );
    for (var ordinal = 0; ordinal < cleanTopics.length; ordinal++) {
      await tx.execute(
        'INSERT INTO moment_topics(moment_id, ordinal, topic) VALUES (?, ?, ?)',
        [
          id,
          ordinal,
          _cipher.encrypt(cleanTopics[ordinal], aad: _topicAad(id, ordinal)),
        ],
      );
    }
    await _audit(
      tx,
      action: 'moment.publishGenerated',
      actor: aiAccountId,
      targetKind: 'moment',
      targetId: id,
      at: now,
      meta: {'visibility': visibility, 'generationId': generationId},
    );
    return Ok(
      _momentJson(
        id: id,
        authorId: aiAccountId,
        authorName: authors.single['display_name'] as String,
        visibility: visibility,
        text: text,
        topics: cleanTopics,
        seq: seq,
        createdAtMs: now.millisecondsSinceEpoch,
        likeCount: 0,
        commentCount: 0,
        likedByMe: false,
        attachmentId: attachmentId,
        generated: true,
        generatedLabel: '生成',
      ),
    );
  }

  /// Public in-transaction visibility check reused by the R3/A1 reference
  /// resolver so moment references follow exactly the same audience rules as
  /// the feed, likes and comments.
  Future<Map<String, Object?>?> visibleMomentInTransaction(
    Tx tx,
    String viewerAccountId,
    String momentId,
  ) async {
    if (!_validId(momentId)) return null;
    if (await _activeAccount(tx, viewerAccountId) == null) return null;
    return _visibleMoment(tx, viewerAccountId, momentId);
  }

  /// 查看一条可见动态引用的配图归属。可见性完全复用 [MomentService] 既有
  /// 规则；不可见、不存在或没有配图一律 notFound，不区分原因。
  Future<Result<({String attachmentId, String authorAccountId})>>
  attachmentForViewer({
    required String viewerAccountId,
    required String momentId,
  }) => _database.transaction((tx) async {
    if (await _activeAccount(tx, viewerAccountId) == null) return _notFound();
    if (!_validId(momentId)) return _notFound();
    final moment = await _visibleMoment(tx, viewerAccountId, momentId);
    if (moment == null) return _notFound();
    final attachmentId = moment['attachment_id'];
    if (attachmentId is! String || attachmentId.isEmpty) return _notFound();
    return Ok((
      attachmentId: attachmentId,
      authorAccountId: moment['author_account_id'] as String,
    ));
  });

  /// 删除本人动态；话题/点赞/评论随外键级联删除。序号不回收。
  Future<Result<void>> deleteMoment({
    required String actorAccountId,
    required String momentId,
    int? expectedRefRevision,
  }) => _database.transaction((tx) async {
    final actor = await _writer(tx, actorAccountId);
    if (actor.isErr) return Err(actor.failureOrNull!);
    if (!_validId(momentId)) return _invalid();
    final rows = await tx.query(
      'SELECT author_account_id FROM moments WHERE id=?',
      [momentId],
    );
    if (rows.isEmpty || rows.single['author_account_id'] != actorAccountId) {
      return _notFound();
    }
    if (expectedRefRevision != null) {
      final refs = _references;
      if (refs != null) {
        final guard = await refs.assertRefRevisionInTransaction(
          tx,
          sourceKind: ContentRefKind.moment,
          sourceId: momentId,
          expectedRevision: expectedRefRevision,
        );
        if (guard.isErr) {
          return err<void>(FailureCode.conflict, 'reference revision mismatch');
        }
      }
    }
    await tx.execute('DELETE FROM moments WHERE id=?', [momentId]);
    await _references?.markSourceStateInTransaction(
      tx,
      ContentRefKind.moment,
      momentId,
      ContentRefState.deleted,
    );
    await _audit(
      tx,
      action: 'moment.delete',
      actor: actorAccountId,
      targetKind: 'moment',
      targetId: momentId,
      at: clock.now().toUtc(),
    );
    return const Ok(null);
  });

  /// 可见性 WHERE 片段：feed 与搜索共用同一套规则 —— 作者本人，或
  /// friends/all 且无任一方向拉黑（friends 还需双向好友）。参数顺序：viewer ×5。
  static const String _visibleMomentWhereSql = '''
(
  m.author_account_id=?
  OR (
    m.visibility IN ('friends','all')
    AND NOT EXISTS (
      SELECT 1 FROM account_blocks b
      WHERE (b.blocker=? AND b.target=m.author_account_id)
         OR (b.blocker=m.author_account_id AND b.target=?)
    )
    AND (
      m.visibility='all'
      OR EXISTS (
        SELECT 1 FROM friendships f
        WHERE f.account_low=MIN(?, m.author_account_id)
          AND f.account_high=MAX(?, m.author_account_id)
      )
    )
  )
)''';

  /// 可见信息流：最新优先，`afterSeq` 是向下翻页游标（只返回 seq 更小的更早
  /// 动态），`limit` 1..50，`topic` 精确匹配且最多扫描 [maxTopicScan] 行。
  /// 本片只做拉取，不做实时增量推送（FR-27 的推送为缺口）。
  Future<Result<Map<String, Object?>>> feed({
    required String viewerAccountId,
    int? afterSeq,
    int limit = 20,
    String? topic,
  }) async {
    if (!_validId(viewerAccountId) ||
        limit < 1 ||
        limit > maxLimit ||
        (afterSeq != null && afterSeq < 0)) {
      return _invalid();
    }
    String? needle;
    if (topic != null) {
      needle = _cleanTopic(topic);
      if (needle == null) return _invalid();
    }
    return _database.transaction((tx) async {
      final viewer = await _activeAccount(tx, viewerAccountId);
      if (viewer == null) return _notFound();
      final scanLimit = needle == null ? limit : max(maxTopicScan, limit);
      final rows = await tx.query(
        '''
SELECT m.id, m.author_account_id, m.visibility, m.body, m.seq, m.created_at,
       m.attachment_id, m.generated, m.generated_label,
       author.display_name AS author_name
FROM moments m
JOIN account author ON author.id=m.author_account_id AND author.disabled=0
WHERE $_visibleMomentWhereSql
${afterSeq == null ? '' : 'AND m.seq < ?'}
ORDER BY m.seq DESC
LIMIT ?
''',
        [
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          ?afterSeq,
          scanLimit,
        ],
      );
      final items = <Map<String, Object?>>[];
      final sawScanCap = rows.length >= scanLimit;
      for (final row in rows) {
        if (items.length >= limit) break;
        final momentId = row['id'] as String;
        final topics = await _decodeTopics(tx, momentId);
        if (topics.isErr) return Err(topics.failureOrNull!);
        if (needle != null && !topics.value.contains(needle)) continue;
        final text = _cipher.decrypt(
          row['body'] as String,
          aad: _momentAad(row['author_account_id'] as String, momentId),
        );
        if (text.isErr) return _undecodable();
        final counts = await _counts(tx, momentId, viewerAccountId);
        var attachmentId = row['attachment_id'] as String?;
        final refs = _references;
        if (attachmentId != null && refs != null) {
          // R3/A1: the feed, counts and preview share one decision. A moment
          // whose image reference is no longer visible keeps its text but
          // hides the unavailable image fields.
          final decision = await refs.decideSourceInTransaction(
            tx,
            principal: viewerAccountId,
            sourceKind: ContentRefKind.moment,
            sourceId: momentId,
            slot: 'content',
            purpose: 'list',
          );
          if (!decision.visible) attachmentId = null;
        }
        items.add(
          _momentJson(
            id: momentId,
            authorId: row['author_account_id'] as String,
            authorName: row['author_name'] as String,
            visibility: row['visibility'] as String,
            text: text.value,
            topics: topics.value,
            seq: row['seq'] as int,
            createdAtMs: row['created_at'] as int,
            likeCount: counts.likes,
            commentCount: counts.comments,
            likedByMe: counts.likedByMe,
            attachmentId: attachmentId,
            generated: attachmentId != null && row['generated'] == 1,
            generatedLabel: attachmentId != null
                ? row['generated_label'] as String?
                : null,
          ),
        );
      }
      return Ok({
        'moments': List<Map<String, Object?>>.unmodifiable(items),
        'hasMore': items.length == limit || (needle != null && sawScanCap),
        'nextAfterSeq': items.isEmpty ? null : items.last['seq'] as int,
      });
    });
  }

  /// 分页搜索当前可见动态（R3/M4 FR-17 动态域）。
  ///
  /// 可见性直接复用信息流的 [_visibleMomentWhereSql]：作者本人、活跃作者、
  /// 任一方向拉黑不可见、self 仅作者、friends 需双向好友、all 圈内可见。
  /// 匹配解密正文 + 话题 + 作者显示名（大小写不敏感子串）；按
  /// `created_at DESC, id DESC` 稳定键集分页，每请求最多扫描
  /// [searchMaxBatches] × [searchBatchSize] 行，未查完时返回稳定位置交调用方
  /// 签名进游标。命中 7 键：momentId, authorId, authorName, text, topics,
  /// createdAt, mode（恒为 scan；动态域不使用盲索引）。
  Future<Result<Map<String, Object?>>> searchPage({
    required String viewerAccountId,
    required String query,
    int limit = 50,
    String? authorId,
    DateTime? from,
    DateTime? to,
    Map<String, Object?>? after,
  }) async {
    if (!_validId(viewerAccountId) ||
        query.trim().isEmpty ||
        query.length > 200 ||
        limit < 1 ||
        limit > 100 ||
        (authorId != null && !_validId(authorId))) {
      return _invalid();
    }
    final fromMs = from?.toUtc().millisecondsSinceEpoch;
    final toMs = to?.toUtc().millisecondsSinceEpoch;
    int? positionCreatedAt;
    String? positionId;
    if (after != null) {
      final c = after['c'];
      final i = after['i'];
      if (c is! int || i is! String || i.isEmpty) return _invalid();
      positionCreatedAt = c;
      positionId = i;
    }
    final needle = query.toLowerCase();
    return _database.transaction((tx) async {
      if (await _activeAccount(tx, viewerAccountId) == null) {
        return _notFound();
      }
      final hits = <Map<String, Object?>>[];
      var budget = searchMaxBatches;
      var exhausted = false;

      Map<String, Object?>? position() =>
          positionCreatedAt == null || positionId == null
              ? null
              : {'c': positionCreatedAt, 'i': positionId};

      Future<bool> hasRowsAfter() async {
        if (positionCreatedAt == null || positionId == null) return false;
        final clauses = <String>[
          _visibleMomentWhereSql,
          '(m.created_at < ? OR (m.created_at = ? AND m.id < ?))',
        ];
        final args = <Object?>[
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          positionCreatedAt,
          positionCreatedAt,
          positionId,
        ];
        if (authorId != null) {
          clauses.add('m.author_account_id = ?');
          args.add(authorId);
        }
        if (fromMs != null) {
          clauses.add('m.created_at >= ?');
          args.add(fromMs);
        }
        if (toMs != null) {
          clauses.add('m.created_at <= ?');
          args.add(toMs);
        }
        final rows = await tx.query(
          'SELECT 1 FROM moments m '
          'JOIN account author ON author.id=m.author_account_id '
          'AND author.disabled=0 '
          'WHERE ${clauses.join(' AND ')} LIMIT 1',
          args,
        );
        return rows.isNotEmpty;
      }

      while (budget > 0) {
        final clauses = <String>[_visibleMomentWhereSql];
        final args = <Object?>[
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
          viewerAccountId,
        ];
        if (authorId != null) {
          clauses.add('m.author_account_id = ?');
          args.add(authorId);
        }
        if (fromMs != null) {
          clauses.add('m.created_at >= ?');
          args.add(fromMs);
        }
        if (toMs != null) {
          clauses.add('m.created_at <= ?');
          args.add(toMs);
        }
        if (positionCreatedAt != null && positionId != null) {
          clauses.add('(m.created_at < ? OR (m.created_at = ? AND m.id < ?))');
          args.addAll([positionCreatedAt, positionCreatedAt, positionId]);
        }
        args.add(searchBatchSize);
        final rows = await tx.query(
          '''
SELECT m.id, m.author_account_id, m.body, m.created_at,
       author.display_name AS author_name
FROM moments m
JOIN account author ON author.id=m.author_account_id AND author.disabled=0
WHERE ${clauses.join(' AND ')}
ORDER BY m.created_at DESC, m.id DESC
LIMIT ?
''',
          args,
        );
        budget--;
        if (rows.isEmpty) {
          exhausted = true;
          break;
        }
        for (final row in rows) {
          final momentId = row['id'] as String;
          final author = row['author_account_id'] as String;
          final authorName = row['author_name'] as String;
          final createdAtMs = row['created_at'] as int;
          positionCreatedAt = createdAtMs;
          positionId = momentId;
          final topics = await _decodeTopics(tx, momentId);
          if (topics.isErr) return Err(topics.failureOrNull!);
          final text = _cipher.decrypt(
            row['body'] as String,
            aad: _momentAad(author, momentId),
          );
          if (text.isErr) return _undecodable();
          final matched =
              text.value.toLowerCase().contains(needle) ||
              authorName.toLowerCase().contains(needle) ||
              topics.value.any(
                (topic) => topic.toLowerCase().contains(needle),
              );
          if (!matched) continue;
          hits.add(<String, Object?>{
            'momentId': momentId,
            'authorId': author,
            'authorName': authorName,
            'text': text.value,
            'topics': topics.value,
            'createdAt': DateTime.fromMillisecondsSinceEpoch(
              createdAtMs,
              isUtc: true,
            ).toIso8601String(),
            'mode': 'scan',
          });
          if (hits.length >= limit) {
            final more = await hasRowsAfter();
            return Ok({
              'hits': hits,
              'hasMore': more,
              'position': more ? position() : null,
            });
          }
        }
        if (rows.length < searchBatchSize) {
          exhausted = true;
          break;
        }
      }
      if (hits.length >= limit) {
        final more = await hasRowsAfter();
        return Ok({
          'hits': hits,
          'hasMore': more,
          'position': more ? position() : null,
        });
      }
      if (!exhausted) {
        final more = await hasRowsAfter();
        return Ok({
          'hits': hits,
          'hasMore': more,
          'position': more ? position() : null,
        });
      }
      return Ok({'hits': hits, 'hasMore': false, 'position': null});
    });
  }

  /// 分页搜索的单批行数与每请求批数预算（与消息搜索 20 页 × 200 同量级）。
  static const int searchBatchSize = 200;
  static const int searchMaxBatches = 20;

  Future<Result<Map<String, Object?>>> like({
    required String actorAccountId,
    required String momentId,
  }) => _database.transaction((tx) async {
    final actor = await _writer(tx, actorAccountId);
    if (actor.isErr) return Err(actor.failureOrNull!);
    final moment = await _visibleMoment(tx, actorAccountId, momentId);
    if (moment == null) return _notFound();
    final now = clock.now().toUtc();
    final inserted = await tx.execute(
      'INSERT OR IGNORE INTO moment_likes(moment_id, account_id, created_at) VALUES (?, ?, ?)',
      [momentId, actorAccountId, now.millisecondsSinceEpoch],
    );
    if (inserted != 0) {
      await _audit(
        tx,
        action: 'moment.like',
        actor: actorAccountId,
        targetKind: 'moment',
        targetId: momentId,
        at: now,
      );
    }
    final counts = await _counts(tx, momentId, actorAccountId);
    return Ok({
      'liked': true,
      'duplicate': inserted == 0,
      'likeCount': counts.likes,
    });
  });

  Future<Result<Map<String, Object?>>> unlike({
    required String actorAccountId,
    required String momentId,
  }) => _database.transaction((tx) async {
    final actor = await _writer(tx, actorAccountId);
    if (actor.isErr) return Err(actor.failureOrNull!);
    final moment = await _visibleMoment(tx, actorAccountId, momentId);
    if (moment == null) return _notFound();
    final removed = await tx.execute(
      'DELETE FROM moment_likes WHERE moment_id=? AND account_id=?',
      [momentId, actorAccountId],
    );
    if (removed != 0) {
      await _audit(
        tx,
        action: 'moment.unlike',
        actor: actorAccountId,
        targetKind: 'moment',
        targetId: momentId,
        at: clock.now().toUtc(),
      );
    }
    final counts = await _counts(tx, momentId, actorAccountId);
    return Ok({
      'liked': false,
      'removed': removed != 0,
      'likeCount': counts.likes,
    });
  });

  Future<Result<Map<String, Object?>>> listComments({
    required String actorAccountId,
    required String momentId,
  }) => _database.transaction((tx) async {
    final viewer = await _activeAccount(tx, actorAccountId);
    if (viewer == null) return _notFound();
    final moment = await _visibleMoment(tx, actorAccountId, momentId);
    if (moment == null) return _notFound();
    final rows = await tx.query(
      '''
SELECT c.id, c.author_account_id, c.body, c.created_at,
       author.display_name AS author_name
FROM moment_comments c
JOIN account author ON author.id=c.author_account_id AND author.disabled=0
WHERE c.moment_id=?
ORDER BY c.created_at, c.id
''',
      [momentId],
    );
    final comments = <Map<String, Object?>>[];
    for (final row in rows) {
      final text = _cipher.decrypt(
        row['body'] as String,
        aad: _commentAad(
          row['author_account_id'] as String,
          row['id'] as String,
        ),
      );
      if (text.isErr) return _undecodable();
      comments.add(
        _commentJson(
          id: row['id'] as String,
          momentId: momentId,
          authorId: row['author_account_id'] as String,
          authorName: row['author_name'] as String,
          text: text.value,
          createdAtMs: row['created_at'] as int,
        ),
      );
    }
    return Ok({
      'comments': List<Map<String, Object?>>.unmodifiable(comments),
      'commentCount': comments.length,
    });
  });

  Future<Result<Map<String, Object?>>> addComment({
    required String actorAccountId,
    required String momentId,
    required String text,
  }) async {
    if (text.trim().isEmpty || text.length > maxCommentLength) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final actor = await _writer(tx, actorAccountId);
      if (actor.isErr) return Err(actor.failureOrNull!);
      if (!_validId(momentId)) return _invalid();
      final moment = await _visibleMoment(tx, actorAccountId, momentId);
      if (moment == null) return _notFound();
      final String id;
      try {
        id = validateId(_newId(), kind: 'comment');
      } on FormatException {
        return err(FailureCode.internal, 'Invalid generated comment id');
      }
      final now = clock.now().toUtc();
      await tx.execute(
        '''
INSERT INTO moment_comments(id, moment_id, author_account_id, body, created_at)
VALUES (?, ?, ?, ?, ?)
''',
        [
          id,
          momentId,
          actorAccountId,
          _cipher.encrypt(text, aad: _commentAad(actorAccountId, id)),
          now.millisecondsSinceEpoch,
        ],
      );
      await _audit(
        tx,
        action: 'moment.comment.add',
        actor: actorAccountId,
        targetKind: 'moment_comment',
        targetId: id,
        at: now,
        meta: {'momentId': momentId},
      );
      final counts = await _counts(tx, momentId, actorAccountId);
      return Ok({
        ..._commentJson(
          id: id,
          momentId: momentId,
          authorId: actorAccountId,
          authorName: actor.value.displayName,
          text: text,
          createdAtMs: now.millisecondsSinceEpoch,
        ),
        'commentCount': counts.comments,
      });
    });
  }

  /// 仅评论作者本人可删；动态作者删除他人评论同样 404（本片不做管理权）。
  Future<Result<void>> deleteComment({
    required String actorAccountId,
    required String momentId,
    required String commentId,
  }) => _database.transaction((tx) async {
    final actor = await _writer(tx, actorAccountId);
    if (actor.isErr) return Err(actor.failureOrNull!);
    if (!_validId(momentId) || !_validId(commentId)) return _invalid();
    final moment = await _visibleMoment(tx, actorAccountId, momentId);
    if (moment == null) return _notFound();
    final rows = await tx.query(
      'SELECT author_account_id FROM moment_comments WHERE id=? AND moment_id=?',
      [commentId, momentId],
    );
    if (rows.isEmpty || rows.single['author_account_id'] != actorAccountId) {
      return _notFound();
    }
    await tx.execute('DELETE FROM moment_comments WHERE id=?', [commentId]);
    await _audit(
      tx,
      action: 'moment.comment.delete',
      actor: actorAccountId,
      targetKind: 'moment_comment',
      targetId: commentId,
      at: clock.now().toUtc(),
      meta: {'momentId': momentId},
    );
    return const Ok(null);
  });
}
