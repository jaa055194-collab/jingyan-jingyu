/// 636: replay the live deletion watermarks onto a restored snapshot **before**
/// it is published, so a backup can never resurrect content that was deleted
/// after the backup was taken.
///
/// A live host without the watermark tables simply has no watermarks to replay
/// (equivalent to a fresh install) and must never block a legal drill/import;
/// fail-closed is reserved for unreadable/unverifiable data, which sqlite
/// throws on below.
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

final class DeleteWatermarkReplayResult {
  const DeleteWatermarkReplayResult({
    required this.watermarks,
    required this.tombstones,
    required this.removedRows,
  });

  final int watermarks;
  final int tombstones;
  final int removedRows;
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
];

bool _hasTable(sqlite3.Database db, String name) =>
    db
        .select(
          "SELECT name FROM sqlite_master WHERE type='table' AND name=?",
          [name],
        )
        .isNotEmpty;

Future<DeleteWatermarkReplayResult> replayLiveDeleteWatermarks({
  required String liveDatabasePath,
  required String restoredDatabasePath,
}) async {
  if (!File(liveDatabasePath).existsSync()) {
    // Fresh install: there is no live deletion history to protect against.
    return const DeleteWatermarkReplayResult(
      watermarks: 0,
      tombstones: 0,
      removedRows: 0,
    );
  }
  final live = sqlite3.sqlite3.open(
    liveDatabasePath,
    mode: sqlite3.OpenMode.readOnly,
  );
  final restored = sqlite3.sqlite3.open(restoredDatabasePath);
  try {
    // A live host without the watermark tables simply has no watermarks to
    // replay (equivalent to a fresh install) — that must never block a legal
    // drill/import. Fail-closed is reserved for *unreadable/unverifiable* data,
    // which sqlite throws on below.
    if (!_hasTable(live, 'owner_delete_watermarks') ||
        !_hasTable(live, 'owner_delete_tombstones')) {
      return const DeleteWatermarkReplayResult(
        watermarks: 0,
        tombstones: 0,
        removedRows: 0,
      );
    }
    // A restored snapshot without the watermark tables still gets the deletions
    // applied; only the watermark bookkeeping is skipped (the host recreates the
    // schema through migration 636 on startup).
    final canWriteWatermarks =
        _hasTable(restored, 'owner_delete_watermarks') &&
        _hasTable(restored, 'owner_delete_tombstones');
    final watermarkRows = live.select(
      'SELECT owner_id, scope_key, kind, sequence FROM owner_delete_watermarks',
    );
    final tombstoneRows = _hasTable(live, 'owner_delete_tombstones')
        ? live.select(
            'SELECT owner_id, kind, item_id, scope_key FROM '
            'owner_delete_tombstones',
          )
        : const <sqlite3.Row>[];
    // P1-01：按 id 删除的消息还要带上"这些序号是合法删除"的证据，否则恢复后
    // 的会话会重新出现无法解释的序号缺口（差集与导出都会判损坏）。
    final seqDeletionRows = _hasTable(live, 'message_seq_deletions')
        ? live.select(
            'SELECT conversation_id, seq, deleted_at FROM message_seq_deletions',
          )
        : const <sqlite3.Row>[];
    final canWriteSeqDeletions = _hasTable(restored, 'message_seq_deletions');
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    var removed = 0;
    restored.execute('BEGIN IMMEDIATE');
    try {
      if (canWriteWatermarks) {
        for (final row in watermarkRows) {
          restored.execute(
            '''INSERT INTO owner_delete_watermarks
                 (owner_id, scope_key, kind, sequence, updated_at)
               VALUES (?, ?, ?, ?, ?)
               ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
                 sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
                 updated_at = excluded.updated_at''',
            [
              row['owner_id'],
              row['scope_key'],
              row['kind'],
              row['sequence'],
              now,
            ],
          );
        }
        for (final row in tombstoneRows) {
          restored.execute(
            '''INSERT OR IGNORE INTO owner_delete_tombstones
                 (owner_id, kind, item_id, scope_key, deleted_at)
               VALUES (?, ?, ?, ?, ?)''',
            [
              row['owner_id'],
              row['kind'],
              row['item_id'],
              row['scope_key'],
              now,
            ],
          );
        }
      }
      if (canWriteSeqDeletions) {
        for (final row in seqDeletionRows) {
          restored.execute(
            '''INSERT OR IGNORE INTO message_seq_deletions
                 (conversation_id, seq, deleted_at)
               VALUES (?, ?, ?)''',
            [row['conversation_id'], row['seq'], row['deleted_at'] ?? now],
          );
        }
      }
      void deleteFrom(String table, String column, Object? value) {
        if (!_hasTable(restored, table)) return;
        restored.execute(
          'DELETE FROM "$table" WHERE "$column" = ?',
          [value],
        );
        removed +=
            restored.select('SELECT changes() AS c').first['c']! as int;
      }

      for (final row in tombstoneRows) {
        final kind = row['kind'] as String;
        final id = row['item_id'] as String;
        if (kind == 'message') {
          deleteFrom('messages', 'message_id', id);
          if (_hasTable(restored, 'conversation_summaries') &&
              _hasTable(restored, 'conversation_summary_sources')) {
            restored.execute(
              'DELETE FROM conversation_summaries WHERE id IN '
              '(SELECT summary_id FROM conversation_summary_sources '
              'WHERE source_message_id = ?)',
              [id],
            );
          }
          for (final (table, column) in _messageDerived) {
            deleteFrom(table, column, id);
          }
        } else if (kind == 'memory') {
          deleteFrom('encrypted_memory', 'id', id);
          for (final (table, column) in _memoryDerived) {
            deleteFrom(table, column, id);
          }
        }
      }
      restored.execute('COMMIT');
    } catch (_) {
      restored.execute('ROLLBACK');
      rethrow;
    }
    return DeleteWatermarkReplayResult(
      watermarks: watermarkRows.length,
      tombstones: tombstoneRows.length,
      removedRows: removed,
    );
  } finally {
    live.close();
    restored.close();
  }
}

