/// R3/E2 证据外发箱契约（FR-64，迁移 1333 的 `evidence_outbox`）。
///
/// 触发器和恢复重放共用这里的 kind 常量与 payload 字段名；payload 只含
/// id/键/计数，绝不含消息正文或人格文本。本文件同时提供：
/// * 独立证据日志同步时的 outbox 读取/检查点写入（对活库运行）；
/// * 显式追加（测试夹具、没有触发器的旧路径）；
/// * payload 结构校验（恢复门禁的 "valid" 判定）。
///
/// 注意：迁移 1333 的触发器在 `backup_migrations.dart`（e2-backup 所有）；
/// 这里只定义消费侧契约，不创建表。
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart' as sqlite3;

/// 外发箱事件 kind 常量（与迁移 1333 触发器逐字一致）。
abstract final class EvidenceKind {
  static const String messageTombstone = 'message_tombstone';
  static const String memoryTombstone = 'memory_tombstone';
  static const String ownerTombstone = 'owner_tombstone';
  static const String ownerWatermark = 'owner_watermark';
  static const String seqDeletion = 'seq_deletion';
  static const String accountDeparted = 'account_departed';
  static const String accountDisabled = 'account_disabled';
  static const String deviceRevoked = 'device_revoked';
  static const String refreshTokenRevoked = 'refresh_token_revoked';
  static const String deliveryReceipt = 'delivery_receipt';

  /// R3/G7 PR2：执行权租约代次推进/撤销（claim 建行 / switch / release /
  /// revoke）。payload 只含 owner/ai/generation/state，不含 holder_id 或任何
  /// 凭据；恢复重放据此把旧快照的租约推进到最新代次或只读，旧端永远无法复活。
  static const String agentExecutionLease = 'agent_execution_lease';

  /// 有机体 O6：直连授权失效（显式撤权、307/505 触发器失效、拉黑/改绑/停用）。
  /// payload 只含 owner_id/ai_profile_id/auth_epoch；恢复重放把目标库授权行置为
  /// 失效且代次只增不减。
  static const String organismGrantRevoked = 'organism_grant_revoked';

  /// 有机体 O6：同一授权代次内动作偏好收紧（只含 ask/disabled，绝不含 allow）。
  /// payload 只含 id/键/修订/代次/时间；恢复重放只收紧，绝不恢复旧 allow。
  static const String organismActionRevoked = 'organism_action_revoked';

  /// `delivery_receipt` 的 payload `kind` 取值。
  static const String receiptProactive = 'proactive';
  static const String receiptAgentWriteback = 'agent_writeback';

  static const Set<String> all = {
    messageTombstone,
    memoryTombstone,
    ownerTombstone,
    ownerWatermark,
    seqDeletion,
    accountDeparted,
    accountDisabled,
    deviceRevoked,
    refreshTokenRevoked,
    deliveryReceipt,
    agentExecutionLease,
    organismGrantRevoked,
    organismActionRevoked,
  };
}

/// 一条证据事件（外发箱行或独立日志条目共用形状）。
final class EvidenceEvent {
  const EvidenceEvent({
    required this.seq,
    required this.kind,
    required this.payloadJson,
    required this.occurredAt,
  });

  final int seq;
  final String kind;
  final String payloadJson;
  final int occurredAt;

  /// 解析 payload；非法 JSON 抛 [FormatException]。
  Map<String, Object?> get payload {
    final decoded = jsonDecode(payloadJson);
    if (decoded is! Map) {
      throw const FormatException('evidence payload is not an object');
    }
    return decoded.cast<String, Object?>();
  }

  Map<String, Object?> toJson() => {
    'seq': seq,
    'kind': kind,
    'payloadJson': payloadJson,
    'occurredAt': occurredAt,
  };

  @override
  String toString() => 'EvidenceEvent(seq: $seq, kind: $kind)';
}

/// payload 校验结果；[reason] 为安全类别码，不泄露 payload 内容。
final class EvidencePayloadProblem {
  const EvidencePayloadProblem(this.reason);
  final String reason;

  @override
  String toString() => 'EvidencePayloadProblem($reason)';
}

