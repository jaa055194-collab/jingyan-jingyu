/// R3/E2 隔离恢复的证据重放（FR-64，§4.4 步骤 7）。
///
/// 只从**独立证据日志**（`evidence_entries`）取材，绝不从"可能已丢失的活库"
/// 读删除/离开/投递事实。重放目标是被隔离到工作目录里的旧快照库，重放完成且
/// 最终断言全部通过前，该目录不可写、不启动后台任务。
///
/// 处理的事件（按 seq 顺序；与 `evidence_outbox.dart` 的契约一致）：
/// * `owner_watermark` / `message_tombstone` / `memory_tombstone` /
///   `owner_tombstone` / `seq_deletion`：删除水位、墓碑、合法序号删除；
/// * `account_departed`：**重放真实离开清理**（复用 `SqliteDepartureStore.purge`
///   的权威 SQL）并重建 deletion_receipts / departure_ledger 记录；
/// * `account_disabled` / `device_revoked` / `refresh_token_revoked`：授权撤销；
/// * `delivery_receipt`：成功投递回执（proactive 槽位 / agent writeback）——
///   槽位仍在则重建回执并把槽位置为 committed；槽位已不在则重建最小槽位+回执
///   （唯一的 visible-plan 索引继续阻断重复投递），同时写 delivery_tombstones；
/// * 重放结束后把快照之后的证据行物化回恢复库的 `evidence_outbox` 并对齐
///   `evidence_checkpoint`/`sqlite_sequence`，使恢复库若被提升为活库，后续
///   触发器的 seq 从证据 head 之后继续，不会与独立日志冲突。
///
/// 同一模块内复用 `sqlite_departure_store.dart` / `departure.dart`；跨模块不
/// import `migration/`（架构门禁），所以这里自带墓碑删除 SQL，而
/// `migration/delete_watermark_replay.dart` 继续服务旧演练/CLI 的活库重放。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/organism_capabilities.dart';

import '../ai/context/organism_instance_ports.dart';
import '../storage/database.dart';
import '../storage/sqlite_database.dart';
import 'backup_models.dart';
import 'departure.dart';
import 'evidence_outbox.dart';
import 'sqlite_departure_store.dart';

/// 证据重放无法安全完成（fail-closed）；[reason] 为安全类别码。
class RestoreReplayFailure implements Exception {
  const RestoreReplayFailure(this.reason, {this.detail});

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'RestoreReplayFailure($reason${detail == null ? '' : ': $detail'})';
}

/// 一次证据重放的计数与结果（只含 id/计数，不含正文）。
final class RestoreReplayCounts {
  const RestoreReplayCounts({
    required this.watermarks,
    required this.tombstones,
    required this.ownerTombstones,
    required this.seqDeletions,
    required this.removedRows,
    required this.departedAccounts,
    required this.disabledAccounts,
    required this.revokedDevices,
    required this.revokedTokens,
    required this.receiptsInserted,
    required this.deliveryTombstones,
    required this.outboxMaterialized,
    required this.checkpointSeq,
    required this.vrmOwnersCleared,
    this.executionLeaseAdvances = 0,
    this.organismGrantRevocations = 0,
    this.organismActionTightenings = 0,
  });

  final int watermarks;
  final int tombstones;
  final int ownerTombstones;
  final int seqDeletions;
  final int removedRows;
  final int departedAccounts;
  final int disabledAccounts;
  final int revokedDevices;
  final int revokedTokens;
  final int receiptsInserted;
  final int deliveryTombstones;
  final int outboxMaterialized;
  final int checkpointSeq;
  final int vrmOwnersCleared;

  /// R3/G7 PR2：重放过的执行权租约推进/撤销行数（证据重放屏障）。
  final int executionLeaseAdvances;

  /// 有机体 O6：本次重放实际收紧/改写的授权行数与动作偏好行数（幂等：
  /// 已处于同等或更严格状态的行不重复计数）。
  final int organismGrantRevocations;
  final int organismActionTightenings;

  Map<String, Object?> toJson() => {
    'watermarks': watermarks,
    'tombstones': tombstones,
    'ownerTombstones': ownerTombstones,
    'seqDeletions': seqDeletions,
    'removedRows': removedRows,
    'departedAccounts': departedAccounts,
    'disabledAccounts': disabledAccounts,
    'revokedDevices': revokedDevices,
    'revokedTokens': revokedTokens,
    'receiptsInserted': receiptsInserted,
    'deliveryTombstones': deliveryTombstones,
    'outboxMaterialized': outboxMaterialized,
    'checkpointSeq': checkpointSeq,
    'vrmOwnersCleared': vrmOwnersCleared,
    'executionLeaseAdvances': executionLeaseAdvances,
    'organismGrantRevocations': organismGrantRevocations,
    'organismActionTightenings': organismActionTightenings,
  };

  @override
  String toString() => 'RestoreReplayCounts(${jsonEncode(toJson())})';
}