// ---------------------------------------------------------------------------
// R3/E2（FR-64）：来源无关的证据重放核心（独立证据日志 → 恢复库）
// ---------------------------------------------------------------------------
//
// 备份恢复的权威重放实现在 `lifecycle/restore_replay.dart`（需要同模块的
// `SqliteDepartureStore.purge` 与证据链物化；架构门禁禁止 lifecycle→migration
// 新边）。本文件提供**同语义的来源无关核心**供演练 CLI（`age_sqlite_recovery`
// 的 `snapshot-verify`）与旧活库路径复用：删除水位/墓碑/序号删除、账号停用、
// 设备/刷新令牌撤销、成功投递回执（proactive 槽位 + agent writeback）与恢复库
// 证据链对齐。`account_departed` 需要真实 purge，由调用方通过 `replayDeparture`
// 回调提供（缺回调时 fail-closed，绝不静默跳过离开）。

/// 一条证据事件（与 `lifecycle/evidence_outbox.dart` 的 kind/payload 契约一致）。
final class EvidenceReplayEvent {
  const EvidenceReplayEvent({
    required this.seq,
    required this.kind,
    required this.payloadJson,
    required this.occurredAt,
  });

  final int seq;
  final String kind;
  final String payloadJson;
  final int occurredAt;

  Map<String, Object?> get payload {
    final decoded = jsonDecode(payloadJson);
    if (decoded is! Map) {
      throw const EvidenceReplayException('replay_payload_invalid');
    }
    return decoded.cast<String, Object?>();
  }
}

/// 证据源：`readAfter(afterSeq)` 返回 `seq > afterSeq` 的事件（升序）。
abstract interface class EvidenceSource {
  Future<List<EvidenceReplayEvent>> readAfter(int afterSeq);
}

/// 列表证据源（CLI 从 `evidence.sqlite` 读出后传入；测试直接构造）。
final class ListEvidenceSource implements EvidenceSource {
  ListEvidenceSource(this.events);

  final List<EvidenceReplayEvent> events;

  @override
  Future<List<EvidenceReplayEvent>> readAfter(int afterSeq) async => [
    for (final event in events)
      if (event.seq > afterSeq) event,
  ];
}

/// 证据重放无法安全完成（安全类别码）。
class EvidenceReplayException implements Exception {
  const EvidenceReplayException(this.reason, {this.detail});

  final String reason;
  final String? detail;

  @override
  String toString() =>
      'EvidenceReplayException($reason${detail == null ? '' : ': $detail'})';
}

