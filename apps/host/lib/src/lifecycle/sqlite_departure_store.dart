/// [DepartureStore] 的 SQLite 持久化实现（审计 A-01 修复）。
///
/// 与旧实现（只删 `departure_ledger` 台账）不同，这里在**单个事务**内执行真实的
/// 逐资源删除/移交计划，并在提交后删除独占附件 blob：
///
/// 1. 设备 token 吊销（device / refresh_token）。
/// 2. 消息及其衍生索引（搜索 token、编辑、表情、置顶、回执、收藏、定时消息、
///    闪照）——离开者发送的消息与将删除的私聊/空群的整段历史。
/// 3. 附件索引、上传会话与独占 blob。
/// 4. 动态（FR-65「其动态匿名化」以删除实现，不保留正文）。
/// 5. 记忆（FR-49：owning/source/about 任一侧命中即删除）与来源链接。
/// 6. 社交：成员关系、私聊、群归属移交/空群删除。
/// 7. FR-65 可持久化域：provider 配置、模型绑定、用量、生活/日程、语音、
///    媒体持有、世界/创作等以账号列或外键引用的行（表驱动）。
/// 8. AI 处置：delete 删除 AI 账号及其数据；transfer 转交唯一管理员；retain
///    转交管理员并停用。没有可接管运营者时显式拒绝。
/// 9. 账号行：可物理删除时删除；仅当 transfer/retain 且被保留的 AI 人格历史
///    等不可变数据阻塞时，才留下匿名化、已停用的墓碑行（无法登录）。
///
/// 任何阻塞都会整体回滚并抛出 [DepartureRefused]；绝不返回部分删除后的回执。
library;

import 'dart:io';
import 'dart:math';

import 'package:sqlite3/sqlite3.dart' show SqliteException;

import '../storage/database.dart';
import '../storage/delete_watermark.dart';
import '../storage/message_seq_deletions.dart';
import 'departure.dart';

/// 举手表决：事务内用于"清点但不提交"的中断信号。
class _SurveyAbort implements Exception {
  const _SurveyAbort();
}

class _PurgeOutcome {
  const _PurgeOutcome({
    required this.counts,
    required this.moments,
    required this.blobPaths,
  });

  final Map<String, int> counts;
  final int moments;
  final List<String> blobPaths;
}

/// 一条"按账号列删除"的任务。
class _SweepTask {
  const _SweepTask(this.table, this.column, this.values);

  final String table;
  final String column;
  final List<Object?> values;
}

class SqliteDepartureStore implements DepartureStore {
  SqliteDepartureStore({
    required Database database,
    this.retentionDays = 30,
    this.mediaDir,
  }) : _database = database;

  final Database _database;
  final int retentionDays;

  /// 636: independent deletion watermarks; written in the same purge transaction.
  late final DeleteWatermarkStore _watermarks = DeleteWatermarkStore(
    database: _database,
  );

  /// 附件根目录（默认装配为 `<dataDir>/media`）；为空时只删索引、不删 blob。
  final String? mediaDir;

  /// 生产域必需表；任一缺失即视为"缺少必要存储"，离开必须显式拒绝。
  static const List<String> requiredTables = <String>[
    'account',
    'ai_operator',
    'ai_profile',
    'device',
    'refresh_token',
    'messages',
    'message_heads',
    'message_search_tokens',
    'message_edits',
    'message_reactions',
    'message_pins',
    'message_acks',
    'favorites',
    'favorite_search_tokens',
    'scheduled_messages',
    'attachments',
    'attachment_uploads',
    'attachment_upload_chunks',
    'flash_photos',
    'flash_photo_views',
    'moments',
    'moment_topics',
    'moment_likes',
    'moment_comments',
    'encrypted_memory',
    'memory_source_messages',
    'social_conversations',
    'social_members',
    'direct_conversations',
    'providers',
    'model_bindings',
    'usage_budget',
    'usage_ledger',
  ];

  /// 以账号 id 为值的列名（跨模块表驱动清理）。`target_id` 等多态列不在内。
  static const Set<String> _accountColumns = <String>{
    'about_account_id',
    'account_high',
    'account_id',
    'account_low',
    'actor_account_id',
    'actor_id',
    'ai_account_id',
    'ai_id',
    'associated_by',
    'author_account_id',
    'blocker',
    'completed_by',
    'created_by',
    'creator_id',
    'decided_by',
    'editor_id',
    'granted_by',
    'host_owner_id',
    'operator_id',
    'owner_account_id',
    'owner_id',
    'owning_operator_id',
    'peer_account_id',
    'proposed_by',
    'sender_account_id',
    'sender_id',
    'source_account_id',
    'speaker_account_id',
    'subject_account_id',
    'transfer_to_account_id',
    'viewer_id',
  };

  static const String _tombstoneName = '已离开的账号';

  @override
  Future<DepartureSurvey> survey(String accountId) async {
    // 与 purge 走同一条删除计划，但在提交前中断并回滚：只读清点，零副作用。
    DepartureSurvey? result;
    try {
      await _database.transaction((tx) async {
        final outcome = await _execute(tx, accountId, AiDisposition.delete);
        result = DepartureSurvey(
          objectCounts: Map<String, int>.unmodifiable(outcome.counts),
          momentsToAnonymize: outcome.moments,
        );
        throw const _SurveyAbort();
      });
    } on _SurveyAbort {
      // 预期中断：整个事务已回滚，数据不变。
    }
    return result!;
  }

