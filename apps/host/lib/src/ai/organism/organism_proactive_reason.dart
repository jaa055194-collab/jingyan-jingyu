/// PR-4A：普通主动由头、生成准入、延迟投递重验与投递去重。
///
/// * 由头必须能说明为什么联系这个人、为什么是现在、相比上次有什么新进展；
///   仅有一条仍有效的旧记忆且没有新进展，不足以触发主动联系。
/// * 生成前与投递提交前各复验来源修订、授权代次、受众、事项状态、静默、滚动 24h
///   配额与主人限制；锁定或回退后旧稿永久失效。
/// * 生成期间失效时废弃正文、释放预占、发送配额消耗为零，已发生的模型用量如实结算；
///   同一事务内唯一占位 + 可见消息 + 投递回执 + 配额结算 + 事件 + 约定追问占位。
/// * shadow 同样执行 I6 授权校验，零生成、零投递、零配额、零正式由头生效。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'commitment_followup_projection.dart';
import 'organism_events.dart';
import 'organism_memory_models.dart';
import 'organism_memory_store.dart';
import 'organism_memory_switch.dart';

/// 普通主动由头开关：`JINGYU_ORGANISM_PROACTIVE_REASON_PROJECTION`。
enum ProactiveReasonMode { off, shadow, pilot }

/// 解析后的主动由头开关（严格匹配；缺失/非法/不匹配按 off）。
final class ProactiveReasonSwitch {
  const ProactiveReasonSwitch._(this.mode, this.ownerId, this.aiProfileId);

  static const ProactiveReasonSwitch off = ProactiveReasonSwitch._(
    ProactiveReasonMode.off,
    null,
    null,
  );

  static const ProactiveReasonSwitch shadow = ProactiveReasonSwitch._(
    ProactiveReasonMode.shadow,
    null,
    null,
  );

  factory ProactiveReasonSwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return ProactiveReasonSwitch._(
      ProactiveReasonMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  static ProactiveReasonSwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      if (!_validId(parts[1]) || !_validId(parts[2])) return off;
      return ProactiveReasonSwitch._(
        ProactiveReasonMode.pilot,
        parts[1],
        parts[2],
      );
    }
    return off;
  }

  final ProactiveReasonMode mode;
  final String? ownerId;
  final String? aiProfileId;

  ProactiveReasonMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case ProactiveReasonMode.off:
        return ProactiveReasonMode.off;
      case ProactiveReasonMode.shadow:
        return ProactiveReasonMode.shadow;
      case ProactiveReasonMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? ProactiveReasonMode.pilot
            : ProactiveReasonMode.off;
    }
  }

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}

/// 由头类型：约定追问 / 未结事项 / 有效长期记忆。
enum ProactiveReasonKind { commitmentFollowup, openItem, memory }

/// 一条可核对的主动由头（不含正文）。
final class ProactiveReason {
  const ProactiveReason({
    required this.key,
    required this.kind,
    required this.sourceDomain,
    required this.stableSourceId,
    required this.sourceRevision,
    required this.progressKey,
    required this.eligibleAt,
    required this.authEpoch,
  });

  /// 去重键：commitment 为 `commitment:<root>`；open_item/memory 为
  /// `<kind>:<id>:<progressKey>`（新进展产生新键，同一进展最多一条）。
  final String key;
  final ProactiveReasonKind kind;
  final String sourceDomain;
  final String stableSourceId;
  final int sourceRevision;
  final String progressKey;
  final DateTime eligibleAt;
  final int authEpoch;

  String get wire => switch (kind) {
    ProactiveReasonKind.commitmentFollowup => 'commitment_followup',
    ProactiveReasonKind.openItem => 'open_item',
    ProactiveReasonKind.memory => 'memory',
  };
}

/// 评估结果。
final class ProactiveReasonEvaluation {
  const ProactiveReasonEvaluation({
    required this.outcome,
    this.reason,
    this.totalCandidates = 0,
    this.eligibleCandidates = 0,
  });

  final String outcome;
  final ProactiveReason? reason;
  final int totalCandidates;
  final int eligibleCandidates;
}

/// 生成结果（正文与用量）。
final class ProactiveDraftContent {
  const ProactiveDraftContent({required this.body, required this.modelUsage});

  final String body;
  final Map<String, Object?> modelUsage;
}