/// 校验一条证据事件的 kind/payload；通过返回 null。
///
/// 未知 kind 视为非法（恢复必须 fail-closed：无法重放的证据不能宣称验证
/// 通过）。字段只校验必需键的存在与类型；额外键向前兼容。
EvidencePayloadProblem? validateEvidenceEvent(String kind, String payloadJson) {
  if (!EvidenceKind.all.contains(kind)) {
    return const EvidencePayloadProblem('unknown_kind');
  }
  Object? decoded;
  try {
    decoded = jsonDecode(payloadJson);
  } on FormatException {
    return const EvidencePayloadProblem('payload_not_json');
  }
  if (decoded is! Map) {
    return const EvidencePayloadProblem('payload_not_object');
  }
  final payload = decoded.cast<String, Object?>();
  bool str(String key) => payload[key] is String;
  bool intValue(String key) => payload[key] is int;
  bool strOrNull(String key) =>
      !payload.containsKey(key) ||
      payload[key] == null ||
      payload[key] is String;

  switch (kind) {
    case EvidenceKind.messageTombstone:
    case EvidenceKind.memoryTombstone:
    case EvidenceKind.ownerTombstone:
      if (!str('owner_id') || !str('item_id') || !str('kind')) {
        return const EvidencePayloadProblem('tombstone_fields');
      }
      return null;
    case EvidenceKind.ownerWatermark:
      if (!str('owner_id') ||
          !str('scope_key') ||
          !str('kind') ||
          !intValue('sequence')) {
        return const EvidencePayloadProblem('watermark_fields');
      }
      return null;
    case EvidenceKind.seqDeletion:
      if (!str('conversation_id') || !intValue('seq')) {
        return const EvidencePayloadProblem('seq_deletion_fields');
      }
      return null;
    case EvidenceKind.accountDeparted:
      if (!str('account_id')) {
        return const EvidencePayloadProblem('departed_fields');
      }
      if (!strOrNull('departed_at') || !strOrNull('rotation_due_at')) {
        return const EvidencePayloadProblem('departed_fields');
      }
      return null;
    case EvidenceKind.accountDisabled:
      if (!str('account_id')) {
        return const EvidencePayloadProblem('account_disabled_fields');
      }
      return null;
    case EvidenceKind.deviceRevoked:
      if (!str('device_id') || !str('account_id')) {
        return const EvidencePayloadProblem('device_revoked_fields');
      }
      return null;
    case EvidenceKind.refreshTokenRevoked:
      if (!str('device_id')) {
        return const EvidencePayloadProblem('refresh_token_fields');
      }
      return null;
    case EvidenceKind.organismGrantRevoked:
      if (!str('owner_id') ||
          !str('ai_profile_id') ||
          !intValue('auth_epoch')) {
        return const EvidencePayloadProblem('organism_grant_revoked_fields');
      }
      if ((payload['auth_epoch'] as int) < 0) {
        return const EvidencePayloadProblem('organism_grant_revoked_fields');
      }
      return null;
    case EvidenceKind.organismActionRevoked:
      if (!str('owner_id') ||
          !str('ai_profile_id') ||
          !str('action_id') ||
          !str('scope_id') ||
          !intValue('revision') ||
          !intValue('auth_epoch')) {
        return const EvidencePayloadProblem('organism_action_revoked_fields');
      }
      final preference = payload['preference'];
      if (preference != 'ask' && preference != 'disabled') {
        return const EvidencePayloadProblem(
          'organism_action_revoked_preference',
        );
      }
      if ((payload['revision'] as int) < 1 ||
          (payload['auth_epoch'] as int) < 0) {
        return const EvidencePayloadProblem('organism_action_revoked_fields');
      }
      if (!strOrNull('updated_at')) {
        return const EvidencePayloadProblem('organism_action_revoked_fields');
      }
      return null;
    case EvidenceKind.agentExecutionLease:
      // R3/G7 PR2：代次推进事件。恢复重放按 (owner_id, ai_id) 把快照租约
      // 推进到该代次；state 决定是否落入只读屏障。
      if (!str('owner_id') ||
          !str('ai_id') ||
          !intValue('generation') ||
          !str('state')) {
        return const EvidencePayloadProblem('execution_lease_fields');
      }
      return null;
    case EvidenceKind.deliveryReceipt:
      final receiptKind = payload['kind'];
      if (receiptKind == EvidenceKind.receiptProactive) {
        if (!str('slot_id') ||
            !str('owner_id') ||
            !str('ai_profile_id') ||
            !str('local_day') ||
            !intValue('plan_slot')) {
          return const EvidencePayloadProblem('proactive_receipt_fields');
        }
        if (!strOrNull('channel') || !intValue('plan_slot')) {
          return const EvidencePayloadProblem('proactive_receipt_fields');
        }
        return null;
      }
      if (receiptKind == EvidenceKind.receiptAgentWriteback) {
        if (!str('operation_key') ||
            !str('owner_id') ||
            !str('ai_id') ||
            !str('conversation_id') ||
            !str('turn_key') ||
            !str('part') ||
            !str('message_id') ||
            !intValue('message_seq')) {
          return const EvidencePayloadProblem('agent_writeback_fields');
        }
        return null;
      }
      return const EvidencePayloadProblem('delivery_receipt_kind');
    default:
      return const EvidencePayloadProblem('unknown_kind');
  }
}