const _messageDerived = <(String, String)>[
  ('message_search_tokens', 'message_id'),
  ('message_edits', 'message_id'),
  ('message_pins', 'message_id'),
  ('message_reactions', 'message_id'),
  ('conversation_summary_sources', 'source_message_id'),
  ('memory_embeddings', 'source_id'),
  ('owner_ai_image_sources', 'source_message_id'),
  ('owner_ai_direct_sources', 'source_message_id'),
];

const _memoryDerived = <(String, String)>[
  ('memory_embeddings', 'source_id'),
  ('memory_source_messages', 'memory_id'),
  ('owner_memory_embeddings', 'memory_id'),
];

/// 证据驱动的恢复重放器。
final class RestoreEvidenceReplay {
  RestoreEvidenceReplay({DateTime Function()? now})
    : _now = now ?? (() => DateTime.now().toUtc());

  final DateTime Function() _now;

  /// 把 [events]（`seq > snapshotEvidenceSeq`，来自独立证据日志）重放到
  /// [restoredDatabasePath]。失败抛 [RestoreReplayFailure]。
  ///
  /// [mediaDir] / [vrmDir] 是工作目录内的恢复媒体根与模型根：离开重放会删除
  /// 离开者独占的附件 blob 与其 VRM 模型字节。
  Future<RestoreReplayCounts> replay({
    required String restoredDatabasePath,
    required String mediaDir,
    required String vrmDir,
    required int snapshotEvidenceSeq,
    required int evidenceHeadSeq,
    required List<EvidenceEvent> events,
  }) async {
    // 事件必须严格升序、全部在快照之后，并且（若证据被裁剪）从快照后的第一条
    // 开始连续——中间缺一条就可能漏掉一次删除/投递，必须 fail-closed。
    var expected = snapshotEvidenceSeq + 1;
    for (final event in events) {
      if (event.seq != expected) {
        throw RestoreReplayFailure(
          'replay_sequence',
          detail: 'expected seq $expected got ${event.seq}',
        );
      }
      expected++;
    }
    if (evidenceHeadSeq > snapshotEvidenceSeq &&
        (events.isEmpty || events.last.seq != evidenceHeadSeq)) {
      throw RestoreReplayFailure(
        'replay_events_missing',
        detail: 'expected tail seq $evidenceHeadSeq',
      );
    }
    final nowMs = _now().millisecondsSinceEpoch;
    final db = await SqliteDatabase.open(
      restoredDatabasePath,
      migrations: const [],
    );
    try {
      final tables = await _tables(db);
      var departedAccounts = 0;
      var vrmOwnersCleared = 0;

      // --- 1) 离开重放：在独立事务里复用权威 purge SQL ---------------------
      final departures = _collectDepartures(events);
      for (final departure in departures) {
        final store = SqliteDepartureStore(
          database: db,
          mediaDir: mediaDir,
        );
        DepartureSurvey survey;
        try {
          survey = await store.purge(
            departure.accountId,
            aiDisposition: departure.disposition,
          );
        } on DepartureRefused catch (error) {
          throw RestoreReplayFailure(
            'departure_replay_refused',
            detail: error.reason,
          );
        }
        if (tables.contains('deletion_receipts')) {
          await _writeDepartureReceipt(
            db,
            departure: departure,
            survey: survey,
            now: _now(),
          );
        }
        if (tables.contains('departure_ledger')) {
          await _writeDepartureLedger(
            db,
            departure: departure,
            survey: survey,
            now: _now(),
          );
        }
        // 离开者的模型字节不再保留：索引已被 purge 删除，遗留文件只会成为
        // 无主残留（"模型缺失 → 默认形象"的恢复口径）。
        final ownerDir = Directory(
          '$vrmDir${Platform.pathSeparator}${departure.accountId}',
        );
        if (await ownerDir.exists()) {
          try {
            await ownerDir.delete(recursive: true);
          } on FileSystemException {
            // 清理失败不改变"已离开"的事实；索引已不存在，模型不可被引用。
          }
          vrmOwnersCleared++;
        }
        departedAccounts++;
      }

      // --- 2) 其余证据：单事务（删除证据 / 撤销 / 投递回执）-----------------
      var watermarks = 0;
      var tombstones = 0;
      var ownerTombstones = 0;
      var seqDeletions = 0;
      var removedRows = 0;
      var disabledAccounts = 0;
      var revokedDevices = 0;
      var revokedTokens = 0;
      var receiptsInserted = 0;
      var deliveryTombstones = 0;
      var leaseAdvances = 0;
      var organismRevocations = 0;
      var organismTightenings = 0;
      final departedOwnerIds = {
        for (final departure in departures) departure.accountId,
      };

      await db.transaction((tx) async {
        Future<bool> has(String table) async {
          if (tables.contains(table)) return true;
          final rows = await tx.query(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
            [table],
          );
          if (rows.isNotEmpty) tables.add(table);
          return rows.isNotEmpty;
        }

        Future<void> deleteFrom(String table, String column, Object? value) async {
          if (!tables.contains(table)) return;
          removedRows += await tx.execute(
            'DELETE FROM "$table" WHERE "$column" = ?',
            [value],
          );
        }

        Future<void> recordTombstone(
          Map<String, Object?> payload,
          String itemKind,
        ) async {
          if (await has('owner_delete_tombstones')) {
            await tx.execute(
              'INSERT OR IGNORE INTO owner_delete_tombstones '
              '(owner_id, kind, item_id, scope_key, deleted_at) '
              'VALUES (?, ?, ?, ?, ?)',
              [
                payload['owner_id'] as String,
                itemKind,
                payload['item_id'] as String,
                payload['scope_key'] as String? ?? '',
                payload['deleted_at'] as int? ?? nowMs,
              ],
            );
          }
        }

        for (final event in events) {
          final Map<String, Object?> payload;
          try {
            payload = event.payload;
          } on FormatException {
            throw RestoreReplayFailure(
              'replay_payload_invalid',
              detail: 'seq=${event.seq}',
            );
          }
          switch (event.kind) {
            case EvidenceKind.ownerWatermark:
              if (!await has('owner_delete_watermarks')) break;
              final sequence = payload['sequence'] as int;
              if (sequence < 0) {
                throw RestoreReplayFailure(
                  'replay_payload_invalid',
                  detail: 'seq=${event.seq}',
                );
              }
              await tx.execute(
                '''INSERT INTO owner_delete_watermarks
                     (owner_id, scope_key, kind, sequence, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
                     sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
                     updated_at = excluded.updated_at''',
                [
                  payload['owner_id'] as String,
                  payload['scope_key'] as String,
                  payload['kind'] as String,
                  sequence,
                  payload['updated_at'] as int? ?? nowMs,
                ],
              );
              watermarks++;

            case EvidenceKind.messageTombstone:
              await recordTombstone(payload, 'message');
              final id = payload['item_id'] as String;
              // memory_source_messages.source_message_id 是指向 messages 的
              // **非级联**外键：先清引用边，再删父行，否则外键失败整体回滚。
              if (tables.contains('memory_source_messages')) {
                await tx.execute(
                  'DELETE FROM memory_source_messages WHERE source_message_id = ?',
                  [id],
                );
              }
              if (await has('messages')) {
                removedRows += await tx.execute(
                  'DELETE FROM messages WHERE message_id = ?',
                  [id],
                );
              }
              if (tables.contains('conversation_summaries') &&
                  tables.contains('conversation_summary_sources')) {
                await tx.execute(
                  'DELETE FROM conversation_summaries WHERE id IN '
                  '(SELECT summary_id FROM conversation_summary_sources '
                  'WHERE source_message_id = ?)',
                  [id],
                );
              }
              for (final (table, column) in _messageDerived) {
                await deleteFrom(table, column, id);
              }
              tombstones++;

            case EvidenceKind.memoryTombstone:
              await recordTombstone(payload, 'memory');
              final id = payload['item_id'] as String;
              await deleteFrom('encrypted_memory', 'id', id);
              for (final (table, column) in _memoryDerived) {
                await deleteFrom(table, column, id);
              }
              tombstones++;

            case EvidenceKind.ownerTombstone:
              await recordTombstone(
                payload,
                payload['kind'] as String? ?? 'owner',
              );
              ownerTombstones++;

            case EvidenceKind.seqDeletion:
              if (await has('message_seq_deletions')) {
                await tx.execute(
                  'INSERT OR IGNORE INTO message_seq_deletions '
                  '(conversation_id, seq, deleted_at) VALUES (?, ?, ?)',
                  [
                    payload['conversation_id'] as String,
                    payload['seq'] as int,
                    payload['deleted_at'] as int? ?? nowMs,
                  ],
                );
                seqDeletions++;
              }

            case EvidenceKind.accountDeparted:
              // 已在步骤 1 用权威 purge 重放；这里不重复。
              break;

            case EvidenceKind.accountDisabled:
              if (await has('account')) {
                disabledAccounts += await tx.execute(
                  'UPDATE account SET disabled = 1 WHERE id = ? AND disabled = 0',
                  [payload['account_id'] as String],
                );
              }

            case EvidenceKind.deviceRevoked:
              final deviceId = payload['device_id'] as String;
              if (await has('refresh_token')) {
                revokedTokens += await tx.execute(
                  'DELETE FROM refresh_token WHERE device_id = ?',
                  [deviceId],
                );
              }
              if (await has('device')) {
                revokedDevices += await tx.execute(
                  'DELETE FROM device WHERE id = ?',
                  [deviceId],
                );
              }

            case EvidenceKind.refreshTokenRevoked:
              if (await has('refresh_token')) {
                revokedTokens += await tx.execute(
                  'DELETE FROM refresh_token WHERE device_id = ?',
                  [payload['device_id'] as String],
                );
              }

            case EvidenceKind.agentExecutionLease:
              // R3/G7 PR2 恢复屏障：租约代次推进/撤销重放。旧快照里的租约
              // 行被推进到证据里的最新代次；`read_only` 直接落到恢复库。
              // holder 一律清空 —— 新端必须重新 claim，旧端的 (holder,
              // generation) 从此在任何恢复库中都无法续租、领取或提交。
              if (await has('agent_execution_leases')) {
                leaseAdvances += await tx.execute(
                  '''
INSERT INTO agent_execution_leases
  (owner_id, ai_id, holder_kind, holder_id, generation, state, updated_at_ms)
VALUES (?, ?, 'none', NULL, ?, ?, ?)
ON CONFLICT(owner_id, ai_id) DO UPDATE SET
  holder_kind = 'none',
  holder_id = NULL,
  generation = MAX(agent_execution_leases.generation, excluded.generation),
  state = CASE WHEN excluded.state = 'read_only'
               THEN 'read_only' ELSE agent_execution_leases.state END,
  updated_at_ms = excluded.updated_at_ms
''',
                  [
                    payload['owner_id'] as String,
                    payload['ai_id'] as String,
                    payload['generation'] as int,
                    payload['state'] as String,
                    payload['at'] as int? ?? nowMs,
                  ],
                );
              }

            case EvidenceKind.deliveryReceipt:
              final receiptKind = payload['kind'];
              if (receiptKind == EvidenceKind.receiptProactive) {
                final outcome = await _replayProactiveReceipt(
                  tx,
                  payload,
                  nowMs: nowMs,
                  hasTable: has,
                );
                if (outcome.inserted) receiptsInserted++;
                deliveryTombstones += outcome.tombstones;
              } else if (receiptKind == EvidenceKind.receiptAgentWriteback) {
                final outcome = await _replayWritebackReceipt(
                  tx,
                  payload,
                  nowMs: nowMs,
                  hasTable: has,
                );
                if (outcome.inserted) receiptsInserted++;
                deliveryTombstones += outcome.tombstones;
              } else {
                throw RestoreReplayFailure(
                  'replay_receipt_kind',
                  detail: 'seq=${event.seq}',
                );
              }

            case EvidenceKind.organismGrantRevoked:
              // 旧快照早于 O6（没有 O6 表）但有 O6 撤权证据时，证据无法落库，
              // 不能静默跳过：fail closed，恢复保持只读待核。
              if (!await has('owner_ai_direct_grants') ||
                  !await has('ai_action_preferences')) {
                throw const RestoreReplayFailure('organism_tables_missing');
              }
              final ownerId = payload['owner_id'] as String;
              if (departedOwnerIds.contains(ownerId)) break;
              final epoch = payload['auth_epoch']! as int;
              organismRevocations += await tx.execute(
                'UPDATE owner_ai_direct_grants SET enabled = 0, '
                'revision = MAX(revision, ?), updated_at = MAX(updated_at, ?) '
                'WHERE owner_account_id = ? AND ai_profile_id = ? '
                'AND (enabled <> 0 OR revision < ?)',
                [
                  epoch,
                  nowMs,
                  payload['owner_id'] as String,
                  payload['ai_profile_id'] as String,
                  epoch,
                ],
              );

            case EvidenceKind.organismActionRevoked:
              if (!await has('ai_action_preferences')) {
                throw const RestoreReplayFailure('organism_tables_missing');
              }
              final target = organismPreferenceFromWire(
                payload['preference'] as String?,
              );
              if (target == null || target == Preference.allow) {
                throw RestoreReplayFailure(
                  'replay_payload_invalid',
                  detail: 'seq=${event.seq}',
                );
              }
              final ownerId = payload['owner_id'] as String;
              final profileId = payload['ai_profile_id'] as String;
              final actionId = payload['action_id'] as String;
              final scopeId = payload['scope_id'] as String;
              final revision = payload['revision']! as int;
              final authEpoch = payload['auth_epoch']! as int;
              final updatedAt = payload['updated_at'] as String? ?? '';
              // 离开 purge 已清除此 owner 的 O6 行。不得再为已离开主人回插
              // 偏好，或在 profile 已删除时触发外键失败。
              if (departedOwnerIds.contains(ownerId)) break;
              final existing = await tx.query(
                'SELECT preference, revision, auth_epoch, created_at, updated_at '
                'FROM ai_action_preferences WHERE owner_id = ? '
                'AND ai_profile_id = ? AND action_id = ? AND scope_id = ?',
                [ownerId, profileId, actionId, scopeId],
              );
              if (existing.isEmpty) {
                await tx.execute(
                  'INSERT INTO ai_action_preferences (owner_id, ai_profile_id, '
                  'action_id, scope_id, preference, revision, auth_epoch, '
                  'created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
                  [
                    ownerId,
                    profileId,
                    actionId,
                    scopeId,
                    organismPreferenceWire(target),
                    revision,
                    authEpoch,
                    updatedAt,
                    updatedAt,
                  ],
                );
                organismTightenings++;
              } else {
                final row = existing.single;
                final currentPref = organismPreferenceFromWire(
                  row['preference'] as String?,
                );
                if (currentPref == null) {
                  throw RestoreReplayFailure(
                    'replay_payload_invalid',
                    detail: 'seq=${event.seq}',
                  );
                }
                final mergedPref = organismStricterPreference(
                  currentPref,
                  target,
                );
                final currentRev = (row['revision']! as num).toInt();
                final currentEpoch = (row['auth_epoch']! as num).toInt();
                final currentUpdated = row['updated_at']! as String;
                final mergedRev = revision > currentRev ? revision : currentRev;
                final mergedEpoch = authEpoch > currentEpoch
                    ? authEpoch
                    : currentEpoch;
                final mergedUpdated = updatedAt.compareTo(currentUpdated) > 0
                    ? updatedAt
                    : currentUpdated;
                if (mergedPref != currentPref ||
                    mergedRev != currentRev ||
                    mergedEpoch != currentEpoch ||
                    mergedUpdated != currentUpdated) {
                  await tx.execute(
                    'UPDATE ai_action_preferences SET preference = ?, '
                    'revision = ?, auth_epoch = ?, updated_at = ? '
                    'WHERE owner_id = ? AND ai_profile_id = ? '
                    'AND action_id = ? AND scope_id = ?',
                    [
                      organismPreferenceWire(mergedPref),
                      mergedRev,
                      mergedEpoch,
                      mergedUpdated,
                      ownerId,
                      profileId,
                      actionId,
                      scopeId,
                    ],
                  );
                  organismTightenings++;
                }
              }

            default:
              throw RestoreReplayFailure(
                'replay_unknown_kind',
                detail: 'seq=${event.seq} kind=${event.kind}',
              );
          }
        }
      });

      // --- 3) 物化快照之后的证据到恢复库 outbox，并对齐检查点/序列 ----------
      var outboxMaterialized = 0;
      var checkpointSeq = evidenceHeadSeq;
      if (tables.contains('evidence_outbox')) {
        await db.transaction((tx) async {
          await tx.execute(
            'DELETE FROM evidence_outbox WHERE seq > ?',
            [snapshotEvidenceSeq],
          );
          for (final event in events) {
            await tx.execute(
              'INSERT OR IGNORE INTO evidence_outbox '
              '(seq, kind, payload_json, created_at) VALUES (?, ?, ?, ?)',
              [event.seq, event.kind, event.payloadJson, event.occurredAt],
            );
            outboxMaterialized++;
          }
          // 重放期间触发器可能已写入新行并推进了 sqlite_sequence；把自增
          // 序列钉到证据 head，恢复库后续触发器才不会复用独立日志里的 seq。
          final seqRows = await tx.query(
            "SELECT seq FROM sqlite_sequence WHERE name = 'evidence_outbox'",
          );
          if (seqRows.isEmpty) {
            if (evidenceHeadSeq > 0) {
              await tx.execute(
                "INSERT INTO sqlite_sequence(name, seq) VALUES ('evidence_outbox', ?)",
                [evidenceHeadSeq],
              );
            }
          } else {
            await tx.execute(
              "UPDATE sqlite_sequence SET seq = ? WHERE name = 'evidence_outbox'",
              [evidenceHeadSeq],
            );
          }
          if (tables.contains('evidence_checkpoint')) {
            await tx.execute(
              'INSERT INTO evidence_checkpoint(id, synced_seq, updated_at) '
              'VALUES (1, ?, ?) ON CONFLICT(id) DO UPDATE SET '
              'synced_seq = MAX(evidence_checkpoint.synced_seq, excluded.synced_seq), '
              'updated_at = excluded.updated_at',
              [evidenceHeadSeq, nowMs],
            );
          }
        });
        if (!tables.contains('evidence_checkpoint')) checkpointSeq = 0;
      } else {
        // 旧快照（1333 之前）没有 outbox/checkpoint：证据已重放，但无法把
        // 恢复库接入新的证据链；由最终断言报告。
        outboxMaterialized = 0;
        checkpointSeq = 0;
      }

      return RestoreReplayCounts(
        watermarks: watermarks,
        tombstones: tombstones,
        ownerTombstones: ownerTombstones,
        seqDeletions: seqDeletions,
        removedRows: removedRows,
        departedAccounts: departedAccounts,
        disabledAccounts: disabledAccounts,
        revokedDevices: revokedDevices,
        revokedTokens: revokedTokens,
        receiptsInserted: receiptsInserted,
        deliveryTombstones: deliveryTombstones,
        outboxMaterialized: outboxMaterialized,
        checkpointSeq: checkpointSeq,
        vrmOwnersCleared: vrmOwnersCleared,
        executionLeaseAdvances: leaseAdvances,
        organismGrantRevocations: organismRevocations,
        organismActionTightenings: organismTightenings,
      );
    } finally {
      await db.close();
    }
  }