  @override
  Future<DepartureSurvey> purge(
    String accountId, {
    required AiDisposition aiDisposition,
  }) async {
    final outcome = await _database.transaction(
      (tx) => _execute(tx, accountId, aiDisposition),
    );
    await _deleteBlobs(outcome.blobPaths);
    return DepartureSurvey(
      objectCounts: Map<String, int>.unmodifiable(outcome.counts),
      momentsToAnonymize: outcome.moments,
    );
  }

  @override
  Future<int> backupRetentionDays() async => retentionDays;

  // --- 事务内实现 ------------------------------------------------------------

  Future<_PurgeOutcome> _execute(
    Tx tx,
    String accountId,
    AiDisposition disposition,
  ) async {
    await _verifySchema(tx);
    final account = await tx.query(
      'SELECT kind, is_admin FROM account WHERE id = ?',
      [accountId],
    );
    if (account.isEmpty) {
      return const _PurgeOutcome(
        counts: <String, int>{},
        moments: 0,
        blobPaths: <String>[],
      );
    }
    if (account.single['kind'] != 'human') {
      throw const DepartureRefused('只有人工账号可以离开');
    }
    final isAdmin = (account.single['is_admin']! as num).toInt() == 1;

    final aiRows = await tx.query(
      'SELECT ai_id FROM ai_operator WHERE operator_id = ? ORDER BY ai_id',
      [accountId],
    );
    final aiIds = <String>[
      for (final row in aiRows) row['ai_id']! as String,
    ];
    final adminRows = await tx.query(
      'SELECT id FROM account WHERE is_admin = 1 AND disabled = 0 AND id <> ?',
      [accountId],
    );
    final adminId = adminRows.isEmpty
        ? null
        : adminRows.single['id']! as String;

    // 唯一管理员离开：没有可接管的运营者，若还有 AI 必须显式拒绝（Q1）。
    if (isAdmin && aiIds.isNotEmpty) {
      throw const DepartureRefused('管理员离开前必须先处置其 AI 账号');
    }
    if (!isAdmin &&
        aiIds.isNotEmpty &&
        disposition != AiDisposition.delete &&
        adminId == null) {
      throw const DepartureRefused('没有可接管的运营者');
    }

    final aiProfileIds = <String>[];
    // 每个 AI 的 profile 列表：ai_profile.account_id 有 UNIQUE，但 AI 也可能
    // 没有 profile；按键取值避免下标错配（审计复核点 1）。
    final aiProfiles = <String, List<String>>{};
    for (final aiId in aiIds) {
      final rows = await tx.query(
        'SELECT id FROM ai_profile WHERE account_id = ?',
        [aiId],
      );
      final profiles = <String>[
        for (final row in rows) row['id']! as String,
      ];
      aiProfiles[aiId] = profiles;
      aiProfileIds.addAll(profiles);
    }

    // 先清点（在删除任何行之前），回执计数必须与真实删除一致。
    final counts = await _counts(tx, accountId, aiIds);
    final moments = await _count(
      tx,
      'moments',
      'author_account_id = ?',
      [accountId],
    );

    // R3/A4-2: 注销只清理独占内容。仍被群文件/群相册/动态等合法来源引用的
    // 共享对象保留（不绕过 A1 引用判断删除他人仍可用的字节）；其余对象的引用
    // 在同一事务标记 deleted，再删除附件行，blob 仍按提交后删除。
    final hasRefs = await _tableExists(tx, 'content_refs');
    final retainedAttachments = <String>{
      if (hasRefs)
        for (final row in await tx.query(
          "SELECT DISTINCT r.attachment_id AS id FROM content_refs r "
          'JOIN attachments a ON a.id = r.attachment_id '
          "WHERE a.owner_account_id = ? AND r.state = 'active' "
          "AND r.source_kind IN ('group_file','group_album','moment')",
          [accountId],
        ))
          row['id']! as String,
    };

    final blobPaths = <String>[
      for (final row in await tx.query(
        'SELECT id, rel_path FROM attachments WHERE owner_account_id = ?',
        [accountId],
      ))
        if (!retainedAttachments.contains(row['id']! as String))
          row['rel_path']! as String,
    ];

    // --- 2) 会话与消息 -------------------------------------------------------
    final directIds = <String>[
      for (final row in await tx.query(
        'SELECT id FROM direct_conversations WHERE account_low = ? OR account_high = ? ORDER BY id',
        [accountId, accountId],
      ))
        row['id']! as String,
    ];
    final ownedGroupIds = <String>[
      for (final row in await tx.query(
        'SELECT id FROM social_conversations WHERE owner_account_id = ? ORDER BY id',
        [accountId],
      ))
        row['id']! as String,
    ];
    final transferredGroups = <String>[];
    final deletedGroups = <String>[];
    for (final groupId in ownedGroupIds) {
      String? target = adminId;
      if (target == null) {
        // 管理员离开：提升最早加入的其余人工成员；没有则删除空群（Q4）。
        final members = await tx.query(
          '''
SELECT m.account_id AS id FROM social_members m
JOIN account a ON a.id = m.account_id
WHERE m.conversation_id = ? AND m.account_id <> ?
  AND a.kind = 'human' AND a.disabled = 0
ORDER BY m.joined_at, m.account_id LIMIT 1
''',
          [groupId, accountId],
        );
        target = members.isEmpty ? null : members.single['id']! as String;
      }
      if (target == null) {
        deletedGroups.add(groupId);
      } else {
        await tx.execute(
          'UPDATE social_conversations SET owner_account_id = ? WHERE id = ?',
          [target, groupId],
        );
        transferredGroups.add(groupId);
      }
    }
    final clearedConversations = <String>[...directIds, ...deletedGroups];

    Future<void> deleteByMessageColumn(
      String table,
      String messageColumn,
    ) async {
      await tx.execute(
        'DELETE FROM $table WHERE $messageColumn IN '
        '(SELECT message_id FROM messages WHERE sender_id = ?'
        '${_orInList('conversation_id', clearedConversations)})',
        [accountId, ...clearedConversations],
      );
    }

    await tx.execute(
      'DELETE FROM message_edits WHERE editor_id = ?'
      '${_orInSubquery('message_id', 'SELECT message_id FROM messages WHERE sender_id = ?')}'
      '${_orInList('conversation_id', clearedConversations)}',
      [accountId, accountId, ...clearedConversations],
    );
    await deleteByMessageColumn('message_reactions', 'message_id');
    await deleteByMessageColumn('message_pins', 'message_id');
    await deleteByMessageColumn('message_search_tokens', 'message_id');
    await tx.execute(
      'DELETE FROM message_reactions WHERE account_id = ?',
      [accountId],
    );
    await tx.execute(
      'DELETE FROM message_pins WHERE account_id = ?',
      [accountId],
    );
    await tx.execute(
      'DELETE FROM message_acks WHERE device_id IN '
      '(SELECT id FROM device WHERE account_id = ?)',
      [accountId],
    );
    await tx.execute(
      'DELETE FROM flash_photo_views WHERE viewer_id = ?'
      '${_orInSubquery('message_id', 'SELECT message_id FROM messages WHERE sender_id = ?')}',
      [accountId, accountId],
    );
    await tx.execute(
      'DELETE FROM flash_photos WHERE sender_id = ?'
      '${_orInSubquery('message_id', 'SELECT message_id FROM messages WHERE sender_id = ?')}'
      '${_orInList('conversation_id', clearedConversations)}',
      [accountId, accountId, ...clearedConversations],
    );
    // P1b: Android direct-connect exchanges now share the canonical history,
    // so departure removes the exchange rows and their canonical links in this
    // same transaction (the canonical messages go below). Both tables are
    // absent in reduced migration sets; skip them then instead of failing.
    for (final table in const [
      'android_private_chat_canonical_links',
      'android_private_chat_exchanges',
    ]) {
      final present = await tx.query(
        "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
        [table],
      );
      if (present.isEmpty) continue;
      await tx.execute(
        'DELETE FROM $table WHERE owner_id = ? OR ai_profile_id IN '
        '(SELECT id FROM ai_profile WHERE account_id = ?)',
        [accountId, accountId],
      );
    }
    // memory_source_messages.source_message_id is a NON-cascading FK to
    // messages(message_id): every edge that references a row about to be
    // deleted must go first, or DELETE FROM messages fails with
    // FOREIGN KEY constraint failed and whole departure rolls back.
    // Both statements are declared before the parent delete on purpose:
    // the second one selects from messages, so it must still see those rows.
    await tx.execute(
      'DELETE FROM memory_source_messages WHERE memory_id IN '
      '(SELECT id FROM encrypted_memory WHERE owning_operator_id = ? '
      'OR source_account_id = ? OR about_account_id = ?)',
      [accountId, accountId, accountId],
    );
    await tx.execute(
      'DELETE FROM memory_source_messages WHERE source_message_id IN '
      '(SELECT message_id FROM messages WHERE sender_id = ?'
      '${_orInList('conversation_id', clearedConversations)})',
      [accountId, ...clearedConversations],
    );
    // 636: record independent watermarks/tombstones **before** deleting the
    // rows and inside this same transaction. A rollback rolls the watermarks
    // back with the deletion; a restore must replay them before publishing.
    final departureNowMillis =
        DateTime.now().toUtc().millisecondsSinceEpoch;
    final departingMessages = await tx.query(
      'SELECT message_id, conversation_id, seq FROM messages '
      'WHERE sender_id = ?'
      '${_orInList('conversation_id', clearedConversations)}',
      [accountId, ...clearedConversations],
    );
    if (departingMessages.isNotEmpty) {
      final byConversation = <String, Map<String, int>>{};
      var maxSeq = 0;
      for (final row in departingMessages) {
        final conversation = row['conversation_id']! as String;
        final seq = row['seq']! as int;
        byConversation.putIfAbsent(
          conversation,
          () => <String, int>{},
        )[row['message_id']! as String] = seq;
        if (seq > maxSeq) maxSeq = seq;
      }
      for (final entry in byConversation.entries) {
        await _watermarks.recordDeletionsInTx(
          tx,
          ownerId: accountId,
          scopeKey: entry.key,
          kind: DeleteWatermarkKind.message,
          items: entry.value,
        );
      }
      // P1-01：保留群会被真实删除离开者的消息，但会话与 message_heads 继续
      // 存在，于是留下真实序号空洞。为每个**保留下来**的会话记录被删除的
      // 序号，差集同步与导出据此把"合法删除"与"存储损坏"区分开。
      final retained = <String, Set<int>>{};
      for (final row in departingMessages) {
        final conversation = row['conversation_id']! as String;
        if (clearedConversations.contains(conversation)) continue;
        (retained[conversation] ??= <int>{}).add(row['seq']! as int);
      }
      final deletedAt = DateTime.fromMillisecondsSinceEpoch(
        departureNowMillis,
        isUtc: true,
      );
      for (final entry in retained.entries) {
        await SqliteMessageDeletionLog.recordInTx(
          tx,
          conversationId: entry.key,
          seqs: entry.value,
          deletedAt: deletedAt,
        );
      }
      await _watermarks.advanceInTx(
        tx,
        ownerId: accountId,
        scopeKey: 'account',
        kind: DeleteWatermarkKind.owner,
        sequence: maxSeq,
      );
    }
    await _watermarks.advanceInTx(
      tx,
      ownerId: accountId,
      scopeKey: 'account',
      kind: DeleteWatermarkKind.owner,
      sequence: departureNowMillis,
    );
    await tx.execute(
      'DELETE FROM messages WHERE sender_id = ?'
      '${_orInList('conversation_id', clearedConversations)}',
      [accountId, ...clearedConversations],
    );
    if (clearedConversations.isNotEmpty) {
      await tx.execute(
        'DELETE FROM message_heads WHERE conversation_id IN '
        '(${_placeholders(clearedConversations.length)})',
        clearedConversations,
      );
    }
    await tx.execute(
      'DELETE FROM scheduled_messages WHERE sender_id = ?',
      [accountId],
    );

    // --- 3) 收藏 / 附件 / 上传 ----------------------------------------------
    await tx.execute(
      'DELETE FROM favorite_search_tokens WHERE favorite_id IN '
      '(SELECT id FROM favorites WHERE owner_account_id = ?)',
      [accountId],
    );
    await tx.execute('DELETE FROM favorites WHERE owner_account_id = ?', [
      accountId,
    ]);
    await tx.execute(
      'DELETE FROM attachment_upload_chunks WHERE upload_id IN '
      '(SELECT id FROM attachment_uploads WHERE owner_account_id = ?)',
      [accountId],
    );
    await tx.execute(
      'DELETE FROM attachment_uploads WHERE owner_account_id = ?',
      [accountId],
    );
    if (hasRefs) {
      final nowIso = DateTime.now().toUtc().toIso8601String();
      for (final id in [
        for (final row in await tx.query(
          'SELECT id FROM attachments WHERE owner_account_id = ?',
          [accountId],
        ))
          row['id']! as String,
      ]) {
        if (retainedAttachments.contains(id)) continue;
        await tx.execute(
          "UPDATE content_refs SET state = 'deleted', revision = revision + 1, "
          "updated_at = ? WHERE attachment_id = ? AND state IN ('active','pending')",
          [nowIso, id],
        );
        await tx.execute(
          'DELETE FROM attachments WHERE id = ? AND owner_account_id = ?',
          [id, accountId],
        );
      }
    } else {
      await tx.execute('DELETE FROM attachments WHERE owner_account_id = ?', [
        accountId,
      ]);
    }

    // --- 4) 记忆（FR-49：来源用户离开时删除其来源条目） ----------------------
    // 来源边已在删除 messages 之前清空（见 2 节），这里只删记忆行本身，
    // 避免 parent/child 删除顺序导致外键失败。
    // 636: tombstones first, still inside this transaction.
    final departingMemories = await tx.query(
      'SELECT id, scope_key FROM encrypted_memory WHERE owning_operator_id = ? '
      'OR source_account_id = ? OR about_account_id = ?',
      [accountId, accountId, accountId],
    );
    if (departingMemories.isNotEmpty) {
      final byScope = <String, Map<String, int>>{};
      for (final row in departingMemories) {
        byScope.putIfAbsent(row['scope_key']! as String, () => <String, int>{})[
          row['id']! as String
        ] = departureNowMillis;
      }
      for (final entry in byScope.entries) {
        await _watermarks.recordDeletionsInTx(
          tx,
          ownerId: accountId,
          scopeKey: entry.key,
          kind: DeleteWatermarkKind.memory,
          items: entry.value,
        );
      }
    }
    await tx.execute(
      'DELETE FROM encrypted_memory WHERE owning_operator_id = ? '
      'OR source_account_id = ? OR about_account_id = ?',
      [accountId, accountId, accountId],
    );

    // --- 5) 动态（以删除实现匿名化） ----------------------------------------
    await tx.execute(
      'DELETE FROM moment_comments WHERE author_account_id = ?',
      [accountId],
    );
    await tx.execute('DELETE FROM moment_likes WHERE account_id = ?', [
      accountId,
    ]);
    await tx.execute('DELETE FROM moments WHERE author_account_id = ?', [
      accountId,
    ]);

    // --- 6) 社交关系与群 -----------------------------------------------------
    await tx.execute('DELETE FROM social_members WHERE account_id = ?', [
      accountId,
    ]);
    if (directIds.isNotEmpty) {
      // owner_ai_direct_grants.conversation_id 默认 NO ACTION，先清引用。
      await tx.execute(
        'DELETE FROM owner_ai_direct_grants WHERE conversation_id IN '
        '(${_placeholders(directIds.length)})',
        directIds,
      );
      await tx.execute(
        'DELETE FROM direct_conversations WHERE id IN '
        '(${_placeholders(directIds.length)})',
        directIds,
      );
    }
    if (deletedGroups.isNotEmpty) {
      await tx.execute(
        'DELETE FROM social_conversations WHERE id IN '
        '(${_placeholders(deletedGroups.length)})',
        deletedGroups,
      );
    }

    // --- 7) FR-65 可持久化域（存在才清理） ----------------------------------
    await tx.execute('DELETE FROM model_bindings WHERE owner_id = ?', [
      accountId,
    ]);
    await tx.execute('DELETE FROM providers WHERE owner_id = ?', [accountId]);
    await tx.execute('DELETE FROM usage_ledger WHERE owner_id = ?', [
      accountId,
    ]);
    await tx.execute('DELETE FROM usage_budget WHERE owner_id = ?', [
      accountId,
    ]);
    // R3/T4: child rows (usage_items / usage_allocations / usage_receipts)
    // reference usage_attempts with ON DELETE CASCADE, so the guarded attempt
    // delete removes the whole accounting history in one statement. Older
    // databases opened without migration 1320 simply have no such table.
    if (await _tableExists(tx, 'usage_attempts')) {
      await tx.execute('DELETE FROM usage_attempts WHERE owner_id = ?', [
        accountId,
      ]);
    }
    if (aiIds.isNotEmpty) {
      await _deleteWhereInIfPresent(
        tx,
        'voice_profiles',
        'ai_id',
        aiIds,
      );
      await _deleteWhereInIfPresent(
        tx,
        'voice_profile_revisions',
        'ai_id',
        aiIds,
      );
      await _deleteWhereInIfPresent(tx, 'voice_consents', 'ai_id', aiIds);
      await _deleteWhereInIfPresent(tx, 'voice_samples', 'ai_id', aiIds);
      await _deleteWhereInIfPresent(tx, 'voice_calls', 'ai_id', aiIds);
    }
    await _deleteWhereIfPresent(tx, 'voice_calls', 'peer_account_id = ?', [
      accountId,
    ]);
    await _deleteWhereIfPresent(tx, 'life_state', 'owner_id = ?', [
      accountId,
    ]);
    await _deleteWhereIfPresent(tx, 'activity_log', 'owner_id = ?', [
      accountId,
    ]);
    await _deleteWhereIfPresent(tx, 'media_asset_holders', 'account_id = ?', [
      accountId,
    ]);
    await _deleteWhereIfPresent(
      tx,
      'media_placeholders',
      'owner_account_id = ?',
      [accountId],
    );
    await _deleteWhereIfPresent(tx, 'quota', 'account_id = ?', [accountId]);

    // --- 8) 设备 token 吊销 --------------------------------------------------
    await tx.execute(
      'DELETE FROM refresh_token WHERE device_id IN '
      '(SELECT id FROM device WHERE account_id = ?)',
      [accountId],
    );
    await tx.execute('DELETE FROM device WHERE account_id = ?', [accountId]);

    // --- 9) 其它模块的账号引用（表驱动兜底） --------------------------------
    // persona 卡片/不可变历史属于被保留/转交的 AI，不在人类清理阶段删除；
    // delete 处置由 AI 账号删除路径处理，被不可变历史阻塞时显式拒绝。
    final humanSweep = await _sweep(
      tx,
      accountId: accountId,
      aiProfileIds: aiProfileIds,
      skipTables: const <String>{'persona_cards', 'persona_history'},
    );
    if (humanSweep.deleted > 0) {
      counts['otherRecords'] = (counts['otherRecords'] ?? 0) + humanSweep.deleted;
    }
    final isDeleteDisposition = disposition == AiDisposition.delete;
    if (humanSweep.blockers.isNotEmpty && isDeleteDisposition) {
      final names = humanSweep.blockers.toList()..sort();
      throw DepartureRefused('不可变数据阻塞删除：${names.join(',')}');
    }

    // --- 10) AI 处置（在人类内容清理之后，避免 ai_profile 外键阻塞） ---------
    if (aiIds.isNotEmpty) {
      if (disposition == AiDisposition.delete) {
        for (final aiId in aiIds) {
          // P1-01/M2：`delete` 处置会经 [_sweep] 的账号列兜底删除该 AI 发出的
          // 消息（`messages.sender_id`）。保留群/保留会话此时没有整体清空，
          // 这些行一删就留下真实序号空洞，必须像人类离场删除一样在同一事务里
          // 留下独立水位、逐条墓碑和序号删除标记；否则差集同步与账号导出会把
          // 合法删除误判为存储损坏。到这一步私聊/已删群的消息已在第 2 节清空，
          // 剩余行都属于被保留的会话，整批标记即可。
          final aiMessages = await tx.query(
            'SELECT message_id, conversation_id, seq FROM messages '
            'WHERE sender_id = ? ORDER BY conversation_id, seq',
            [aiId],
          );
          if (aiMessages.isNotEmpty) {
            final byConversation = <String, Map<String, int>>{};
            for (final row in aiMessages) {
              (byConversation[row['conversation_id']! as String] ??=
                  <String, int>{})[row['message_id']! as String] =
                  row['seq']! as int;
            }
            final deletedAt = DateTime.fromMillisecondsSinceEpoch(
              departureNowMillis,
              isUtc: true,
            );
            for (final entry in byConversation.entries) {
              await _watermarks.recordDeletionsInTx(
                tx,
                ownerId: aiId,
                scopeKey: entry.key,
                kind: DeleteWatermarkKind.message,
                items: entry.value,
              );
              await SqliteMessageDeletionLog.recordInTx(
                tx,
                conversationId: entry.key,
                seqs: entry.value.values,
                deletedAt: deletedAt,
              );
            }
          }
          await _watermarks.advanceInTx(
            tx,
            ownerId: aiId,
            scopeKey: 'account',
            kind: DeleteWatermarkKind.owner,
            sequence: departureNowMillis,
          );
          final sweep = await _sweep(
            tx,
            accountId: aiId,
            aiProfileIds: aiProfiles[aiId] ?? const <String>[],
          );
          if (sweep.deleted > 0) {
            counts['otherRecords'] =
                (counts['otherRecords'] ?? 0) + sweep.deleted;
          }
          if (sweep.blockers.isNotEmpty) {
            final names = sweep.blockers.toList()..sort();
            throw DepartureRefused('不可变数据阻塞 AI 删除：${names.join(',')}');
          }
          await _deleteAccountRow(tx, aiId, disposition: disposition);
          counts['aiAccounts'] = (counts['aiAccounts'] ?? 0) + 1;
        }
      } else {
        await tx.execute(
          'UPDATE ai_operator SET operator_id = ? WHERE operator_id = ?',
          [adminId, accountId],
        );
        counts['aiTransferred'] = aiIds.length;
        if (disposition == AiDisposition.retain) {
          for (final aiId in aiIds) {
            await tx.execute(
              'UPDATE account SET disabled = 1 WHERE id = ?',
              [aiId],
            );
          }
          counts['aiRetained'] = aiIds.length;
        }
      }
    }

    // --- 11) 账号行 ----------------------------------------------------------
    final tombstoned = await _deleteAccountRow(
      tx,
      accountId,
      disposition: disposition,
    );
    if (tombstoned) counts['anonymizedAccount'] = 1;

    return _PurgeOutcome(
      counts: {
        for (final entry in counts.entries)
          if (entry.value > 0) entry.key: entry.value,
      },
      moments: moments,
      blobPaths: blobPaths,
    );
  }

