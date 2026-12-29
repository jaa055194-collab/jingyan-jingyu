/// O6 实例解析与幂等初始化（`OrganismInstanceService`）。
///
/// * 身份只信 principal（`ownerId`）+ profile/账号键；必须恰好匹配一行有效的
///   `ai_profile` + AI `account` + `ai_operator` + 活跃人类 `account`，缺失或
///   歧义一律返回 notFound，绝不暴露他人实例的存在性。
/// * 初始化在**同一事务**内完成：首次 head 创建 + 初始化回执写入。同
///   `requestId` 重放返回原回执（`created=false`、`replayed=true`）；不同
///   `requestId` 对同一实例再次初始化不会重置状态（回执 `created=false`，
///   返回既有 head）。并发初始化在 BEGIN IMMEDIATE 事务内串行，且 head 插入
///   用 `ON CONFLICT DO NOTHING` 兜底，最终只有一份实例状态。
/// * 初始化不写目标、不写记忆、不订阅世界、不调用模型，只建 O6 自身状态行。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../context/organism_instance_ports.dart';
import 'organism_state_head_store.dart';
import 'organism_store_support.dart';

final class OrganismInitReceipt {
  const OrganismInitReceipt({
    required this.receiptId,
    required this.ownerId,
    required this.aiProfileId,
    required this.requestId,
    required this.authEpoch,
    required this.personaRev,
    required this.created,
    required this.asOf,
    required this.createdAt,
  });

  final String receiptId;
  final String ownerId;
  final String aiProfileId;
  final String requestId;
  final int authEpoch;
  final int personaRev;
  final bool created;
  final String asOf;
  final String createdAt;

  static OrganismInitReceipt fromRow(Map<String, Object?> row) =>
      OrganismInitReceipt(
        receiptId: row['receipt_id']! as String,
        ownerId: row['owner_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        requestId: row['request_id']! as String,
        authEpoch: (row['auth_epoch']! as num).toInt(),
        personaRev: (row['persona_rev']! as num).toInt(),
        created: (row['created']! as int) == 1,
        asOf: row['as_of']! as String,
        createdAt: row['created_at']! as String,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'receiptId': receiptId,
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'requestId': requestId,
    'authEpoch': authEpoch,
    'personaRev': personaRev,
    'created': created,
    'asOf': asOf,
    'createdAt': createdAt,
  };
}

Future<OrganismInitReceipt?> readOrganismInitReceiptInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
  required String requestId,
}) async {
  final rows = await tx.query(
    'SELECT * FROM ai_instance_init_receipts '
    'WHERE owner_id = ? AND ai_profile_id = ? AND request_id = ?',
    [ownerId, aiProfileId, requestId],
  );
  if (rows.isEmpty) return null;
  return OrganismInitReceipt.fromRow(rows.single);
}

/// 在调用方事务内插入一条初始化回执（不覆盖既有请求）。
Future<bool> insertOrganismInitReceiptInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
  required String requestId,
  required String receiptId,
  required int authEpoch,
  required int personaRev,
  required bool created,
  required String asOf,
  required String nowIso,
}) async {
  final inserted = await tx.execute(
    'INSERT INTO ai_instance_init_receipts '
    '(owner_id, ai_profile_id, request_id, receipt_id, auth_epoch, persona_rev, '
    'created, as_of, created_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
    'ON CONFLICT(owner_id, ai_profile_id, request_id) DO NOTHING',
    [
      ownerId,
      aiProfileId,
      requestId,
      receiptId,
      authEpoch,
      personaRev,
      created ? 1 : 0,
      asOf,
      nowIso,
    ],
  );
  return inserted > 0;
}

final class OrganismInitialization {
  const OrganismInitialization({
    required this.receipt,
    required this.head,
    required this.created,
    required this.replayed,
  });

  final OrganismInitReceipt receipt;
  final OrganismStateHead head;

  /// 本次调用是否创建了实例状态。重放同一 `requestId`、或实例已有状态时恒为
  /// false（绝不重置）。`receipt.created` 保留首次写入回执时的原值作为证据。
  final bool created;

  /// 同一 `requestId` 幂等重放。
  final bool replayed;
}