/// 一次生成草稿。
final class ProactiveDraft {
  const ProactiveDraft({
    required this.reason,
    required this.content,
    required this.settingsRevision,
    required this.personaVersion,
  });

  final ProactiveReason reason;
  final ProactiveDraftContent content;
  final int settingsRevision;
  final int personaVersion;
}

/// 生成准入结果。
final class ProactiveGenerationOutcome {
  const ProactiveGenerationOutcome({
    required this.status,
    required this.reasonCode,
    this.draft,
  });

  final String status;
  final String reasonCode;
  final ProactiveDraft? draft;

  bool get allowed => status == 'generated';
}

/// 投递结果。
final class ProactiveDeliveryOutcome {
  const ProactiveDeliveryOutcome({
    required this.status,
    required this.reasonCode,
    this.attemptId,
    this.messageId,
    this.receiptId,
    this.modelUsage = const <String, Object?>{},
  });

  final String status;
  final String reasonCode;
  final String? attemptId;
  final String? messageId;
  final String? receiptId;
  final Map<String, Object?> modelUsage;

  bool get delivered => status == 'delivered';
}

/// 生成端口（真实模型效果未验证；测试用确定性替身）。
typedef ProactiveGenerator =
    Future<ProactiveDraftContent> Function(ProactiveReason reason);

/// 可见消息端口（测试用可计数替身）。
typedef ProactiveMessageSink =
    Future<String> Function({
      required String ownerId,
      required String aiProfileId,
      required String body,
      required String reasonKey,
    });

/// 投递回执端口。
typedef ProactiveReceiptSink =
    Future<String> Function({
      required String attemptId,
      required String messageId,
      required DateTime deliveredAt,
    });

/// 配额结算端口（测试用可计数/可失败替身）。
typedef ProactiveQuotaSink =
    Future<void> Function({
      required String attemptId,
      required Map<String, Object?> modelUsage,
    });