/// 活库的 outbox 读取/检查点写入（独立证据日志同步器使用）。
///
/// 使用独立的 sqlite3 连接（WAL + busy_timeout），宿主保持运行时也能同步；
/// 读到的都是已提交事务的 outbox 行。
final class EvidenceOutbox {
  EvidenceOutbox._(this._db);

  final sqlite3.Database _db;

  static const int _busyTimeoutMs = 5000;

  /// 打开活库（读写，用于写 `evidence_checkpoint`）；活库文件不存在或没有
  /// outbox 表时返回 null（旧宿主/活库已丢失——独立证据日志仍可单独校验）。
  /// 绝不创建缺失的活库文件。
  static EvidenceOutbox? open(String databasePath) {
    if (!File(databasePath).existsSync()) return null;
    final db = sqlite3.sqlite3.open(
      databasePath,
      mode: sqlite3.OpenMode.readWrite,
    );
    try {
      db.execute('PRAGMA busy_timeout=$_busyTimeoutMs');
      if (!_hasTable(db, 'evidence_outbox')) {
        db.close();
        return null;
      }
      return EvidenceOutbox._(db);
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  void close() => _db.close();

  bool get hasCheckpoint => _hasTable(_db, 'evidence_checkpoint');

  /// outbox 最大序号；空表为 0。
  int maxSeq() {
    final rows = _db.select(
      'SELECT COALESCE(MAX(seq), 0) AS m FROM evidence_outbox',
    );
    return (rows.single['m']! as num).toInt();
  }

  /// 检查点 `synced_seq`；没有检查点表/行时为 null。
  int? syncedSeq() {
    if (!hasCheckpoint) return null;
    final rows = _db.select(
      'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
    );
    if (rows.isEmpty) return null;
    return (rows.single['synced_seq']! as num).toInt();
  }

  /// 读取 `seq > afterSeq` 的 outbox 行（按 seq 升序，分页）。
  List<EvidenceEvent> readAfter(int afterSeq, {int limit = 500}) {
    final rows = _db.select(
      'SELECT seq, kind, payload_json, created_at FROM evidence_outbox '
      'WHERE seq > ? ORDER BY seq LIMIT ?',
      [afterSeq, limit],
    );
    return [
      for (final row in rows)
        EvidenceEvent(
          seq: (row['seq']! as num).toInt(),
          kind: row['kind']! as String,
          payloadJson: row['payload_json']! as String,
          occurredAt: (row['created_at']! as num).toInt(),
        ),
    ];
  }

  /// 写入检查点（仅前进；绝不回退）。
  void writeCheckpoint(int seq) {
    if (!hasCheckpoint) return;
    final now = DateTime.now().toUtc().millisecondsSinceEpoch;
    final updated = _db.select(
      'SELECT synced_seq FROM evidence_checkpoint WHERE id = 1',
    );
    if (updated.isEmpty) {
      _db.execute(
        'INSERT INTO evidence_checkpoint(id, synced_seq, updated_at) '
        'VALUES (1, ?, ?)',
        [seq, now],
      );
      return;
    }
    _db.execute(
      'UPDATE evidence_checkpoint SET synced_seq = MAX(synced_seq, ?), '
      'updated_at = ? WHERE id = 1',
      [seq, now],
    );
  }

  /// 检查点表存在但缺行时补齐（迁移已插入；防御性）。
  void ensureCheckpointRow() {
    if (!hasCheckpoint) return;
    _db.execute(
      'INSERT OR IGNORE INTO evidence_checkpoint(id, synced_seq, updated_at) '
      'VALUES (1, 0, 0)',
    );
  }

  /// 显式追加一条证据（没有触发器的路径/测试夹具）；返回新 seq。
  ///
  /// 生产路径由迁移 1333 的触发器在源事务内写入；调用方若在事务中，请使用
  /// 同一连接上的 [appendInTx] 以保持原子性。
  int append(String kind, Map<String, Object?> payload, {int? occurredAt}) {
    final at = occurredAt ?? DateTime.now().toUtc().millisecondsSinceEpoch;
    return appendInTx(_db, kind, payload, occurredAt: at);
  }

  /// 在调用方已开启的事务连接 [db] 上追加一条证据；返回新 seq。
  static int appendInTx(
    sqlite3.Database db,
    String kind,
    Map<String, Object?> payload, {
    required int occurredAt,
  }) {
    db.execute(
      'INSERT INTO evidence_outbox(kind, payload_json, created_at) '
      'VALUES (?, ?, ?)',
      [kind, jsonEncode(payload), occurredAt],
    );
    return (db.select('SELECT last_insert_rowid() AS id').single['id']! as num)
        .toInt();
  }

  static bool _hasTable(sqlite3.Database db, String name) => db.select(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
    [name],
  ).isNotEmpty;
}