  /// 记录按类别统计的真实删除数量（在删除前清点）。
  ///
  /// 计数是**删除前按类别清点的下界**：显式类别之外的跨模块行由 [_sweep]
  /// 表驱动兜底删除，其数量计入 `otherRecords`，因此回执不会漏掉兜底删除。
  Future<Map<String, int>> _counts(
    Tx tx,
    String accountId,
    List<String> aiIds,
  ) async {
    final directIds = <String>[
      for (final row in await tx.query(
        'SELECT id FROM direct_conversations WHERE account_low = ? OR account_high = ?',
        [accountId, accountId],
      ))
        row['id']! as String,
    ];
    final counts = <String, int>{};
    Future<void> put(String key, String table, String where, List<Object?> args) async {
      final value = await _count(tx, table, where, args);
      if (value > 0) counts[key] = value;
    }

    await put('devices', 'device', 'account_id = ?', [accountId]);
    await put(
      'messages',
      'messages',
      'sender_id = ?${_orInList('conversation_id', directIds)}',
      [accountId, ...directIds],
    );
    await put(
      'messageEdits',
      'message_edits',
      'editor_id = ?${_orInSubquery('message_id', 'SELECT message_id FROM messages WHERE sender_id = ?')}',
      [accountId, accountId],
    );
    await put(
      'messageReactions',
      'message_reactions',
      'account_id = ?',
      [accountId],
    );
    await put('messagePins', 'message_pins', 'account_id = ?', [accountId]);
    await put(
      'searchTokens',
      'message_search_tokens',
      'message_id IN (SELECT message_id FROM messages WHERE sender_id = ?)',
      [accountId],
    );
    await put(
      'messageAcks',
      'message_acks',
      'device_id IN (SELECT id FROM device WHERE account_id = ?)',
      [accountId],
    );
    await put('favorites', 'favorites', 'owner_account_id = ?', [accountId]);
    await put(
      'scheduledMessages',
      'scheduled_messages',
      'sender_id = ?',
      [accountId],
    );
    await put('attachments', 'attachments', 'owner_account_id = ?', [
      accountId,
    ]);
    await put(
      'uploadSessions',
      'attachment_uploads',
      'owner_account_id = ?',
      [accountId],
    );
    await put(
      'memories',
      'encrypted_memory',
      'owning_operator_id = ? OR source_account_id = ? OR about_account_id = ?',
      [accountId, accountId, accountId],
    );
    await put(
      'memoryLinks',
      'memory_source_messages',
      'memory_id IN (SELECT id FROM encrypted_memory WHERE owning_operator_id = ? '
      'OR source_account_id = ? OR about_account_id = ?)',
      [accountId, accountId, accountId],
    );
    await put(
      'momentComments',
      'moment_comments',
      'author_account_id = ?',
      [accountId],
    );
    await put('momentLikes', 'moment_likes', 'account_id = ?', [accountId]);
    await put('memberships', 'social_members', 'account_id = ?', [accountId]);
    await put(
      'conversations',
      'direct_conversations',
      'account_low = ? OR account_high = ?',
      [accountId, accountId],
    );
    await put(
      'groupsOwned',
      'social_conversations',
      'owner_account_id = ?',
      [accountId],
    );
    await put('providerConfigs', 'providers', 'owner_id = ?', [accountId]);
    await put('modelBindings', 'model_bindings', 'owner_id = ?', [accountId]);
    await put(
      'usageRecords',
      'usage_ledger',
      'owner_id = ?',
      [accountId],
    );
    await put(
      'usageAttempts',
      'usage_attempts',
      'owner_id = ?',
      [accountId],
    );
    await put(
      'usageItems',
      'usage_items',
      'attempt_pk IN (SELECT attempt_pk FROM usage_attempts WHERE owner_id = ?)',
      [accountId],
    );
    await put(
      'usageAllocations',
      'usage_allocations',
      'attempt_pk IN (SELECT attempt_pk FROM usage_attempts WHERE owner_id = ?)',
      [accountId],
    );
    await put(
      'usageReceipts',
      'usage_receipts',
      'attempt_pk IN (SELECT attempt_pk FROM usage_attempts WHERE owner_id = ?)',
      [accountId],
    );
    await put(
      'flashPhotos',
      'flash_photos',
      'sender_id = ?',
      [accountId],
    );
    if (aiIds.isNotEmpty) {
      final placeholders = _placeholders(aiIds.length);
      for (final (key, table, column) in <(String, String, String)>[
        ('voiceProfiles', 'voice_profiles', 'ai_id'),
        ('voiceCalls', 'voice_calls', 'ai_id'),
      ]) {
        if (await _tableExists(tx, table)) {
          final value = await _count(
            tx,
            table,
            '$column IN ($placeholders)',
            aiIds,
          );
          if (value > 0) counts[key] = value;
        }
      }
    }
    for (final (key, table, column) in <(String, String, String)>[
      ('lifeStates', 'life_state', 'owner_id'),
      ('activityRecords', 'activity_log', 'owner_id'),
      ('mediaHolders', 'media_asset_holders', 'account_id'),
    ]) {
      if (await _tableExists(tx, table)) {
        final value = await _count(tx, table, '$column = ?', [accountId]);
        if (value > 0) counts[key] = value;
      }
    }
    return counts;
  }