/// 普通主动由头与投递服务。
final class OrganismProactiveReasonService {
  OrganismProactiveReasonService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    ProactiveReasonSwitch? config,
    OrganismEventStore? events,
    OrganismMemoryStore? memoryStore,
    this.generator,
    this.messageSink,
    this.receiptSink,
    this.quotaSink,
  }) : _database = database,
       _clock = clock,
       config = config ?? ProactiveReasonSwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock),
       memoryStore =
           memoryStore ??
           OrganismMemoryStore(
             database: database,
             cipher: cipher,
             clock: clock,
             config: OrganismMemorySwitch.off,
           );

  final Database _database;
  final Clock _clock;
  final ProactiveReasonSwitch config;
  final OrganismEventStore events;
  final OrganismMemoryStore memoryStore;
  final ProactiveGenerator? generator;
  final ProactiveMessageSink? messageSink;
  final ProactiveReceiptSink? receiptSink;
  final ProactiveQuotaSink? quotaSink;
  DateTime get _now => _clock.now().toUtc();

  // -------------------------------------------------------------------------
  // 由头评估
  // -------------------------------------------------------------------------

  /// 评估由头：由头必须仍有效、可核对，且相比上次联系有新进展。
  Future<ProactiveReasonEvaluation> evaluateReason({
    required String ownerId,
    required String aiProfileId,
    DateTime? lastContactAt,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == ProactiveReasonMode.off) {
      return const ProactiveReasonEvaluation(outcome: 'switch_off');
    }
    final grant = await memoryStore.activeGrant(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (grant == null) {
      return const ProactiveReasonEvaluation(outcome: 'no_grant');
    }
    final now = _now;
    final last = lastContactAt ?? await _lastContactAt(ownerId, aiProfileId);
    final ledgerEvents = await events.listEvents(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final memories = await memoryStore.loadMemories(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final sources = await memoryStore.loadSources(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final tombs = await memoryStore.tombstones(ownerId: ownerId);
    final delivered = await _deliveredReasonKeys(ownerId, aiProfileId);
    final asked = await _askedRootIds(ownerId, aiProfileId);
    final collected = _collectCandidates(
      events: ledgerEvents,
      memories: memories,
      sourcesByMemory: sources,
      now: now,
      currentAuthEpoch: grant.revision,
      askedRootIds: asked,
      deliveredReasonKeys: delivered,
      tombstonedSourceKeys: tombs.sourceKeys,
    );
    final eligible = <ProactiveReason>[
      for (final candidate in collected)
        if (last == null || candidate.eligibleAt.isAfter(last)) candidate,
    ];
    if (eligible.isEmpty) {
      return ProactiveReasonEvaluation(
        outcome: collected.isEmpty ? 'no_reason' : 'no_new_progress',
        totalCandidates: collected.length,
        eligibleCandidates: 0,
      );
    }
    final reason = eligible.first;
    return ProactiveReasonEvaluation(
      outcome: mode == ProactiveReasonMode.shadow ? 'shadow' : 'allowed',
      reason: reason,
      totalCandidates: collected.length,
      eligibleCandidates: eligible.length,
    );
  }

  // -------------------------------------------------------------------------
  // 生成准入
  // -------------------------------------------------------------------------

  /// 生成准入：无合格由头/重复/静默/滚动 24h 上限/主人停止 → 零生成。
  Future<ProactiveGenerationOutcome> generate({
    required String ownerId,
    required String aiProfileId,
    required int settingsRevision,
    required int personaVersion,
    bool ownerStopped = false,
    DateTime? lastContactAt,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != ProactiveReasonMode.pilot) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'switch_off',
      );
    }
    final evaluation = await evaluateReason(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      lastContactAt: lastContactAt,
    );
    if (evaluation.outcome != 'allowed' || evaluation.reason == null) {
      return ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: evaluation.outcome,
      );
    }
    final reason = evaluation.reason!;
    final delivered = await _deliveredReasonKeys(ownerId, aiProfileId);
    if (delivered.contains(reason.key)) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'duplicate',
      );
    }
    final now = _now;
    if (isQuietHours(now)) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'quiet_hours',
      );
    }
    if (await _rolling24hDeliveredCount(ownerId, aiProfileId, now) > 0) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'recently_contacted',
      );
    }
    if (ownerStopped) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'owner_stopped',
      );
    }
    if (reason.kind == ProactiveReasonKind.commitmentFollowup) {
      final asked = await _askedRootIds(ownerId, aiProfileId);
      if (asked.contains(reason.stableSourceId)) {
        return const ProactiveGenerationOutcome(
          status: 'rejected',
          reasonCode: 'duplicate',
        );
      }
    }
    final port = generator;
    if (port == null) {
      return const ProactiveGenerationOutcome(
        status: 'rejected',
        reasonCode: 'generator_unavailable',
      );
    }
    final content = await port(reason);
    return ProactiveGenerationOutcome(
      status: 'generated',
      reasonCode: 'allowed',
      draft: ProactiveDraft(
        reason: reason,
        content: content,
        settingsRevision: settingsRevision,
        personaVersion: personaVersion,
      ),
    );
  }

  // -------------------------------------------------------------------------
  // 延迟投递重验与投递事务
  // -------------------------------------------------------------------------

  /// 延迟投递重验与单事务投递。
  Future<ProactiveDeliveryOutcome> commit({
    required String ownerId,
    required String aiProfileId,
    required ProactiveDraft draft,
    required int settingsRevision,
    required int personaVersion,
    bool ownerStopped = false,
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != ProactiveReasonMode.pilot) {
      return const ProactiveDeliveryOutcome(
        status: 'discarded',
        reasonCode: 'switch_off',
      );
    }
    final now = _now;
    final reason = draft.reason;
    final modelUsage = draft.content.modelUsage;
    final attemptId = _newAttemptId();
    try {
      return await _database.transaction<ProactiveDeliveryOutcome>((tx) async {
        final grant = await _grantInTx(tx, ownerId, aiProfileId);
        String? reasonCode;
        if (grant == null) {
          reasonCode = 'revoked';
        } else if ((await _deliveredReasonKeysInTx(
          tx,
          ownerId,
          aiProfileId,
        )).contains(reason.key)) {
          // 已投递的同一由头优先按重复处理，不被滚动窗口误报为新候选。
          reasonCode = 'duplicate';
        } else if (ownerStopped) {
          reasonCode = 'owner_stopped';
        } else if (isQuietHours(now)) {
          reasonCode = 'quiet_hours';
        } else if (settingsRevision != draft.settingsRevision) {
          reasonCode = 'settings_changed';
        } else if (personaVersion != draft.personaVersion) {
          reasonCode = 'persona_changed';
        } else if (await _rolling24hDeliveredCountInTx(
              tx,
              ownerId,
              aiProfileId,
              now,
            ) >
            0) {
          reasonCode = 'recently_contacted';
        } else {
          reasonCode = await _validateReasonInTx(
            tx,
            reason: reason,
            ownerId: ownerId,
            aiProfileId: aiProfileId,
            grantRevision: grant.revision,
            now: now,
          );
        }
        if (reasonCode != null) {
          await _insertAttemptInTx(
            tx,
            attemptId: attemptId,
            ownerId: ownerId,
            aiProfileId: aiProfileId,
            reason: reason,
            status: 'discarded',
            reasonCode: reasonCode,
            modelUsage: modelUsage,
            settingsRevision: settingsRevision,
            personaVersion: personaVersion,
            generatedAt: now,
            deliveredAt: null,
            messageId: null,
            receiptId: null,
          );
          return ProactiveDeliveryOutcome(
            status: 'discarded',
            reasonCode: reasonCode,
            attemptId: attemptId,
            modelUsage: modelUsage,
          );
        }

        await _insertAttemptInTx(
          tx,
          attemptId: attemptId,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          reason: reason,
          status: 'delivered',
          reasonCode: null,
          modelUsage: modelUsage,
          settingsRevision: settingsRevision,
          personaVersion: personaVersion,
          generatedAt: now,
          deliveredAt: now,
          messageId: null,
          receiptId: null,
        );
        final sink = messageSink;
        if (sink == null) {
          throw StateError('message sink unavailable');
        }
        final messageId = await sink(
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          body: draft.content.body,
          reasonKey: reason.key,
        );
        final receiptId =
            await (receiptSink?.call(
                  attemptId: attemptId,
                  messageId: messageId,
                  deliveredAt: now,
                ) ??
                Future.value('receipt:$attemptId'));
        await (quotaSink?.call(attemptId: attemptId, modelUsage: modelUsage) ??
            Future<void>.value());
        await tx.execute(
          'UPDATE organism_proactive_attempts SET message_id=?, receipt_id=? WHERE attempt_id=?',
          [messageId, receiptId, attemptId],
        );
        await events.recordEventInTx(
          tx,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          sourceDomain: 'proactive_reason',
          stableSourceId: 'proactive_reason:$attemptId',
          sourceRevision: 1,
          kind: 'proactive_reason.delivered',
          occurredAt: now,
          evidenceLevel: 'host_decision',
          audience: 'owner_private',
          authEpoch: grant!.revision,
          payload: <String, Object?>{
            'attemptId': attemptId,
            'messageId': messageId,
            'receiptId': receiptId,
            'reasonKey': reason.key,
            'sourceDomain': reason.sourceDomain,
            'stableSourceId': reason.stableSourceId,
            'sourceRevision': reason.sourceRevision,
            'progressKey': reason.progressKey,
            'deliveredAt': now.toIso8601String(),
          },
        );
        if (reason.kind == ProactiveReasonKind.commitmentFollowup) {
          await tx.execute(
            '''INSERT INTO organism_commitment_followups
(root_commitment_id, owner_id, ai_profile_id, schedule_generation, schedule_id, slot_id, message_id, asked_at)
VALUES (?, ?, ?, ?, ?, NULL, ?, ?)''',
            [
              reason.stableSourceId,
              ownerId,
              aiProfileId,
              reason.sourceRevision,
              '${reason.stableSourceId}-g${reason.sourceRevision}',
              messageId,
              now.toIso8601String(),
            ],
          );
        }
        return ProactiveDeliveryOutcome(
          status: 'delivered',
          reasonCode: 'allowed',
          attemptId: attemptId,
          messageId: messageId,
          receiptId: receiptId,
          modelUsage: modelUsage,
        );
      });
    } on Object catch (error) {
      // 唯一占位/约束冲突：第二名槽位不得重复投递；事务已回滚。
      final text = error.toString();
      if (text.contains('UNIQUE') ||
          text.contains('unique') ||
          text.contains('constraint')) {
        return ProactiveDeliveryOutcome(
          status: 'duplicate',
          reasonCode: 'duplicate',
          modelUsage: modelUsage,
        );
      }
      return ProactiveDeliveryOutcome(
        status: 'failed',
        reasonCode: text.length > 120 ? text.substring(0, 120) : text,
        modelUsage: modelUsage,
      );
    }
  }

  /// 投递回执（幂等；同一 attempt+receiptId 只记一次）。
  Future<String> recordReceipt({
    required String attemptId,
    required String receiptId,
    required String kind,
    DateTime? receivedAt,
  }) async {
    final existing = await _database.query(
      'SELECT 1 FROM organism_proactive_receipts WHERE attempt_id=? AND receipt_id=?',
      [attemptId, receiptId],
    );
    if (existing.isNotEmpty) return 'duplicate';
    await _database.execute(
      '''INSERT INTO organism_proactive_receipts (attempt_id, receipt_id, kind, received_at)
VALUES (?, ?, ?, ?)''',
      [attemptId, receiptId, kind, (receivedAt ?? _now).toIso8601String()],
    );
    return 'recorded';
  }

  // -------------------------------------------------------------------------
  // 查询辅助
  // -------------------------------------------------------------------------

  /// 滚动 24h 普通主动投递数（默认每 AI 最多一条）。
  Future<int> rolling24hDeliveredCount({
    required String ownerId,
    required String aiProfileId,
  }) => _rolling24hDeliveredCount(ownerId, aiProfileId, _now);

  /// 上次成功主动联系时间（无则为 null）。
  Future<DateTime?> lastContactAt({
    required String ownerId,
    required String aiProfileId,
  }) => _lastContactAt(ownerId, aiProfileId);

  /// 已投递的 reason_key 集合（重复由头判定）。
  Future<Set<String>> deliveredReasonKeys({
    required String ownerId,
    required String aiProfileId,
  }) => _deliveredReasonKeys(ownerId, aiProfileId);

  /// 尝试审计（含 discarded）。
  Future<List<Map<String, Object?>>> attemptsFor({
    required String ownerId,
    required String aiProfileId,
  }) => _database.query(
    'SELECT * FROM organism_proactive_attempts WHERE owner_id=? AND ai_profile_id=? ORDER BY generated_at, attempt_id',
    [ownerId, aiProfileId],
  );

  /// 某次尝试的回执。
  Future<List<Map<String, Object?>>> receiptsFor(String attemptId) =>
      _database.query(
        'SELECT * FROM organism_proactive_receipts WHERE attempt_id=?',
        [attemptId],
      );

  // -------------------------------------------------------------------------
  // 内部
  // -------------------------------------------------------------------------

  static String _newAttemptId() {
    final random = Random.secure();
    final bytes = List<int>.generate(12, (_) => random.nextInt(256));
    return 'pa_${base64UrlEncode(bytes)}';
  }

  static bool isQuietHours(DateTime now) {
    final local = now.toUtc().add(const Duration(minutes: 480));
    return local.hour >= 23 || local.hour < 8;
  }

  List<ProactiveReason> _collectCandidates({
    required List<OrganismEvent> events,
    required List<LongTermMemory> memories,
    required Map<String, List<MemorySourceRef>> sourcesByMemory,
    required DateTime now,
    required int currentAuthEpoch,
    required Set<String> askedRootIds,
    required Set<String> deliveredReasonKeys,
    required Set<String> tombstonedSourceKeys,
  }) {
    final out = <ProactiveReason>[];
    // 1) 约定追问候选（沿用 PR-1 的锚点/已问/失效语义）。
    for (final fact in replayCommitmentFacts(
      events.where(
        (event) =>
            event.sourceDomain == OrganismCommitmentEvents.companionDomain &&
            event.audience == 'owner_private' &&
            event.authEpoch == currentAuthEpoch,
      ),
    )) {
      if (fact.status != 'confirmed') continue;
      if (fact.scheduleGeneration < 1) continue;
      if (fact.anchorAt.toUtc().isAfter(now)) continue;
      if (askedRootIds.contains(fact.rootCommitmentId)) continue;
      if (deliveredReasonKeys.contains('commitment:${fact.rootCommitmentId}')) {
        continue;
      }
      if (tombstonedSourceKeys.contains(
            memorySourceTombstoneKey('commitment', fact.rootCommitmentId),
          ) ||
          tombstonedSourceKeys.contains(
            memorySourceTombstoneKey(
              'commitment',
              '${fact.rootCommitmentId}:g${fact.scheduleGeneration}',
            ),
          )) {
        continue;
      }
      out.add(
        ProactiveReason(
          key: 'commitment:${fact.rootCommitmentId}',
          kind: ProactiveReasonKind.commitmentFollowup,
          sourceDomain: 'commitment',
          stableSourceId: fact.rootCommitmentId,
          sourceRevision: fact.scheduleGeneration,
          progressKey: 'g${fact.scheduleGeneration}',
          eligibleAt: fact.anchorAt.toUtc(),
          authEpoch: currentAuthEpoch,
        ),
      );
    }
    // 2) 注意力未结事项（continue/defer 且有真实进度）。
    final latestByAction = <String, OrganismEvent>{};
    for (final event in events) {
      if (event.sourceDomain != 'attention') continue;
      if (event.kind != 'attention.owner_reply') continue;
      if (event.audience != 'owner_private') continue;
      if (event.authEpoch != currentAuthEpoch) continue;
      final actionId = event.payload['actionId'] as String?;
      if (actionId == null || actionId.isEmpty) continue;
      final existing = latestByAction[actionId];
      if (existing == null || event.instanceSeq > existing.instanceSeq) {
        latestByAction[actionId] = event;
      }
    }
    for (final entry in latestByAction.entries) {
      final event = entry.value;
      final p = event.payload;
      final choice = p['choice'] as String?;
      if (choice != 'continue' && choice != 'defer') continue;
      final actionId = entry.key;
      if (deliveredReasonKeys.any(
        (key) => key.startsWith('attention:$actionId:'),
      )) {
        continue;
      }
      final version = p['activityVersion'] as int? ?? 0;
      final decidedAt =
          DateTime.tryParse(
            p['decidedAt'] as String? ?? event.occurredAt,
          )?.toUtc() ??
          DateTime.utc(1970);
      out.add(
        ProactiveReason(
          key:
              'attention:$actionId:v$version:${decidedAt.microsecondsSinceEpoch}',
          kind: ProactiveReasonKind.openItem,
          sourceDomain: 'attention',
          stableSourceId: actionId,
          sourceRevision: version,
          progressKey: 'v$version',
          eligibleAt: decidedAt,
          authEpoch: currentAuthEpoch,
        ),
      );
    }
    // 3) 有效长期记忆（只有新进展才有意义）。
    for (final memory in memories) {
      if (memory.status != OrganismMemoryStatus.active) continue;
      if (memory.kind == MemoryKind.relationship ||
          memory.kind == MemoryKind.preference) {
        continue;
      }
      if (memory.authEpoch != currentAuthEpoch) continue;
      if (tombsContain(
        tombstonedSourceKeys,
        memorySourceTombstoneKey('memory', memory.id),
      )) {
        continue;
      }
      final validSources = validSourcesFor(
        memory: memory,
        sources: sourcesByMemory[memory.id] ?? const <MemorySourceRef>[],
        ownerId: memory.ownerId,
        aiProfileId: memory.aiProfileId,
        currentAuthEpoch: currentAuthEpoch,
        tombstonedSourceKeys: tombstonedSourceKeys,
      );
      if (validSources.isEmpty) continue;
      if (!memory.isValidAt(now)) continue;
      final progressAt = memory.updatedAt;
      final key =
          'memory:${memory.id}:r${memory.revision}:${progressAt.microsecondsSinceEpoch}';
      if (deliveredReasonKeys.contains(key)) continue;
      out.add(
        ProactiveReason(
          key: key,
          kind: ProactiveReasonKind.memory,
          sourceDomain: 'memory',
          stableSourceId: memory.id,
          sourceRevision: memory.revision,
          progressKey: 'r${memory.revision}',
          eligibleAt: progressAt,
          authEpoch: currentAuthEpoch,
        ),
      );
    }
    out.sort((a, b) {
      final byEligible = a.eligibleAt.compareTo(b.eligibleAt);
      if (byEligible != 0) return byEligible;
      return a.key.compareTo(b.key);
    });
    return out;
  }

  bool tombsContain(Set<String> sourceKeys, String key) =>
      sourceKeys.contains(key) || sourceKeys.contains('source:$key');

  Future<String?> _validateReasonInTx(
    Tx tx, {
    required ProactiveReason reason,
    required String ownerId,
    required String aiProfileId,
    required int grantRevision,
    required DateTime now,
  }) async {
    switch (reason.kind) {
      case ProactiveReasonKind.commitmentFollowup:
        final aiAccount = await _aiAccountId(tx, aiProfileId);
        if (aiAccount == null) return 'instance_mismatch';
        final rows = await tx.query(
          'SELECT status, schedule_generation FROM companion_commitments WHERE id=? AND owner_account_id=? AND ai_account_id=?',
          [reason.stableSourceId, ownerId, aiAccount],
        );
        if (rows.isEmpty) return 'source_withdrawn';
        final row = rows.single;
        if (row['status'] != 'confirmed') {
          return row['status'] == 'completed' ? 'completed' : 'cancelled';
        }
        if (row['schedule_generation'] != reason.sourceRevision) {
          return 'rescheduled';
        }
        final asked = await tx.query(
          'SELECT 1 FROM organism_commitment_followups WHERE root_commitment_id=?',
          [reason.stableSourceId],
        );
        if (asked.isNotEmpty) return 'duplicate';
        final tombstoned = await deleteWatermarkTombstonedIdsInTx(
          tx,
          ownerId: ownerId,
          kind: DeleteWatermarkKind.memory,
        );
        if (tombstoned.contains(
              memorySourceTombstoneKey('commitment', reason.stableSourceId),
            ) ||
            tombstoned.contains(
              memorySourceTombstoneKey(
                'commitment',
                '${reason.stableSourceId}:g${reason.sourceRevision}',
              ),
            )) {
          return 'source_deleted';
        }
        return null;
      case ProactiveReasonKind.openItem:
        final rows = await tx.query(
          '''SELECT payload FROM organism_events WHERE owner_id=? AND ai_profile_id=?
AND source_domain='attention' AND kind='attention.owner_reply'
ORDER BY instance_seq DESC, id DESC''',
          [ownerId, aiProfileId],
        );
        for (final row in rows) {
          final payload = (jsonDecode(row['payload']! as String) as Map)
              .cast<String, Object?>();
          if (payload['actionId'] != reason.stableSourceId) continue;
          final choice = payload['choice'] as String?;
          if (choice != 'continue' && choice != 'defer') return 'abandoned';
          if (payload['activityVersion'] != reason.sourceRevision) {
            return 'superseded';
          }
          return null;
        }
        return 'source_withdrawn';
      case ProactiveReasonKind.memory:
        final rows = await tx.query(
          'SELECT status, revision, auth_epoch FROM organism_memories WHERE owner_id=? AND ai_profile_id=? AND id=?',
          [ownerId, aiProfileId, reason.stableSourceId],
        );
        if (rows.isEmpty) return 'source_withdrawn';
        final row = rows.single;
        if (row['status'] != 'active') return 'superseded';
        if (row['auth_epoch'] != grantRevision) return 'revoked';
        if (row['revision'] != reason.sourceRevision) return 'superseded';
        final tombstoned = await deleteWatermarkTombstonedIdsInTx(
          tx,
          ownerId: ownerId,
          kind: DeleteWatermarkKind.memory,
        );
        if (tombstoned.contains(reason.stableSourceId)) return 'source_deleted';
        final sources = await tx.query(
          'SELECT * FROM organism_memory_sources WHERE memory_id=?',
          [reason.stableSourceId],
        );
        final hasValid = sources.any(
          (s) =>
              s['state'] == 'valid' &&
              s['audience'] == 'owner_private' &&
              s['auth_epoch'] == grantRevision &&
              !tombstoned.contains(
                memorySourceTombstoneKey(
                  s['source_domain']! as String,
                  s['stable_source_id']! as String,
                ),
              ),
        );
        if (!hasValid) return 'source_withdrawn';
        return null;
    }
  }

  Future<String?> _aiAccountId(Tx tx, String aiProfileId) async {
    final rows = await tx.query(
      'SELECT account_id FROM ai_profile WHERE id=?',
      [aiProfileId],
    );
    return rows.isEmpty ? null : rows.single['account_id'] as String?;
  }

  Future<({int revision, String? conversationId})?> _grantInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      '''
SELECT g.revision AS revision, g.conversation_id AS conversation_id
FROM owner_ai_direct_grants g
JOIN direct_conversations d ON d.id=g.conversation_id
 AND ((d.account_low=g.owner_account_id AND d.account_high=g.ai_account_id)
   OR (d.account_high=g.owner_account_id AND d.account_low=g.ai_account_id))
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=? AND g.enabled=1''',
      [ownerId, aiProfileId],
    );
    if (rows.length != 1) return null;
    return (
      revision: rows.single['revision'] as int? ?? 0,
      conversationId: rows.single['conversation_id'] as String?,
    );
  }

  Future<void> _insertAttemptInTx(
    Tx tx, {
    required String attemptId,
    required String ownerId,
    required String aiProfileId,
    required ProactiveReason reason,
    required String status,
    required String? reasonCode,
    required Map<String, Object?> modelUsage,
    required int settingsRevision,
    required int personaVersion,
    required DateTime generatedAt,
    required DateTime? deliveredAt,
    required String? messageId,
    required String? receiptId,
  }) async {
    await tx.execute(
      '''INSERT INTO organism_proactive_attempts
(attempt_id, owner_id, ai_profile_id, kind, reason_key, source_domain,
 stable_source_id, source_revision, auth_epoch, status, message_id, reason_code,
 settings_revision, persona_version, model_usage_json, generated_at, delivered_at, receipt_id)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
      [
        attemptId,
        ownerId,
        aiProfileId,
        reason.wire,
        reason.key,
        reason.sourceDomain,
        reason.stableSourceId,
        reason.sourceRevision,
        reason.authEpoch,
        status,
        messageId,
        reasonCode,
        settingsRevision,
        personaVersion,
        jsonEncode(modelUsage),
        generatedAt.toIso8601String(),
        deliveredAt?.toIso8601String(),
        receiptId,
      ],
    );
  }

  Future<DateTime?> _lastContactAt(String ownerId, String aiProfileId) async {
    final rows = await _database.query(
      'SELECT MAX(delivered_at) AS latest FROM organism_proactive_attempts '
      'WHERE owner_id=? AND ai_profile_id=? AND status=\'delivered\'',
      [ownerId, aiProfileId],
    );
    final latest = rows.single['latest'] as String?;
    return latest == null ? null : DateTime.tryParse(latest)?.toUtc();
  }

  Future<Set<String>> _deliveredReasonKeys(
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await _database.query(
      'SELECT reason_key FROM organism_proactive_attempts WHERE owner_id=? AND ai_profile_id=? AND status=\'delivered\'',
      [ownerId, aiProfileId],
    );
    return <String>{for (final row in rows) row['reason_key']! as String};
  }

  Future<Set<String>> _deliveredReasonKeysInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(
      'SELECT reason_key FROM organism_proactive_attempts WHERE owner_id=? AND ai_profile_id=? AND status=\'delivered\'',
      [ownerId, aiProfileId],
    );
    return <String>{for (final row in rows) row['reason_key']! as String};
  }

  Future<int> _rolling24hDeliveredCount(
    String ownerId,
    String aiProfileId,
    DateTime now,
  ) async {
    final rows = await _database.query(
      'SELECT COUNT(*) AS c FROM organism_proactive_attempts WHERE owner_id=? AND ai_profile_id=? AND status=\'delivered\' AND delivered_at >= ?',
      [
        ownerId,
        aiProfileId,
        now.subtract(const Duration(hours: 24)).toIso8601String(),
      ],
    );
    return rows.single['c'] as int? ?? 0;
  }

  Future<int> _rolling24hDeliveredCountInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    DateTime now,
  ) async {
    final rows = await tx.query(
      'SELECT COUNT(*) AS c FROM organism_proactive_attempts WHERE owner_id=? AND ai_profile_id=? AND status=\'delivered\' AND delivered_at >= ?',
      [
        ownerId,
        aiProfileId,
        now.subtract(const Duration(hours: 24)).toIso8601String(),
      ],
    );
    return rows.single['c'] as int? ?? 0;
  }

  Future<Set<String>> _askedRootIds(String ownerId, String aiProfileId) async {
    final rows = await _database.query(
      'SELECT root_commitment_id FROM organism_commitment_followups WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    );
    return <String>{
      for (final row in rows) row['root_commitment_id']! as String,
    };
  }
}