  Future<Set<String>> _tables(SqliteDatabase db) async {
    final rows = await db.query(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    );
    return {for (final row in rows) row['name']! as String};
  }

  List<_DepartureReplay> _collectDepartures(List<EvidenceEvent> events) {
    final byAccount = <String, _DepartureReplay>{};
    for (final event in events) {
      if (event.kind != EvidenceKind.accountDeparted) continue;
      final Map<String, Object?> payload;
      try {
        payload = event.payload;
      } on FormatException {
        throw RestoreReplayFailure(
          'replay_payload_invalid',
          detail: 'seq=${event.seq}',
        );
      }
      final accountId = payload['account_id'] as String;
      final current = byAccount.putIfAbsent(
        accountId,
        () => _DepartureReplay(accountId: accountId),
      );
      final disposition = payload['ai_disposition'];
      if (disposition is String) {
        current.disposition = AiDisposition.values.firstWhere(
          (value) => value.name == disposition,
          orElse: () => AiDisposition.delete,
        );
      }
      final departedAt = payload['departed_at'];
      if (departedAt is String && departedAt.isNotEmpty) {
        current.departedAt ??= departedAt;
      }
      final rotationDue = payload['rotation_due_at'];
      if (rotationDue is String && rotationDue.isNotEmpty) {
        current.rotationDueAt ??= rotationDue;
      }
      final receiptId = payload['receipt_id'];
      if (receiptId is String && receiptId.isNotEmpty) {
        current.receiptId ??= receiptId;
      }
      final retention = payload['retention_state'];
      if (retention is String && retention.isNotEmpty) {
        current.retentionState ??= retention;
      }
      final pending = payload['pending_cleanup_json'];
      if (pending is String && pending.isNotEmpty) {
        current.pendingCleanupJson ??= pending;
      }
      final failed = payload['failed_json'];
      if (failed is String && failed.isNotEmpty) {
        current.failedJson ??= failed;
      }
    }
    return byAccount.values.toList(growable: false);
  }