  Future<int> _count(
    Tx tx,
    String table,
    String where,
    List<Object?> args,
  ) async {
    if (!await _tableExists(tx, table)) return 0;
    final rows = await tx.query(
      'SELECT COUNT(*) AS c FROM $table WHERE $where',
      args,
    );
    return (rows.single['c']! as num).toInt();
  }

  Future<void> _deleteWhereIfPresent(
    Tx tx,
    String table,
    String where,
    List<Object?> args,
  ) async {
    if (!await _tableExists(tx, table)) return;
    await tx.execute('DELETE FROM $table WHERE $where', args);
  }

  Future<void> _deleteWhereInIfPresent(
    Tx tx,
    String table,
    String column,
    List<Object?> values,
  ) async {
    if (values.isEmpty || !await _tableExists(tx, table)) return;
    await tx.execute(
      'DELETE FROM $table WHERE $column IN (${_placeholders(values.length)})',
      values,
    );
  }

  /// 删除账号行；无法物理删除时：
  /// * [AiDisposition.delete]：抛 [DepartureRefused]（整体回滚）；
  /// * transfer/retain：匿名化 + 停用为墓碑（被保留的 AI 人格历史仍需引用）。
  ///
  /// 只有外键/约束类失败才被视为"不可变数据阻塞"；其它数据库错误必须原样抛出
  /// 让事务回滚，不能伪装成墓碑路径（审计复核点 2）。
  Future<bool> _deleteAccountRow(
    Tx tx,
    String accountId, {
    required AiDisposition disposition,
  }) async {
    try {
      await tx.execute('DELETE FROM account WHERE id = ?', [accountId]);
      return false;
    } catch (error) {
      if (!_isConstraintFailure(error)) rethrow;
      if (disposition == AiDisposition.delete) {
        throw const DepartureRefused('其它模块的不可变/受限数据阻塞账号删除');
      }
      await _anonymizeAccount(tx, accountId);
      return true;
    }
  }

