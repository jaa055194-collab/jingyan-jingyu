/// FR-52「AI 日记」：她每天写一篇只属于自己的日记，默认私密；写完后可以
/// 通过统一收件箱问 owner「要不要给你看」。
///
/// 规则（docs/modules/M06-ai-core.md、v4.2 §12、docs/architecture/02-decisions.md）：
/// * 每天最多生成一次；当天既无对话也无生活事件时写一条 skipped 记录与原因
///   （AC-07），不补写空白日记。
/// * 生成调用只允许发生在 23:30 之后；宿主重新开机最多补 1 天。
/// * 正文只写她自己的感受，不声称做过未发生的事、不引用未核实事实、不抄用户
///   原句、不把过去日记当事实注入——约束写进提示词，正文再做长度/控制符校验。
/// * 默认 `private`（只有 AI 自己可见）。owner 想看必须经过收件箱同意；
///   other user 永远不可见。正文与提示词素材都不离开宿主。
/// * 生成通过可注入的 [DiaryWriter]；未配置模型时如实返回 modelUnavailable，
///   不伪造一篇"AI 日记"。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import 'companion_support.dart';

/// 一次日记生成调用。成功返回正文；素材不足时返回 `Ok('SKIP')`。
///
/// 生产接线由宿主装配注入（B0 预算层）；测试用受控 writer 注入。
typedef DiaryWriter =
    Future<Result<String>> Function({
      required String ownerAccountId,
      required String aiAccountId,
      required String diaryDay,
      required String prompt,
    });

/// Which optional material the production writer may add for this entry.
///
/// The service only needs it to word the prompt: the writer itself decides
/// (from the same owner switches) whether the material is really there, so a
/// mismatch can only make the prompt stricter, never leak content.
typedef DiaryMaterialScope =
    Future<({bool itinerary, bool chat})> Function({
      required String ownerAccountId,
      required String aiAccountId,
    });

/// 一条日记在 wire 上的投影。
final class DiaryEntryView {
  const DiaryEntryView({
    required this.id,
    required this.day,
    required this.status,
    required this.written,
    required this.visible,
    this.content,
    this.skippedReason,
    this.shareOfferId,
    this.sharePending = false,
    this.attachmentId,
    this.generationId,
    this.generated = false,
    this.generatedLabel,
    required this.createdAt,
  });

  final String id;
  final String day;
  final String status;
  final bool written;

  /// 正文只在 owner 已获同意时返回；私密日记永远不回正文。
  final bool visible;
  final String? content;
  final String? skippedReason;
  final String? shareOfferId;
  final bool sharePending;

  /// AC-12 生成配图元数据；owner 通过日记/生图附件路由读取，不回路径。
  final String? attachmentId;
  final String? generationId;
  final bool generated;
  final String? generatedLabel;
  final String createdAt;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'day': day,
    'status': status,
    'written': written,
    'visible': visible,
    'content': content,
    'skippedReason': skippedReason,
    'shareOfferId': shareOfferId,
    'sharePending': sharePending,
    'attachmentId': attachmentId,
    'generationId': generationId,
    'generated': generated,
    'generatedLabel': generatedLabel,
    'createdAt': createdAt,
  };
}

/// FR-52 日记服务。
final class DiaryService {
  DiaryService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    DiaryWriter? writer,
    DiaryMaterialScope? materialScope,
    CompanionAuditWriter? writeAudit,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _writer = writer,
       _materialScope = materialScope,
       _writeAudit = writeAudit,
       _newId = newId ?? (() => newCompanionId('diary'));

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final DiaryWriter? _writer;
  final DiaryMaterialScope? _materialScope;
  final CompanionAuditWriter? _writeAudit;
  final String Function() _newId;

  /// 生成窗口：每天 23:30 之后。
  static const int generationMinuteOfDay = 23 * 60 + 30;

  /// 开机最多补 1 天。
  static const int maxBackfillDays = 1;