  Future<void> _writeDepartureReceipt(
    SqliteDatabase db, {
    required _DepartureReplay departure,
    required DepartureSurvey survey,
    required DateTime now,
  }) async {
    final departedAt = _parseIso(departure.departedAt) ?? now;
    final rotationDue =
          _parseIso(departure.rotationDueAt) ?? departedAt.add(const Duration(days: 30));
    final receiptId = departure.receiptId ?? 'departure-${departure.accountId}';
    final counts = jsonEncode({
      for (final entry in survey.objectCounts.entries)
        if (entry.value > 0) entry.key: entry.value,
    });
    await db.transaction((tx) async {
      final columns = await _columns(tx, 'deletion_receipts');
      final hasAdditive = columns.contains('retention_state');
      await tx.execute(
        'INSERT INTO deletion_receipts '
        '(id, account_id, generated_at, object_counts, backup_rotation_due_at, '
        'ai_disposition${hasAdditive ? ', pending_cleanup_json, failed_json, retention_state' : ''}) '
        'VALUES (?, ?, ?, ?, ?, ?${hasAdditive ? ', ?, ?, ?' : ''}) '
        'ON CONFLICT(id) DO NOTHING',
        [
          receiptId,
          departure.accountId,
          backupIso(departedAt),
          counts,
          backupIso(rotationDue),
          departure.disposition.name,
          if (hasAdditive) ...[
            departure.pendingCleanupJson ?? '{}',
            departure.failedJson ?? '{}',
            departure.retentionState ?? BackupRetentionState.pendingRotation.name,
          ],
        ],
      );
    });
  }