  /// SQLite 外键/约束失败识别（含触发器 RAISE(ABORT)）。
  ///
  /// 扩展码：19 = SQLITE_CONSTRAINT，787 = FOREIGN KEY，1811 = TRIGGER。
  static bool _isConstraintFailure(Object error) {
    if (error is SqliteException) {
      final code = error.extendedResultCode;
      if (code == 19 || code == 787 || code == 1811) return true;
      final message = error.message;
      return message.contains('FOREIGN KEY constraint') ||
          message.contains('constraint failed') ||
          message.contains('is immutable');
    }
    return false;
  }

  Future<void> _anonymizeAccount(Tx tx, String accountId) async {
    final random = Random.secure();
    const hex = '0123456789abcdef';
    final unusableHash = [
      for (var i = 0; i < 64; i++) hex[random.nextInt(hex.length)],
    ].join();
    await tx.execute(
      'UPDATE account SET display_name = ?, password_hash = ?, disabled = 1, '
      'failed_passwords = 0, locked_until = 0 WHERE id = ?',
      [_tombstoneName, unusableHash, accountId],
    );
  }

  /// 表驱动兜底：删除所有以账号列/外键引用该账号或其实例 profile 的行。
  ///
  /// 通过 `PRAGMA foreign_key_list` 与 `PRAGMA table_info` 发现引用，按"重试
  /// 直到稳定"的顺序处理外键先后；仍无法删除的表（触发器/不可变历史）作为
  /// 阻塞项返回，由调用方 fail-closed。
  ///
  /// 审计表 `audit_log` 有意排除：FR-49 只要求删除来源用户的记忆条目及关联
  /// 审计，而全量删除 actor 审计会破坏 REQ-046 的管理员审计留存；该表无外键，
  /// 不阻塞账号删除。保留行为由单元测试固定。
  Future<({Set<String> blockers, int deleted})> _sweep(
    Tx tx, {
    required String accountId,
    required List<String> aiProfileIds,
    Set<String> skipTables = const <String>{},
  }) async {
    final tables = <String>[
      for (final row in await tx.query(
        "SELECT name FROM sqlite_master WHERE type = 'table' "
        "AND name NOT LIKE 'sqlite_%' ORDER BY name",
      ))
        row['name']! as String,
    ];
    final tasks = <_SweepTask>[];
    final skipped = <String>{
      'account',
      'ai_operator',
      'audit_log',
      'schema_migrations',
      // 636: the watermark tables are the *evidence* of the deletion itself and
      // must survive the account sweep, otherwise a later backup restore could
      // resurrect the very rows that were just deleted.
      'owner_delete_watermarks',
      'owner_delete_tombstones',
      ...skipTables,
    };
    for (final table in tables) {
      if (skipped.contains(table)) continue;
      final fks = await tx.query('PRAGMA foreign_key_list("$table")');
      final fkColumns = <String>{};
      for (final fk in fks) {
        final parent = fk['table'] as String?;
        final from = fk['from'] as String?;
        if (parent == null || from == null) continue;
        if (parent == 'account' && from != 'operator_id') {
          tasks.add(_SweepTask(table, from, <Object?>[accountId]));
          fkColumns.add(from);
        } else if (parent == 'ai_profile' && aiProfileIds.isNotEmpty) {
          tasks.add(_SweepTask(table, from, aiProfileIds));
          fkColumns.add(from);
        }
      }
      final info = await tx.query('PRAGMA table_info("$table")');
      for (final column in info) {
        final name = column['name'] as String?;
        if (name == null || fkColumns.contains(name)) continue;
        if (!_accountColumns.contains(name)) continue;
        tasks.add(_SweepTask(table, name, <Object?>[accountId]));
      }
    }

    var pending = tasks;
    final blockers = <String>{};
    var deleted = 0;
    for (var pass = 0; pass < 3 && pending.isNotEmpty; pass++) {
      final next = <_SweepTask>[];
      for (final task in pending) {
        try {
          deleted += await tx.execute(
            'DELETE FROM "${task.table}" WHERE "${task.column}" IN '
            '(${_placeholders(task.values.length)})',
            task.values,
          );
        } catch (_) {
          next.add(task);
        }
      }
      pending = next;
    }
    for (final task in pending) {
      blockers.add(task.table);
    }
    return (blockers: blockers, deleted: deleted);
  }