abstract interface class OrganismInstanceService {
  /// 规范解析：传入 profile id 和/或 AI 账号 id（都传时必须一致）。
  Future<Result<OrganismInstanceIdentity>> resolveInstance({
    required String ownerId,
    String? aiProfileId,
    String? aiAccountId,
  });

  /// 幂等初始化并返回回执与当前头。
  Future<Result<OrganismInitialization>> initializeInstance({
    required String ownerId,
    required String aiProfileId,
    required String requestId,
    DateTime? asOf,
  });
}

final class SqliteOrganismInstanceService implements OrganismInstanceService {
  SqliteOrganismInstanceService({
    required Database database,
    required Clock clock,
    required OrganismAuthorizationPort authorization,
  }) : _database = database,
       _clock = clock,
       _authorization = authorization;

  final Database _database;
  final Clock _clock;
  final OrganismAuthorizationPort _authorization;

  static bool _validKey(String? value, {int maxLength = 128}) =>
      value != null && value.trim().isNotEmpty && value.length <= maxLength;

  @override
  Future<Result<OrganismInstanceIdentity>> resolveInstance({
    required String ownerId,
    String? aiProfileId,
    String? aiAccountId,
  }) => _database.transaction((tx) async {
    if (!_validKey(ownerId) ||
        (aiProfileId != null && !_validKey(aiProfileId)) ||
        (aiAccountId != null && !_validKey(aiAccountId))) {
      return err<OrganismInstanceIdentity>(
        FailureCode.invalidArgument,
        'Invalid instance identifier',
      );
    }
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      aiAccountId: aiAccountId,
    );
    if (identity == null) {
      return err<OrganismInstanceIdentity>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    return ok<OrganismInstanceIdentity>(identity);
  });

  @override
  Future<Result<OrganismInitialization>> initializeInstance({
    required String ownerId,
    required String aiProfileId,
    required String requestId,
    DateTime? asOf,
  }) => _database.transaction((tx) async {
    if (!_validKey(ownerId) ||
        !_validKey(aiProfileId) ||
        !_validKey(requestId)) {
      return err<OrganismInitialization>(
        FailureCode.invalidArgument,
        'Invalid initialization request',
      );
    }
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) {
      return err<OrganismInitialization>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final asOfIso = (asOf ?? _clock.now()).toUtc().toIso8601String();
    final nowIso = organismNowIso(_clock);
    final existingReceipt = await readOrganismInitReceiptInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      requestId: requestId,
    );
    if (existingReceipt != null) {
      final head = await readOrganismHeadInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
      );
      if (head == null) {
        return err<OrganismInitialization>(
          FailureCode.conflict,
          'Initialization receipt has no state head',
        );
      }
      // 幂等重放：不重置状态，也不因当前授权变化改写原回执快照。
      return ok<OrganismInitialization>(
        OrganismInitialization(
          receipt: existingReceipt,
          head: head,
          created: false,
          replayed: true,
        ),
      );
    }

    final auth = await _authorization.readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final personaRev = await personaIdentityRevisionInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final cursors = await sourceCursorsInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final receiptId =
        'init_${ownerId.length}_${ownerId}_'
        '${aiProfileId.length}_${aiProfileId}_$requestId';
    // BEGIN IMMEDIATE 事务内先查再插：不用 ON CONFLICT 的 changes() 判定 created
    // （SQLite 的 upsert 语句可能因内部操作返回非 0 changes）。
    final existingHead = await readOrganismHeadInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final createdHead = existingHead == null;
    await insertOrganismHeadIfAbsentInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      authEpoch: auth.authEpoch,
      personaRev: personaRev,
      sourceCursors: cursors,
      initReceiptId: receiptId,
      nowIso: nowIso,
    );
    await insertOrganismInitReceiptInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      requestId: requestId,
      receiptId: receiptId,
      authEpoch: auth.authEpoch,
      personaRev: personaRev,
      created: createdHead,
      asOf: asOfIso,
      nowIso: nowIso,
    );
    final head = await readOrganismHeadInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final receipt = await readOrganismInitReceiptInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      requestId: requestId,
    );
    if (head == null || receipt == null) {
      return err<OrganismInitialization>(
        FailureCode.internal,
        'Initialization did not persist state',
      );
    }
    return ok<OrganismInitialization>(
      OrganismInitialization(
        receipt: receipt,
        head: head,
        created: createdHead,
        replayed: false,
      ),
    );
  });
}