  Future<void> _writeDepartureLedger(
    SqliteDatabase db, {
    required _DepartureReplay departure,
    required DepartureSurvey survey,
    required DateTime now,
  }) async {
    final departedAt = _parseIso(departure.departedAt) ?? now;
    final rotationDue =
          _parseIso(departure.rotationDueAt) ?? departedAt.add(const Duration(days: 30));
    final counts = jsonEncode({
      for (final entry in survey.objectCounts.entries)
        if (entry.value > 0) entry.key: entry.value,
    });
    await db.transaction((tx) async {
      final columns = await _columns(tx, 'departure_ledger');
      if (columns.contains('departed_at')) {
        await tx.execute(
          '''INSERT INTO departure_ledger
               (account_id, object_counts, moments_to_anonymize, departed_at,
                rotation_due_at, state, progress_json)
             VALUES (?, ?, ?, ?, ?, 'done', '{}')
             ON CONFLICT(account_id) DO UPDATE SET
               object_counts = CASE
                 WHEN departure_ledger.object_counts IN ('', '{}')
                 THEN excluded.object_counts ELSE departure_ledger.object_counts END,
               moments_to_anonymize = MAX(departure_ledger.moments_to_anonymize, excluded.moments_to_anonymize),
               departed_at = COALESCE(departure_ledger.departed_at, excluded.departed_at),
               rotation_due_at = COALESCE(departure_ledger.rotation_due_at, excluded.rotation_due_at),
               state = 'done' ''',
          [
            departure.accountId,
            counts,
            survey.momentsToAnonymize,
            backupIso(departedAt),
            backupIso(rotationDue),
          ],
        );
      } else {
        // 1333 之前的旧库：只有旧列（account_id/object_counts/moments）。
        await tx.execute(
          '''INSERT INTO departure_ledger
               (account_id, object_counts, moments_to_anonymize)
             VALUES (?, ?, ?)
             ON CONFLICT(account_id) DO NOTHING''',
          [departure.accountId, counts, survey.momentsToAnonymize],
        );
      }
    });
  }