  /// 日记正文长度约束（v4.2 FR-52 要求 200–400 字；这里做硬上限保护）。
  static const int maxContentLength = 800;

  /// 分享提议有效期。
  static const Duration shareOfferTtl = Duration(days: 7);

  static const Set<String> skippedReasons = <String>{
    'no_material',
    'model_unavailable',
    'budget_exhausted',
    'invalid_generation',
    'generation_error',
  };

  /// 日记配图只允许光栅 MIME；与附件预览白名单保持一致。
  static const Set<String> _diaryImageMimeTypes = <String>{
    'image/png',
    'image/jpeg',
    'image/gif',
    'image/webp',
    'image/bmp',
  };

  DiaryWriter? get writer => _writer;

  /// 定时器/开机补写入口（宿主每 60s 调一次）。
  ///
  /// 只处理 owner 名下的 AI；未配置 writer 时什么都不做，避免每天写一条
  /// "模型不可用"的假记录。
  Future<void> tick() async {
    if (_writer == null) return;
    final pairs = await _database.query('''
SELECT o.operator_id AS owner_id, o.ai_id AS ai_id
FROM ai_operator o
JOIN account ai ON ai.id = o.ai_id AND ai.kind = 'ai' AND ai.disabled = 0
JOIN account human ON human.id = o.operator_id AND human.kind = 'human' AND human.disabled = 0
ORDER BY o.operator_id, o.ai_id
''');
    for (final pair in pairs) {
      final owner = pair['owner_id'] as String;
      final ai = pair['ai_id'] as String;
      final offset = await _offsetFor(owner, ai);
      final localNow = localWallOf(clock.now().toUtc(), offset);
      final today = dayKey(localNow);
      final yesterday = shiftDayKey(today, -1);
      final existing = await _daysPresent(owner, ai);
      final minute = localNow.hour * 60 + localNow.minute;
      if (!existing.contains(today) && minute >= generationMinuteOfDay) {
        await generateForDay(
          ownerAccountId: owner,
          aiAccountId: ai,
          diaryDay: today,
          utcOffsetMinutes: offset,
          automatic: true,
          backfill: false,
        );
      } else if (!existing.contains(yesterday) &&
          minute < generationMinuteOfDay) {
        // 只补 1 天；补写失败会落 skipped 记录，下一次 tick 不会无限重试。
        await generateForDay(
          ownerAccountId: owner,
          aiAccountId: ai,
          diaryDay: yesterday,
          utcOffsetMinutes: offset,
          automatic: true,
          backfill: true,
        );
      }
    }
  }

  /// owner 手动触发「写今天的日记」（例如模型刚配置好时）。
  Future<Result<Map<String, Object?>>> generateToday({
    required String ownerAccountId,
    required String aiAccountId,
    required int utcOffsetMinutes,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid diary ids');
    }
    if (utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      return err(FailureCode.invalidArgument, 'Invalid utc offset');
    }
    final today = dayKeyFor(clock.now().toUtc(), utcOffsetMinutes);
    return generateForDay(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      diaryDay: today,
      utcOffsetMinutes: utcOffsetMinutes,
      automatic: false,
      backfill: false,
    );
  }