  Future<void> _verifySchema(Tx tx) async {
    final rows = await tx.query(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    final present = <String>{
      for (final row in rows) row['name']! as String,
    };
    final missing = [
      for (final table in requiredTables)
        if (!present.contains(table)) table,
    ];
    if (missing.isNotEmpty) {
      // 只报告表名，不含任何用户数据。
      throw DepartureRefused('缺少必要存储：${missing.join(',')}');
    }
  }

  Future<bool> _tableExists(Tx tx, String table) async {
    final rows = await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [table],
    );
    return rows.isNotEmpty;
  }

  /// 提交后删除独占附件 blob（文件系统不在事务内，尽力而为；索引已删）。
  Future<void> _deleteBlobs(List<String> relPaths) async {
    final root = mediaDir;
    if (root == null || relPaths.isEmpty) return;
    final canonicalRoot = Directory(root).absolute.path;
    for (final relPath in relPaths) {
      if (relPath.isEmpty) continue;
      final candidate = File('$canonicalRoot${Platform.pathSeparator}$relPath')
          .absolute
          .path;
      // 只允许删除 media 根目录内的文件，拒绝路径穿越。
      if (!candidate.startsWith('$canonicalRoot${Platform.pathSeparator}')) {
        continue;
      }
      try {
        final file = File(candidate);
        if (await file.exists()) await file.delete();
      } catch (_) {
        // 删除失败不改变已提交的数据库删除；由后续清理/人工处理。
      }
    }
  }

  // --- SQL 片段 --------------------------------------------------------------

  static String _placeholders(int count) =>
      List<String>.filled(count, '?').join(', ');

  /// ` OR column IN (...)` 片段（为空时返回空串）。
  static String _orInList(String column, List<Object?> values) =>
      values.isEmpty ? '' : ' OR $column IN (${_placeholders(values.length)})';

  /// ` OR column IN (subquery)` 片段（subquery 内自带占位符）。
  static String _orInSubquery(String column, String subquery) =>
      ' OR $column IN ($subquery)';
}