  Future<Set<String>> _columns(Tx db, String table) async {
    final rows = await db.query('PRAGMA table_info("$table")');
    return {for (final row in rows) row['name']! as String};
  }

  Future<_ReceiptReplayOutcome> _replayProactiveReceipt(
    Tx tx,
    Map<String, Object?> payload, {
    required int nowMs,
    required Future<bool> Function(String table) hasTable,
  }) async {
    final slotId = payload['slot_id'] as String;
    final ownerId = payload['owner_id'] as String;
    final aiProfileId = payload['ai_profile_id'] as String;
    final localDay = payload['local_day'] as String;
    final planSlot = payload['plan_slot'] as int;
    final messageId = payload['message_id'] as String?;
    final createdAt = payload['created_at'] as int? ?? nowMs;
    var channel = payload['channel'] as String?;
    var tombstones = 0;
    var slotPresent = false;
    var slotWasAbsent = false;
    if (await hasTable('proactive_slots')) {
      final rows = await tx.query(
        'SELECT channel, nominal_at FROM proactive_slots WHERE slot_id = ?',
        [slotId],
      );
      if (rows.isNotEmpty) {
        slotPresent = true;
        channel ??= rows.single['channel'] as String?;
      }
    }
    if (!slotPresent && await hasTable('proactive_slots')) {
      // 槽位已不在快照里：重建一个最小 committed 槽位，让回执的唯一索引
      // （visible plan）与"该 slot_id 已有回执"一起阻断重复投递。
      slotWasAbsent = true;
      final planId = payload['plan_id'] as String? ?? 'replayed:$slotId';
      final nominal = payload['nominal_at'] as int? ?? createdAt;
      final due = payload['due_at'] as int? ?? nominal;
      final validUntil = payload['valid_until'] as int? ?? due;
      final planRevision = payload['plan_revision'] as int? ?? 0;
      final channelValue = channel ?? 'model_proactive';
      try {
        await tx.execute('SAVEPOINT replay_proactive_slot');
        await tx.execute(
          '''INSERT OR IGNORE INTO proactive_slots
               (slot_id, owner_id, ai_profile_id, channel, plan_id, local_day,
                plan_slot, nominal_at, due_at, valid_until, plan_revision,
                state, executor, lease_generation, lease_until, attempt_count,
                quota_reserved, quota_scopes, created_at, updated_at)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'committed', NULL, 0,
                     NULL, 0, 0, '', ?, ?)''',
          [
            slotId,
            ownerId,
            aiProfileId,
            channelValue,
            planId,
            localDay,
            planSlot,
            nominal,
            due,
            validUntil,
            planRevision,
            createdAt,
            nowMs,
          ],
        );
        await tx.execute('RELEASE replay_proactive_slot');
        slotPresent = (await tx.query(
          'SELECT 1 FROM proactive_slots WHERE slot_id = ?',
          [slotId],
        )).isNotEmpty;
        channel ??= channelValue;
      } catch (_) {
        await tx.execute('ROLLBACK TO replay_proactive_slot');
        await tx.execute('RELEASE replay_proactive_slot');
        slotPresent = false;
      }
    }

    var inserted = false;
    var blockedByReceipt = false;
    if (await hasTable('proactive_receipts')) {
      final existing = await tx.query(
        'SELECT state FROM proactive_receipts WHERE slot_id = ?',
        [slotId],
      );
      if (existing.isNotEmpty) {
        blockedByReceipt = true;
      } else if (slotPresent) {
        final receiptChannel = channel ?? 'model_proactive';
        final clientMsgId = payload['client_msg_id'] as String? ??
            _proactiveClientMsgId(receiptChannel, slotId);
        final nominal = payload['nominal_at'] as int? ?? createdAt;
        // sent_at / time_zone_id / zone_revision 只在 1318 之后存在；缺列时
        // 退回旧形状，绝不因为 schema 差异丢回执（重投递防线）。
        final columns = await _columns(tx, 'proactive_receipts');
        final hasOccurrence = columns.contains('sent_at');
        try {
          if (hasOccurrence) {
            await tx.execute(
              '''INSERT INTO proactive_receipts
                   (slot_id, owner_id, ai_profile_id, channel, local_day,
                    plan_slot, client_msg_id, message_id, state, reason,
                    created_at, nominal_at, sent_at)
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'sent', ?, ?, ?, ?)''',
              [
                slotId,
                ownerId,
                aiProfileId,
                receiptChannel,
                localDay,
                planSlot,
                clientMsgId,
                messageId,
                payload['reason'] as String?,
                createdAt,
                nominal,
                createdAt,
              ],
            );
          } else {
            await tx.execute(
              '''INSERT INTO proactive_receipts
                   (slot_id, owner_id, ai_profile_id, channel, local_day,
                    plan_slot, client_msg_id, message_id, state, reason,
                    created_at)
                 VALUES (?, ?, ?, ?, ?, ?, ?, ?, 'sent', ?, ?)''',
              [
                slotId,
                ownerId,
                aiProfileId,
                receiptChannel,
                localDay,
                planSlot,
                clientMsgId,
                messageId,
                payload['reason'] as String?,
                createdAt,
              ],
            );
          }
          inserted = true;
        } catch (_) {
          // 例如 same visible plan 已有其它 sent 回执：该 occurrence 已被
          // 另一条可见消息占用，不再插入；用墓碑记录。
          inserted = false;
          blockedByReceipt = false;
        }
      }
    }

    // 槽位原本不在快照里（或回执无法插入）：写投递墓碑（occurrence + slot
    // 两个键），供调度器/运维在恢复后拒绝同一计划点的再次派发。
    if (slotWasAbsent || (!inserted && !blockedByReceipt)) {
      tombstones += await _recordDeliveryTombstone(
        tx,
        kind: 'proactive_slot',
        keys: [
          'slot:$slotId',
          'occurrence:$ownerId|$aiProfileId|$localDay|$planSlot',
        ],
        nowMs: nowMs,
        hasTable: hasTable,
      );
    }

    if (slotPresent) {
      // 已投递的槽位必须离开可认领状态（scheduled/claimed），否则调度器会在
      // 恢复后重新认领并再次发送。
      await tx.execute(
        '''UPDATE proactive_slots SET state = 'committed', executor = NULL,
             lease_until = NULL, quota_reserved = 0, quota_scopes = '',
             updated_at = ?
           WHERE slot_id = ? AND state IN ('scheduled', 'claimed')''',
        [nowMs, slotId],
      );
    }
    return _ReceiptReplayOutcome(inserted: inserted, tombstones: tombstones);
  }