  /// 生成某一天的日记。同一 owner+AI+日期幂等：已存在时返回 duplicate。
  ///
  /// 两阶段：只读预检（归属/幂等/昵称）→ 事务外调用 writer（网络与用量
  /// 结算不能发生在写事务内）→ 写事务复核幂等后落库。writer 失败按错误码
  /// 记录 skipped 原因，不伪造正文。
  Future<Result<Map<String, Object?>>> generateForDay({
    required String ownerAccountId,
    required String aiAccountId,
    required String diaryDay,
    required int utcOffsetMinutes,
    bool automatic = false,
    bool backfill = false,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid diary ids');
    }
    if (dayStartUtc(diaryDay, 0) == null) {
      return err(FailureCode.invalidArgument, 'Invalid diary day');
    }
    final today = dayKeyFor(clock.now().toUtc(), utcOffsetMinutes);
    if (diaryDay != today) {
      final yesterday = shiftDayKey(today, -1);
      if (backfill != true || diaryDay != yesterday) {
        return err(FailureCode.invalidArgument, 'Diary day is not writable');
      }
    }
    // 预检（只读事务）：归属与幂等，避免对已写过的日子重复调用模型。
    // writer 可能访问网络与用量账本，不能在写事务内调用：串行连接禁止事务
    // 内再调外层 Database，且 BEGIN IMMEDIATE 跨厂商往返会阻塞用量结算。
    // 写事务内再次复核 existing，保持同一 owner+AI+日 幂等。
    final pre = await _database
        .transaction<Result<(Map<String, Object?>?, String)>>((tx) async {
          if (!await isOwnedAiInTx(
            tx,
            ownerAccountId: ownerAccountId,
            aiAccountId: aiAccountId,
          )) {
            return err(FailureCode.notFound, 'AI not found');
          }
          final existing = await _entryRowInTx(
            tx,
            ownerAccountId,
            aiAccountId,
            diaryDay,
          );
          if (existing != null) {
            final rendered = await _renderInTx(
              tx,
              existing,
              ownerAccountId: ownerAccountId,
              aiAccountId: aiAccountId,
            );
            if (rendered.isErr) return Err(rendered.failureOrNull!);
            return Ok((
              <String, Object?>{
                'entry': rendered.value.toJson(),
                'duplicate': true,
              },
              '',
            ));
          }
          final aiName = await aiDisplayNameInTx(tx, aiAccountId) ?? '她';
          return Ok((null, aiName));
        });
    if (pre.isErr) return Err(pre.failureOrNull!);
    if (pre.value.$1 case final duplicate?) return Ok(duplicate);
    final writer = _writer;
    if (writer == null) {
      return err(
        FailureCode.modelUnavailable,
        'Diary generation needs a configured model writer',
      );
    }
    // Optional: only words the prompt. Any failure keeps the strict default
    // (no itinerary, no chat) so a settings read problem can never widen what
    // the model is told it may write about.
    var scope = (itinerary: false, chat: false);
    final readScope = _materialScope;
    if (readScope != null) {
      try {
        scope = await readScope(
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
        );
      } catch (_) {}
    }
    final prompt = buildDiaryPrompt(
      aiNickname: pre.value.$2,
      diaryDay: diaryDay,
      itinerary: scope.itinerary,
      chat: scope.chat,
    );
    final generated = await writer(
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
      diaryDay: diaryDay,
      prompt: prompt,
    );
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final existing = await _entryRowInTx(
        tx,
        ownerAccountId,
        aiAccountId,
        diaryDay,
      );
      if (existing != null) {
        final rendered = await _renderInTx(
          tx,
          existing,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
        );
        return rendered.map(
          (entry) => <String, Object?>{
            'entry': entry.toJson(),
            'duplicate': true,
          },
        );
      }
      if (generated.isErr) {
        final reason = switch (generated.failureOrNull!.code) {
          FailureCode.budgetExhausted => 'budget_exhausted',
          FailureCode.modelUnavailable => 'model_unavailable',
          _ => 'generation_error',
        };
        final entry = await _writeSkippedInTx(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          diaryDay: diaryDay,
          reason: reason,
        );
        return Ok(<String, Object?>{
          'entry': entry,
          'duplicate': false,
          'skipped': true,
        });
      }
      final raw = generated.value.trim();
      final normalized = raw
          .replaceAll(RegExp(r'^[`"“”\s]+|[`"“”\s]+$'), '')
          .trim();
      if (normalized.isEmpty ||
          normalized.toUpperCase() == 'SKIP' ||
          normalized == '跳过') {
        final entry = await _writeSkippedInTx(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          diaryDay: diaryDay,
          reason: 'no_material',
        );
        return Ok(<String, Object?>{
          'entry': entry,
          'duplicate': false,
          'skipped': true,
        });
      }
      if (normalized.length < 10 ||
          normalized.length > maxContentLength ||
          hasControlCharacters(normalized)) {
        final entry = await _writeSkippedInTx(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          diaryDay: diaryDay,
          reason: 'invalid_generation',
        );
        return Ok(<String, Object?>{
          'entry': entry,
          'duplicate': false,
          'skipped': true,
        });
      }
      final now = clock.now().toUtc();
      final id = _newId();
      await tx.execute(
        'INSERT INTO companion_diary_entries '
        '(id, ai_account_id, owner_account_id, diary_day, status, content, '
        "skipped_reason, visibility, visible_at, created_at) "
        "VALUES (?, ?, ?, ?, 'written', ?, NULL, 'private', NULL, ?)",
        [
          id,
          aiAccountId,
          ownerAccountId,
          diaryDay,
          _cipher.encrypt(
            normalized,
            aad: companionAad('companion_diary_entries', 'content', [
              ownerAccountId,
              aiAccountId,
              id,
            ]),
          ),
          now.toIso8601String(),
        ],
      );
      // 写好之后由她主动问一句「要不要给你看」：进入统一提议收件箱。
      final offerId = await _createShareOfferInTx(
        tx,
        entryId: id,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        now: now,
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: aiAccountId,
        action: 'diary.write',
        targetKind: 'diary',
        targetId: id,
        meta: {
          'owner': ownerAccountId,
          'ai': aiAccountId,
          'day': diaryDay,
          'backfill': backfill,
          'automatic': automatic,
          'chars': normalized.length,
        },
      );
      final rendered = await _renderInTx(
        tx,
        (await _entryRowInTx(tx, ownerAccountId, aiAccountId, diaryDay))!,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      return Ok(<String, Object?>{
        'entry': rendered.value.toJson(),
        'duplicate': false,
        'shareOfferId': offerId,
      });
    });
  }

  /// 最近日记列表。私密正文不会随列表返回。
  Future<Result<Map<String, Object?>>> list({
    required String ownerAccountId,
    required String aiAccountId,
    int limit = 30,
  }) async {
    if (!isValidId(ownerAccountId) || !isValidId(aiAccountId, kind: 'ai')) {
      return err(FailureCode.invalidArgument, 'Invalid diary ids');
    }
    final bounded = limit < 1 ? 1 : (limit > 60 ? 60 : limit);
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final rows = await tx.query(
        'SELECT * FROM companion_diary_entries '
        'WHERE ai_account_id = ? AND owner_account_id = ? '
        'ORDER BY diary_day DESC LIMIT ?',
        [aiAccountId, ownerAccountId, bounded],
      );
      final items = <Map<String, Object?>>[];
      for (final row in rows) {
        final rendered = await _renderInTx(
          tx,
          row,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
        );
        if (rendered.isErr) return Err(rendered.failureOrNull!);
        items.add(rendered.value.toJson());
      }
      return Ok(<String, Object?>{'items': items});
    });
  }

  /// 收件箱同意/拒绝一次日记分享；同意后 owner 才能读到正文。
  Future<Result<Map<String, Object?>>> decideShareInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String offerId,
    required String decision,
    required DateTime now,
  }) async {
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    if (!await isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = (await tx.query(
      'SELECT * FROM companion_diary_share_offers '
      'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
      [offerId, aiAccountId, ownerAccountId],
    )).firstOrNull;
    if (row == null) return err(FailureCode.notFound, 'Share offer not found');
    if (row['status'] != 'pending') {
      return err(FailureCode.conflict, 'Share offer already decided');
    }
    final expiresAt = DateTime.parse(row['expires_at'] as String);
    if (!now.isBefore(expiresAt)) {
      await tx.execute(
        "UPDATE companion_diary_share_offers SET status = 'expired', "
        'decided_at = ? WHERE id = ?',
        [now.toIso8601String(), offerId],
      );
      await writeCompanionAudit(
        _writeAudit,
        tx,
        at: now,
        actorId: ownerAccountId,
        action: 'diary.shareExpire',
        targetKind: 'diary_share',
        targetId: offerId,
      );
      return err(FailureCode.conflict, 'Share offer expired');
    }
    final entryId = row['entry_id'] as String;
    await tx.execute(
      "UPDATE companion_diary_share_offers SET status = ?, decided_at = ? "
      'WHERE id = ?',
      [
        decision == 'approve' ? 'approved' : 'rejected',
        now.toIso8601String(),
        offerId,
      ],
    );
    var applied = false;
    if (decision == 'approve') {
      final changed = await tx.execute(
        "UPDATE companion_diary_entries SET visibility = 'owner_visible', "
        "visible_at = ? WHERE id = ? AND status = 'written' "
        "AND visibility = 'private'",
        [now.toIso8601String(), entryId],
      );
      applied = changed > 0;
    }
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: ownerAccountId,
      action: decision == 'approve'
          ? 'diary.shareApprove'
          : 'diary.shareReject',
      targetKind: 'diary_share',
      targetId: offerId,
      meta: {'applied': applied},
    );
    return Ok(<String, Object?>{
      'id': offerId,
      'status': decision == 'approve' ? 'approved' : 'rejected',
      'applied': applied,
    });
  }

  /// 读取单条日记（owner 已获同意时才有正文）。
  Future<Result<Map<String, Object?>>> read({
    required String ownerAccountId,
    required String aiAccountId,
    required String entryId,
  }) async {
    if (!isValidId(entryId)) {
      return err(FailureCode.invalidArgument, 'Invalid diary id');
    }
    return _database.transaction((tx) async {
      if (!await isOwnedAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      )) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final row = (await tx.query(
        'SELECT * FROM companion_diary_entries '
        'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
        [entryId, aiAccountId, ownerAccountId],
      )).firstOrNull;
      if (row == null) return err(FailureCode.notFound, 'Diary not found');
      final rendered = await _renderInTx(
        tx,
        row,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
      );
      if (rendered.isErr) return Err(rendered.failureOrNull!);
      return Ok(<String, Object?>{'entry': rendered.value.toJson()});
    });
  }

  /// 审批通过后由组合层在收件箱事务内写入日记配图。
  ///
  /// 只允许 written 且尚未配图的日记；附件必须属于 owner 且是可预览的光栅
  /// 图片。重复配图是 conflict，越权/缺失/停用 AI 一律 notFound。
  Future<Result<void>> attachIllustrationInTransaction(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String entryId,
    required String generationId,
    required String attachmentId,
  }) async {
    if (!isValidId(ownerAccountId) ||
        !isValidId(aiAccountId, kind: 'ai') ||
        !isValidId(entryId) ||
        !isValidId(generationId) ||
        !isValidId(attachmentId)) {
      return err(FailureCode.invalidArgument, 'Invalid diary illustration');
    }
    if (!await isOwnedAiInTx(
      tx,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    )) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final rows = await tx.query(
      'SELECT status, attachment_id FROM companion_diary_entries '
      'WHERE id = ? AND ai_account_id = ? AND owner_account_id = ?',
      [entryId, aiAccountId, ownerAccountId],
    );
    if (rows.isEmpty) return err(FailureCode.notFound, 'Diary not found');
    final row = rows.single;
    if (row['status'] != 'written') {
      return err(FailureCode.invalidArgument, 'Diary cannot be illustrated');
    }
    if (row['attachment_id'] != null) {
      return err(FailureCode.conflict, 'Diary already illustrated');
    }
    final attachments = await tx.query(
      'SELECT owner_account_id, kind, mime FROM attachments WHERE id = ?',
      [attachmentId],
    );
    if (attachments.isEmpty) {
      return err(FailureCode.notFound, 'Diary not found');
    }
    final attachment = attachments.single;
    final mime = attachment['mime'];
    if (attachment['owner_account_id'] != ownerAccountId ||
        attachment['kind'] != 'image' ||
        mime is! String ||
        !_diaryImageMimeTypes.contains(mime)) {
      return err(FailureCode.notFound, 'Diary not found');
    }
    final changed = await tx.execute(
      "UPDATE companion_diary_entries SET attachment_id = ?, "
      'generation_id = ? WHERE id = ? AND status = ? AND attachment_id IS NULL',
      [attachmentId, generationId, entryId, 'written'],
    );
    if (changed == 0) {
      return err(FailureCode.conflict, 'Diary already illustrated');
    }
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: clock.now().toUtc(),
      actorId: aiAccountId,
      action: 'diary.illustration',
      targetKind: 'diary',
      targetId: entryId,
      meta: {
        'owner': ownerAccountId,
        'ai': aiAccountId,
        'generationId': generationId,
      },
    );
    return const Ok<void>(null);
  }

  Future<String?> _createShareOfferInTx(
    Tx tx, {
    required String entryId,
    required String ownerAccountId,
    required String aiAccountId,
    required DateTime now,
  }) async {
    final existing = (await tx.query(
      'SELECT id FROM companion_diary_share_offers WHERE entry_id = ?',
      [entryId],
    )).firstOrNull;
    if (existing != null) return existing['id'] as String;
    final id = _newId();
    await tx.execute(
      'INSERT INTO companion_diary_share_offers '
      '(id, entry_id, ai_account_id, owner_account_id, status, created_at, '
      "decided_at, expires_at) VALUES (?, ?, ?, ?, 'pending', ?, NULL, ?)",
      [
        id,
        entryId,
        aiAccountId,
        ownerAccountId,
        now.toIso8601String(),
        now.add(shareOfferTtl).toIso8601String(),
      ],
    );
    return id;
  }

  Future<Map<String, Object?>?> _entryRowInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    String diaryDay,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM companion_diary_entries '
      'WHERE ai_account_id = ? AND owner_account_id = ? AND diary_day = ?',
      [aiAccountId, ownerAccountId, diaryDay],
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<Map<String, Object?>> _writeSkippedInTx(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String diaryDay,
    required String reason,
  }) async {
    final now = clock.now().toUtc();
    final id = _newId();
    await tx.execute(
      'INSERT INTO companion_diary_entries '
      '(id, ai_account_id, owner_account_id, diary_day, status, content, '
      "skipped_reason, visibility, visible_at, created_at) "
      "VALUES (?, ?, ?, ?, 'skipped', NULL, ?, 'private', NULL, ?)",
      [
        id,
        aiAccountId,
        ownerAccountId,
        diaryDay,
        reason,
        now.toIso8601String(),
      ],
    );
    await writeCompanionAudit(
      _writeAudit,
      tx,
      at: now,
      actorId: aiAccountId,
      action: 'diary.skip',
      targetKind: 'diary',
      targetId: id,
      meta: {
        'owner': ownerAccountId,
        'ai': aiAccountId,
        'day': diaryDay,
        'reason': reason,
      },
    );
    final row = await _entryRowInTx(tx, ownerAccountId, aiAccountId, diaryDay);
    final rendered = await _renderInTx(
      tx,
      row!,
      ownerAccountId: ownerAccountId,
      aiAccountId: aiAccountId,
    );
    return rendered.isOk
        ? rendered.value.toJson()
        : <String, Object?>{
            'id': id,
            'day': diaryDay,
            'status': 'skipped',
            'written': false,
            'visible': false,
            'content': null,
            'skippedReason': reason,
            'shareOfferId': null,
            'sharePending': false,
            'attachmentId': null,
            'generationId': null,
            'generated': false,
            'generatedLabel': null,
            'createdAt': now.toIso8601String(),
          };
  }

  Future<Result<DiaryEntryView>> _renderInTx(
    Tx tx,
    Map<String, Object?> row, {
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    final id = row['id'] as String;
    final written = row['status'] == 'written';
    final visible = row['visibility'] == 'owner_visible';
    String? content;
    if (written && visible) {
      final decoded = _cipher.decrypt(
        row['content'] as String,
        aad: companionAad('companion_diary_entries', 'content', [
          ownerAccountId,
          aiAccountId,
          id,
        ]),
      );
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      content = decoded.value;
    }
    final offer = (await tx.query(
      'SELECT id, status FROM companion_diary_share_offers WHERE entry_id = ?',
      [id],
    )).firstOrNull;
    final attachmentId = row['attachment_id'] as String?;
    final generationId = row['generation_id'] as String?;
    return Ok(
      DiaryEntryView(
        id: id,
        day: row['diary_day'] as String,
        status: row['status'] as String,
        written: written,
        visible: visible,
        content: content,
        skippedReason: row['skipped_reason'] as String?,
        shareOfferId: offer == null ? null : offer['id'] as String,
        sharePending: offer != null && offer['status'] == 'pending',
        attachmentId: attachmentId,
        generationId: generationId,
        generated: attachmentId != null,
        generatedLabel: attachmentId == null ? null : '生成',
        createdAt: row['created_at'] as String,
      ),
    );
  }

  Future<int> _offsetFor(String ownerAccountId, String aiAccountId) async {
    final rows = await _database.query(
      'SELECT profile FROM companion_about_me '
      'WHERE ai_account_id = ? AND owner_account_id = ?',
      [aiAccountId, ownerAccountId],
    );
    if (rows.isEmpty) return 480;
    final decoded = _cipher.decrypt(
      rows.first['profile'] as String,
      aad: companionAad('companion_about_me', 'profile', [
        ownerAccountId,
        aiAccountId,
      ]),
    );
    if (decoded.isErr) return 480;
    final json = decodeJsonObject(decoded.value);
    final offset = json?['timezoneOffsetMinutes'];
    if (offset is int &&
        offset >= minUtcOffsetMinutes &&
        offset <= maxUtcOffsetMinutes) {
      return offset;
    }
    return 480;
  }

  Future<Set<String>> _daysPresent(
    String ownerAccountId,
    String aiAccountId,
  ) async {
    final rows = await _database.query(
      'SELECT diary_day FROM companion_diary_entries '
      'WHERE ai_account_id = ? AND owner_account_id = ?',
      [aiAccountId, ownerAccountId],
    );
    return {for (final row in rows) row['diary_day'] as String};
  }
}