/// 证据重放的计数结果（只含 id/计数）。
final class EvidenceReplayOutcome {
  const EvidenceReplayOutcome({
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
  };
}

/// 把独立证据（`seq > snapshotEvidenceSeq`）重放到恢复库；返回计数。
///
/// 顺序：先对每个 `account_departed` 调用 [replayDeparture]（真实 purge，
/// 必须用与 T1 相同的 ai_disposition），再在一个事务里应用其余事件并把
/// 快照之后的证据物化回 `evidence_outbox`、对齐 `evidence_checkpoint` 与
/// `sqlite_sequence`。重复调用幂等（resume 安全）。
Future<EvidenceReplayOutcome> replayDeleteEvidence({
  required EvidenceSource source,
  required String restoredDatabasePath,
  required int snapshotEvidenceSeq,
  required int evidenceHeadSeq,
  int? nowMillis,
  Future<void> Function(String accountId, String aiDisposition)?
  replayDeparture,
}) async {
  final events = await source.readAfter(snapshotEvidenceSeq);
  var expected = snapshotEvidenceSeq + 1;
  for (final event in events) {
    if (event.seq != expected) {
      throw EvidenceReplayException(
        'replay_sequence',
        detail: 'expected seq $expected got ${event.seq}',
      );
    }
    expected++;
  }
  if (evidenceHeadSeq > snapshotEvidenceSeq && events.isEmpty) {
    throw const EvidenceReplayException('replay_events_missing');
  }
  final now = nowMillis ?? DateTime.now().toUtc().millisecondsSinceEpoch;
  final departures = <String, String>{};
  for (final event in events) {
    if (event.kind != 'account_departed') continue;
    final payload = event.payload;
    final accountId = payload['account_id'] as String;
    final disposition = payload['ai_disposition'] as String?;
    if (disposition != null) {
      departures[accountId] = disposition;
    } else {
      departures.putIfAbsent(accountId, () => 'delete');
    }
  }
  if (departures.isNotEmpty) {
    final purge = replayDeparture;
    if (purge == null) {
      throw const EvidenceReplayException(
        'departure_replay_required',
        detail: 'account_departed evidence present but no replayDeparture',
      );
    }
    for (final entry in departures.entries) {
      await purge(entry.key, entry.value);
    }
  }
  final db = sqlite3.sqlite3.open(restoredDatabasePath);
  try {
    db.execute('PRAGMA busy_timeout=5000');
    db.execute('PRAGMA foreign_keys=ON');
    db.execute('BEGIN IMMEDIATE');
    try {
      final tables = _tableNames(db);
      bool has(String table) => tables.contains(table);
      final removedRows = <int>[0];
      void deleteFrom(String table, String column, Object? value) {
        if (!has(table)) return;
        db.execute('DELETE FROM "$table" WHERE "$column" = ?', [value]);
        removedRows[0] += db.updatedRows;
      }

      var watermarks = 0;
      var tombstones = 0;
      var ownerTombstones = 0;
      var seqDeletions = 0;
      var disabledAccounts = 0;
      var revokedDevices = 0;
      var revokedTokens = 0;
      var receiptsInserted = 0;
      var deliveryTombstones = 0;

      for (final event in events) {
        final payload = event.payload;
        switch (event.kind) {
          case 'owner_watermark':
            if (has('owner_delete_watermarks')) {
              db.execute(
                '''INSERT INTO owner_delete_watermarks
                     (owner_id, scope_key, kind, sequence, updated_at)
                   VALUES (?, ?, ?, ?, ?)
                   ON CONFLICT(owner_id, scope_key, kind) DO UPDATE SET
                     sequence = MAX(owner_delete_watermarks.sequence, excluded.sequence),
                     updated_at = excluded.updated_at''',
                [
                  payload['owner_id'],
                  payload['scope_key'],
                  payload['kind'],
                  payload['sequence'],
                  payload['updated_at'] ?? now,
                ],
              );
              watermarks++;
            }
          case 'message_tombstone':
            if (has('owner_delete_tombstones')) {
              db.execute(
                'INSERT OR IGNORE INTO owner_delete_tombstones '
                '(owner_id, kind, item_id, scope_key, deleted_at) '
                'VALUES (?, ?, ?, ?, ?)',
                [
                  payload['owner_id'],
                  'message',
                  payload['item_id'],
                  payload['scope_key'] ?? '',
                  payload['deleted_at'] ?? now,
                ],
              );
            }
            final id = payload['item_id'] as String;
            if (has('memory_source_messages')) {
              db.execute(
                'DELETE FROM memory_source_messages WHERE source_message_id = ?',
                [id],
              );
            }
            if (has('messages')) {
              db.execute('DELETE FROM messages WHERE message_id = ?', [id]);
              removedRows[0] += db.updatedRows;
            }
            if (has('conversation_summaries') &&
                has('conversation_summary_sources')) {
              db.execute(
                'DELETE FROM conversation_summaries WHERE id IN '
                '(SELECT summary_id FROM conversation_summary_sources '
                'WHERE source_message_id = ?)',
                [id],
              );
            }
            for (final (table, column) in _messageDerived) {
              deleteFrom(table, column, id);
            }
            tombstones++;
          case 'memory_tombstone':
            if (has('owner_delete_tombstones')) {
              db.execute(
                'INSERT OR IGNORE INTO owner_delete_tombstones '
                '(owner_id, kind, item_id, scope_key, deleted_at) '
                'VALUES (?, ?, ?, ?, ?)',
                [
                  payload['owner_id'],
                  'memory',
                  payload['item_id'],
                  payload['scope_key'] ?? '',
                  payload['deleted_at'] ?? now,
                ],
              );
            }
            final id = payload['item_id'] as String;
            deleteFrom('encrypted_memory', 'id', id);
            for (final (table, column) in _memoryDerived) {
              deleteFrom(table, column, id);
            }
            tombstones++;
          case 'owner_tombstone':
            if (has('owner_delete_tombstones')) {
              db.execute(
                'INSERT OR IGNORE INTO owner_delete_tombstones '
                '(owner_id, kind, item_id, scope_key, deleted_at) '
                'VALUES (?, ?, ?, ?, ?)',
                [
                  payload['owner_id'],
                  payload['kind'] ?? 'owner',
                  payload['item_id'],
                  payload['scope_key'] ?? '',
                  payload['deleted_at'] ?? now,
                ],
              );
              ownerTombstones++;
            }
          case 'seq_deletion':
            if (has('message_seq_deletions')) {
              db.execute(
                'INSERT OR IGNORE INTO message_seq_deletions '
                '(conversation_id, seq, deleted_at) VALUES (?, ?, ?)',
                [
                  payload['conversation_id'],
                  payload['seq'],
                  payload['deleted_at'] ?? now,
                ],
              );
              seqDeletions++;
            }
          case 'account_disabled':
            if (has('account')) {
              db.execute(
                'UPDATE account SET disabled = 1 WHERE id = ? AND disabled = 0',
                [payload['account_id']],
              );
              disabledAccounts += db.updatedRows;
            }
          case 'device_revoked':
            final deviceId = payload['device_id'] as String;
            if (has('refresh_token')) {
              db.execute('DELETE FROM refresh_token WHERE device_id = ?', [
                deviceId,
              ]);
              revokedTokens += db.updatedRows;
            }
            if (has('device')) {
              db.execute('DELETE FROM device WHERE id = ?', [deviceId]);
              revokedDevices += db.updatedRows;
            }
          case 'refresh_token_revoked':
            if (has('refresh_token')) {
              db.execute('DELETE FROM refresh_token WHERE device_id = ?', [
                payload['device_id'],
              ]);
              revokedTokens += db.updatedRows;
            }
          case 'delivery_receipt':
            final receiptKind = payload['kind'];
            if (receiptKind == 'proactive') {
              final result = _replayProactiveReceipt(
                db,
                payload,
                now: now,
                has: has,
              );
              if (result.inserted) receiptsInserted++;
              deliveryTombstones += result.tombstones;
            } else if (receiptKind == 'agent_writeback') {
              final result = _replayWritebackReceipt(
                db,
                payload,
                now: now,
                has: has,
              );
              if (result.inserted) receiptsInserted++;
              deliveryTombstones += result.tombstones;
            } else {
              throw EvidenceReplayException(
                'replay_receipt_kind',
                detail: 'seq=${event.seq}',
              );
            }
          case 'account_departed':
            // 已由 replayDeparture 回调处理。
            break;
          default:
            throw EvidenceReplayException(
              'replay_unknown_kind',
              detail: 'seq=${event.seq} kind=${event.kind}',
            );
        }
      }

      // 物化快照之后的证据到恢复库 outbox，并对齐检查点/自增序列。
      var outboxMaterialized = 0;
      var checkpointSeq = 0;
      if (has('evidence_outbox')) {
        db.execute('DELETE FROM evidence_outbox WHERE seq > ?', [
          snapshotEvidenceSeq,
        ]);
        for (final event in events) {
          db.execute(
            'INSERT OR IGNORE INTO evidence_outbox '
            '(seq, kind, payload_json, created_at) VALUES (?, ?, ?, ?)',
            [event.seq, event.kind, event.payloadJson, event.occurredAt],
          );
          outboxMaterialized++;
        }
        final seqRows = db.select(
          "SELECT seq FROM sqlite_sequence WHERE name = 'evidence_outbox'",
        );
        if (seqRows.isEmpty) {
          if (evidenceHeadSeq > 0) {
            db.execute(
              "INSERT INTO sqlite_sequence(name, seq) VALUES ('evidence_outbox', ?)",
              [evidenceHeadSeq],
            );
          }
        } else {
          db.execute(
            "UPDATE sqlite_sequence SET seq = ? WHERE name = 'evidence_outbox'",
            [evidenceHeadSeq],
          );
        }
        if (has('evidence_checkpoint')) {
          db.execute(
            'INSERT INTO evidence_checkpoint(id, synced_seq, updated_at) '
            'VALUES (1, ?, ?) ON CONFLICT(id) DO UPDATE SET '
            'synced_seq = MAX(evidence_checkpoint.synced_seq, excluded.synced_seq), '
            'updated_at = excluded.updated_at',
            [evidenceHeadSeq, now],
          );
          checkpointSeq = evidenceHeadSeq;
        }
      }
      db.execute('COMMIT');
      return EvidenceReplayOutcome(
        watermarks: watermarks,
        tombstones: tombstones,
        ownerTombstones: ownerTombstones,
        seqDeletions: seqDeletions,
        removedRows: removedRows[0],
        departedAccounts: departures.length,
        disabledAccounts: disabledAccounts,
        revokedDevices: revokedDevices,
        revokedTokens: revokedTokens,
        receiptsInserted: receiptsInserted,
        deliveryTombstones: deliveryTombstones,
        outboxMaterialized: outboxMaterialized,
        checkpointSeq: checkpointSeq,
      );
    } catch (_) {
      db.execute('ROLLBACK');
      rethrow;
    }
  } finally {
    db.close();
  }
}

Set<String> _tableNames(sqlite3.Database db) => {
  for (final row in db.select(
    "SELECT name FROM sqlite_master WHERE type = 'table'",
  ))
    row['name']! as String,
};

bool _hasColumn(sqlite3.Database db, String table, String column) {
  for (final row in db.select('PRAGMA table_info("$table")')) {
    if (row['name'] == column) return true;
  }
  return false;
}

int _insertDeliveryTombstones(
  sqlite3.Database db, {
  required String kind,
  required List<String> keys,
  required int now,
}) {
  if (!_tableNames(db).contains('delivery_tombstones')) {
    throw const EvidenceReplayException('delivery_tombstone_unavailable');
  }
  var count = 0;
  for (final key in keys) {
    db.execute(
      'INSERT OR IGNORE INTO delivery_tombstones(kind, key, created_at) '
      'VALUES (?, ?, ?)',
      [kind, key, now],
    );
    count += db.updatedRows;
  }
  return count;
}

String _proactiveClientMsgId(String channel, String slotId) {
  final prefix = channel == 'rule_greeting' ? 'rg_' : 'mp_';
  if (slotId.startsWith('ps_') && slotId.length > 3) {
    return '$prefix${slotId.substring(3)}';
  }
  return '$prefix$slotId';
}

({bool inserted, int tombstones}) _replayProactiveReceipt(
  sqlite3.Database db,
  Map<String, Object?> payload, {
  required int now,
  required bool Function(String table) has,
}) {
  final slotId = payload['slot_id'] as String;
  final ownerId = payload['owner_id'] as String;
  final aiProfileId = payload['ai_profile_id'] as String;
  final localDay = payload['local_day'] as String;
  final planSlot = payload['plan_slot'] as int;
  final messageId = payload['message_id'] as String?;
  final createdAt = payload['created_at'] as int? ?? now;
  var channel = payload['channel'] as String?;
  var slotPresent = false;
  var slotWasAbsent = false;
  if (has('proactive_slots')) {
    final rows = db.select(
      'SELECT channel FROM proactive_slots WHERE slot_id = ?',
      [slotId],
    );
    if (rows.isNotEmpty) {
      slotPresent = true;
      channel ??= rows.first['channel'] as String?;
    }
  }
  if (!slotPresent && has('proactive_slots')) {
    // 槽位已不在：重建最小 committed 槽位，让 visible-plan 唯一索引与
    // slot_id 回执继续阻断重复投递。
    slotWasAbsent = true;
    final planId = payload['plan_id'] as String? ?? 'replayed:$slotId';
    final nominal = payload['nominal_at'] as int? ?? createdAt;
    final due = payload['due_at'] as int? ?? nominal;
    final validUntil = payload['valid_until'] as int? ?? due;
    final planRevision = payload['plan_revision'] as int? ?? 0;
    final channelValue = channel ?? 'model_proactive';
    db.execute('SAVEPOINT replay_proactive_slot');
    try {
      db.execute(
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
          now,
        ],
      );
      db.execute('RELEASE replay_proactive_slot');
      slotPresent = db
          .select('SELECT 1 FROM proactive_slots WHERE slot_id = ?', [slotId])
          .isNotEmpty;
      channel ??= channelValue;
    } catch (_) {
      db.execute('ROLLBACK TO replay_proactive_slot');
      db.execute('RELEASE replay_proactive_slot');
      slotPresent = false;
    }
  }
  var inserted = false;
  var blocked = false;
  if (has('proactive_receipts')) {
    final existing = db.select(
      'SELECT state FROM proactive_receipts WHERE slot_id = ?',
      [slotId],
    );
    if (existing.isNotEmpty) {
      blocked = true;
    } else if (slotPresent) {
      final receiptChannel = channel ?? 'model_proactive';
      final clientMsgId =
          payload['client_msg_id'] as String? ??
          _proactiveClientMsgId(receiptChannel, slotId);
      final nominal = payload['nominal_at'] as int? ?? createdAt;
      try {
        if (_hasColumn(db, 'proactive_receipts', 'sent_at')) {
          db.execute(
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
          db.execute(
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
        inserted = false;
        blocked = false;
      }
    }
  }
  var tombstones = 0;
  if (slotWasAbsent || (!inserted && !blocked)) {
    tombstones += _insertDeliveryTombstones(
      db,
      kind: 'proactive_slot',
      keys: [
        'slot:$slotId',
        'occurrence:$ownerId|$aiProfileId|$localDay|$planSlot',
      ],
      now: now,
    );
  }
  if (slotPresent) {
    db.execute(
      '''UPDATE proactive_slots SET state = 'committed', executor = NULL,
           lease_until = NULL, quota_reserved = 0, quota_scopes = '',
           updated_at = ?
         WHERE slot_id = ? AND state IN ('scheduled', 'claimed')''',
      [now, slotId],
    );
  }
  return (inserted: inserted, tombstones: tombstones);
}

({bool inserted, int tombstones}) _replayWritebackReceipt(
  sqlite3.Database db,
  Map<String, Object?> payload, {
  required int now,
  required bool Function(String table) has,
}) {
  final operationKey = payload['operation_key'] as String;
  if (!has('agent_writeback_receipts')) {
    final tombstones = _insertDeliveryTombstones(
      db,
      kind: 'agent_writeback',
      keys: ['operation:$operationKey'],
      now: now,
    );
    return (inserted: false, tombstones: tombstones);
  }
  if (db
      .select(
        'SELECT 1 FROM agent_writeback_receipts WHERE operation_key = ?',
        [operationKey],
      )
      .isNotEmpty) {
    return (inserted: false, tombstones: 0);
  }
  try {
    final createdAt = payload['created_at'];
    db.execute(
      '''INSERT INTO agent_writeback_receipts
           (operation_key, owner_id, ai_id, conversation_id, part, turn_key,
            stable_source_id, session_id, session_generation, auth_generation,
            digest, message_id, message_seq, artifact_id, artifact_version,
            attachment_id, created_at)
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
      [
        operationKey,
        payload['owner_id'],
        payload['ai_id'],
        payload['conversation_id'],
        payload['part'],
        payload['turn_key'],
        payload['stable_source_id'] ?? '',
        payload['session_id'] ?? '',
        payload['session_generation'] ?? 1,
        payload['auth_generation'] ?? 0,
        payload['digest'] ?? '',
        payload['message_id'],
        payload['message_seq'],
        payload['artifact_id'],
        payload['artifact_version'],
        payload['attachment_id'],
        createdAt is String && createdAt.isNotEmpty
            ? createdAt
            : DateTime.fromMillisecondsSinceEpoch(
                now,
                isUtc: true,
              ).toIso8601String(),
      ],
    );
    return (inserted: true, tombstones: 0);
  } catch (_) {
    final tombstones = _insertDeliveryTombstones(
      db,
      kind: 'agent_writeback',
      keys: ['operation:$operationKey'],
      now: now,
    );
    return (inserted: false, tombstones: tombstones);
  }
}