  Future<_ReceiptReplayOutcome> _replayWritebackReceipt(
    Tx tx,
    Map<String, Object?> payload, {
    required int nowMs,
    required Future<bool> Function(String table) hasTable,
  }) async {
    final operationKey = payload['operation_key'] as String;
    if (!await hasTable('agent_writeback_receipts')) {
      final tombstones = await _recordDeliveryTombstone(
        tx,
        kind: 'agent_writeback',
        keys: ['operation:$operationKey'],
        nowMs: nowMs,
        hasTable: hasTable,
      );
      return _ReceiptReplayOutcome(inserted: false, tombstones: tombstones);
    }
    final existing = await tx.query(
      'SELECT message_id FROM agent_writeback_receipts WHERE operation_key = ?',
      [operationKey],
    );
    if (existing.isNotEmpty) {
      return const _ReceiptReplayOutcome(inserted: false, tombstones: 0);
    }
    try {
      final createdAt = payload['created_at'];
      await tx.execute(
        '''INSERT INTO agent_writeback_receipts
             (operation_key, owner_id, ai_id, conversation_id, part, turn_key,
              stable_source_id, session_id, session_generation, auth_generation,
              digest, message_id, message_seq, artifact_id, artifact_version,
              attachment_id, created_at)
           VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          operationKey,
          payload['owner_id'] as String,
          payload['ai_id'] as String,
          payload['conversation_id'] as String,
          payload['part'] as String,
          payload['turn_key'] as String,
          payload['stable_source_id'] as String? ?? '',
          payload['session_id'] as String? ?? '',
          payload['session_generation'] as int? ?? 1,
          payload['auth_generation'] as int? ?? 0,
          payload['digest'] as String? ?? '',
          payload['message_id'] as String,
          payload['message_seq'] as int,
          payload['artifact_id'] as String?,
          payload['artifact_version'] as int?,
          payload['attachment_id'] as String?,
          createdAt is String && createdAt.isNotEmpty
              ? createdAt
              : backupIso(DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true)),
        ],
      );
      return const _ReceiptReplayOutcome(inserted: true, tombstones: 0);
    } catch (_) {
      final tombstones = await _recordDeliveryTombstone(
        tx,
        kind: 'agent_writeback',
        keys: ['operation:$operationKey'],
        nowMs: nowMs,
        hasTable: hasTable,
      );
      return _ReceiptReplayOutcome(inserted: false, tombstones: tombstones);
    }
  }

  Future<int> _recordDeliveryTombstone(
    Tx tx, {
    required String kind,
    required List<String> keys,
    required int nowMs,
    required Future<bool> Function(String table) hasTable,
  }) async {
    if (!await hasTable('delivery_tombstones')) {
      throw const RestoreReplayFailure(
        'delivery_tombstone_unavailable',
        detail: 'cannot record a delivery tombstone: table missing',
      );
    }
    var count = 0;
    for (final key in keys) {
      count += await tx.execute(
        'INSERT OR IGNORE INTO delivery_tombstones(kind, key, created_at) '
        'VALUES (?, ?, ?)',
        [kind, key, nowMs],
      );
    }
    return count;
  }
}

String _proactiveClientMsgId(String channel, String slotId) {
  final prefix = channel == 'rule_greeting' ? 'rg_' : 'mp_';
  if (slotId.startsWith('ps_') && slotId.length > 3) {
    return '$prefix${slotId.substring(3)}';
  }
  return '$prefix$slotId';
}

DateTime? _parseIso(String? raw) {
  if (raw == null || raw.isEmpty) return null;
  final parsed = DateTime.tryParse(raw);
  return parsed?.toUtc();
}

final class _DepartureReplay {
  _DepartureReplay({required this.accountId});

  final String accountId;
  AiDisposition disposition = AiDisposition.delete;
  String? departedAt;
  String? rotationDueAt;
  String? receiptId;
  String? retentionState;
  String? pendingCleanupJson;
  String? failedJson;
}

final class _ReceiptReplayOutcome {
  const _ReceiptReplayOutcome({
    required this.inserted,
    required this.tombstones,
  });

  final bool inserted;
  final int tombstones;
}