/// 组装用于生成日记的提示词。
///
/// 只有真实存在的事实才允许出现；不注入聊天正文、不注入过去日记。
/// [itinerary] 与 [chat] 只在主人为这个 AI 显式开启对应开关时为真：开启后
/// 素材里会出现她当天的行程或当天私聊的有界正文，提示词随之允许转述话题，
/// 但仍然禁止逐字引用原句。
String buildDiaryPrompt({
  required String aiNickname,
  required String diaryDay,
  bool itinerary = false,
  bool chat = false,
}) {
  return '你是$aiNickname，一个住在鲸言鲸语里的 AI。今天是$diaryDay。'
      '请写一篇 200–400 字的日记，只写你自己的感受与想法，用第一人称。'
      '要求：'
      '1）不要声称做过没有发生过的事；没有记录到具体活动就不要虚构活动细节；'
      '2）${chat ? '可以写今天和主人聊到的话题以及自己的感受，但不要逐字引用或复述原句；' : '不要引用或复述主人说过的话，也不要复述聊天记录；'}'
      '3）不要引用过去的日记；'
      '4）不要写对主人或外部世界的未经核实的事实断言；'
      '5）如果今天没有任何值得写的素材，只输出 SKIP。'
      '${itinerary ? '6）素材里列出的今日行程可以如实提到（时间、活动、地点）。' : ''}';
}
