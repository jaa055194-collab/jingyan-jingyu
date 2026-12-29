/// O6 实例状态头（`ai_state_heads`）的读取、CAS 与对账。
///
/// * `view_rev`：派生视图版本，只有输入（授权代次、身份版本、目录版本、来源水位）
///   变化并提交时才推进；`revision`：行级 CAS 版本，每次提交递增，两者分开。
/// * `auth_epoch` 与当前授权代次分开核验：旧代次的头不再代表当前状态，
///   重开授权从下一轮重新判定，绝不自动沿用旧授权。
/// * 撤权（授权失效）时 `reconcile` 只返回 `revoked`，不写任何行；
///   恢复出比当前更旧的授权代次时返回 `epoch_regression`，fail closed。
/// * 写入在事务内重新核验归属、有效授权、当前修订与写者门；冲突返回的最新值
///   只有在当前读取权限（有效 grant）校验通过后才随 failure.details 给出。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../context/organism_instance_ports.dart';
import 'organism_store_support.dart';

final class OrganismStateHead {
  const OrganismStateHead({
    required this.ownerId,
    required this.aiProfileId,
    required this.viewRev,
    required this.authEpoch,
    required this.personaRev,
    required this.catalogRev,
    required this.sourceCursors,
    required this.revision,
    required this.initReceiptId,
    required this.createdAt,
    required this.updatedAt,
  });

  final String ownerId;
  final String aiProfileId;
  final int viewRev;
  final int authEpoch;
  final int personaRev;
  final int catalogRev;
  final Map<String, Object?> sourceCursors;
  final int revision;
  final String initReceiptId;
  final String createdAt;
  final String updatedAt;

  static OrganismStateHead fromRow(Map<String, Object?> row) =>
      OrganismStateHead(
        ownerId: row['owner_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        viewRev: (row['view_rev']! as num).toInt(),
        authEpoch: (row['auth_epoch']! as num).toInt(),
        personaRev: (row['persona_rev']! as num).toInt(),
        catalogRev: (row['catalog_rev']! as num).toInt(),
        sourceCursors: (jsonDecode(row['source_cursors']! as String) as Map)
            .cast<String, Object?>(),
        revision: (row['revision']! as num).toInt(),
        initReceiptId: row['init_receipt_id']! as String,
        createdAt: row['created_at']! as String,
        updatedAt: row['updated_at']! as String,
      );

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerId': ownerId,
    'aiProfileId': aiProfileId,
    'viewRev': viewRev,
    'authEpoch': authEpoch,
    'personaRev': personaRev,
    'catalogRev': catalogRev,
    'sourceCursors': sourceCursors,
    'revision': revision,
    'initReceiptId': initReceiptId,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };
}

/// 一次对账的结论（只含原因码与最新头，不含正文）。
final class OrganismHeadReconcile {
  const OrganismHeadReconcile({
    required this.reason,
    required this.head,
    required this.currentAuthEpoch,
    required this.currentPersonaRev,
    this.changed = false,
  });

  /// unchanged / reconciled / not_found / not_initialized / revoked /
  /// epoch_regression / writers_disabled / conflict。
  final String reason;
  final OrganismStateHead? head;
  final int currentAuthEpoch;
  final int currentPersonaRev;
  final bool changed;

  bool get ok => reason == 'unchanged' || reason == 'reconciled';
}

/// 在调用方事务内读取头（内部复用，不做身份解析）。
Future<OrganismStateHead?> readOrganismHeadInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
}) async {
  final rows = await tx.query(
    'SELECT * FROM ai_state_heads WHERE owner_id = ? AND ai_profile_id = ?',
    [ownerId, aiProfileId],
  );
  if (rows.isEmpty) return null;
  return OrganismStateHead.fromRow(rows.single);
}

/// 在调用方事务内插入初始头；已存在时不覆盖，返回是否本次插入。
Future<bool> insertOrganismHeadIfAbsentInTx(
  Tx tx, {
  required String ownerId,
  required String aiProfileId,
  required int authEpoch,
  required int personaRev,
  required Map<String, Object?> sourceCursors,
  required String initReceiptId,
  required String nowIso,
}) async {
  final inserted = await tx.execute(
    'INSERT INTO ai_state_heads '
    '(owner_id, ai_profile_id, view_rev, auth_epoch, persona_rev, catalog_rev, '
    'source_cursors, revision, init_receipt_id, created_at, updated_at) '
    'VALUES (?, ?, 1, ?, ?, ?, ?, 1, ?, ?, ?) '
    'ON CONFLICT(owner_id, ai_profile_id) DO NOTHING',
    [
      ownerId,
      aiProfileId,
      authEpoch,
      personaRev,
      organismCapabilityCatalogRev,
      encodeSourceCursors(sourceCursors),
      initReceiptId,
      nowIso,
      nowIso,
    ],
  );
  return inserted > 0;
}

abstract interface class OrganismStateHeadStore {
  /// 按规范实例键读取；非本人/歧义返回 null。
  Future<OrganismStateHead?> read({
    required String ownerId,
    required String aiProfileId,
  });

  /// 当前授权快照（含 activeGrant 与代次）。
  Future<OrganismAuthorizationSnapshot> authorization({
    required String ownerId,
    required String aiProfileId,
  });

  /// 只读对账：比对授权代次、身份版本、目录版本与来源水位，必要时 CAS 推进头。
  Future<OrganismHeadReconcile> reconcile({
    required String ownerId,
    required String aiProfileId,
  });

  /// CAS 更新来源水位（O7 起的增量提交入口；O6 只提供版本化写入面）。
  Future<Result<OrganismStateHead>> updateHead({
    required String ownerId,
    required String aiProfileId,
    required int expectedRevision,
    required int expectedAuthEpoch,
    Map<String, Object?>? sourceCursors,
    bool bumpViewRev = false,
  });
}

final class SqliteOrganismStateHeadStore implements OrganismStateHeadStore {
  SqliteOrganismStateHeadStore({
    required Database database,
    required Clock clock,
    required OrganismAuthorizationPort authorization,
  }) : _database = database,
       _clock = clock,
       _authorization = authorization;

  final Database _database;
  final Clock _clock;
  final OrganismAuthorizationPort _authorization;

  Future<OrganismStateHead?> readInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
  }) => readOrganismHeadInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId);

  @override
  Future<OrganismStateHead?> read({
    required String ownerId,
    required String aiProfileId,
  }) => _database.transaction((tx) async {
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) return null;
    return readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId);
  });

  @override
  Future<OrganismAuthorizationSnapshot> authorization({
    required String ownerId,
    required String aiProfileId,
  }) => _database.transaction(
    (tx) =>
        _authorization.readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId),
  );

  @override
  Future<OrganismHeadReconcile> reconcile({
    required String ownerId,
    required String aiProfileId,
  }) => _database.transaction((tx) async {
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final head = identity == null
        ? null
        : await readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId);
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
    if (identity == null) {
      return OrganismHeadReconcile(
        reason: 'not_found',
        head: null,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    if (head == null) {
      return OrganismHeadReconcile(
        reason: 'not_initialized',
        head: null,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    if (!auth.activeGrant) {
      return OrganismHeadReconcile(
        reason: 'revoked',
        head: head,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    if (head.authEpoch > auth.authEpoch) {
      return OrganismHeadReconcile(
        reason: 'epoch_regression',
        head: head,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    final cursors = await sourceCursorsInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final encoded = encodeSourceCursors(cursors);
    final unchanged =
        head.authEpoch == auth.authEpoch &&
        head.personaRev == personaRev &&
        head.catalogRev == organismCapabilityCatalogRev &&
        jsonEncode(head.sourceCursors) == encoded;
    if (unchanged) {
      return OrganismHeadReconcile(
        reason: 'unchanged',
        head: head,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    if (!await organismWritersEnabledInTx(tx)) {
      return OrganismHeadReconcile(
        reason: 'writers_disabled',
        head: head,
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    final now = organismNowIso(_clock);
    final updated = await tx.execute(
      'UPDATE ai_state_heads SET auth_epoch = ?, persona_rev = ?, '
      'catalog_rev = ?, source_cursors = ?, view_rev = view_rev + 1, '
      'revision = revision + 1, updated_at = ? '
      'WHERE owner_id = ? AND ai_profile_id = ? AND revision = ?',
      [
        auth.authEpoch,
        personaRev,
        organismCapabilityCatalogRev,
        encoded,
        now,
        ownerId,
        aiProfileId,
        head.revision,
      ],
    );
    if (updated != 1) {
      return OrganismHeadReconcile(
        reason: 'conflict',
        head: await readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId),
        currentAuthEpoch: auth.authEpoch,
        currentPersonaRev: personaRev,
      );
    }
    return OrganismHeadReconcile(
      reason: 'reconciled',
      head: await readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId),
      currentAuthEpoch: auth.authEpoch,
      currentPersonaRev: personaRev,
      changed: true,
    );
  });

  @override
  Future<Result<OrganismStateHead>> updateHead({
    required String ownerId,
    required String aiProfileId,
    required int expectedRevision,
    required int expectedAuthEpoch,
    Map<String, Object?>? sourceCursors,
    bool bumpViewRev = false,
  }) => _database.transaction((tx) async {
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) {
      return err<OrganismStateHead>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final head = await readInTx(tx, ownerId: ownerId, aiProfileId: aiProfileId);
    if (head == null) {
      return err<OrganismStateHead>(
        FailureCode.notFound,
        'Organism instance not initialized',
      );
    }
    final auth = await _authorization.readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (!auth.activeGrant) {
      // 未通过当前读取权限校验时只给 notFound，不回带任何状态值。
      return err<OrganismStateHead>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    if (expectedRevision < 1 || expectedAuthEpoch < 0) {
      return err<OrganismStateHead>(
        FailureCode.invalidArgument,
        'Invalid expected revision or epoch',
      );
    }
    Map<String, Object?> latest() => <String, Object?>{
      'latestRevision': head.revision,
      'latestAuthEpoch': head.authEpoch,
      'latestSourceCursors': head.sourceCursors,
      'currentAuthEpoch': auth.authEpoch,
    };
    if (head.authEpoch != expectedAuthEpoch ||
        auth.authEpoch != expectedAuthEpoch) {
      return err<OrganismStateHead>(
        FailureCode.conflict,
        'Authorization epoch changed',
        latest(),
      );
    }
    if (head.revision != expectedRevision) {
      return err<OrganismStateHead>(
        FailureCode.conflict,
        'State head revision changed',
        latest(),
      );
    }
    if (!await organismWritersEnabledInTx(tx)) {
      return err<OrganismStateHead>(
        FailureCode.conflict,
        'Organism upgrade is not writable',
      );
    }
    final encoded = sourceCursors == null
        ? jsonEncode(head.sourceCursors)
        : encodeSourceCursors(sourceCursors);
    final now = organismNowIso(_clock);
    final updated = await tx.execute(
      'UPDATE ai_state_heads SET source_cursors = ?, revision = revision + 1, '
      'view_rev = view_rev + ${bumpViewRev ? 1 : 0}, updated_at = ? '
      'WHERE owner_id = ? AND ai_profile_id = ? AND revision = ?',
      [encoded, now, ownerId, aiProfileId, expectedRevision],
    );
    if (updated != 1) {
      return err<OrganismStateHead>(
        FailureCode.conflict,
        'State head revision changed',
        latest(),
      );
    }
    final refreshed = await readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    return ok<OrganismStateHead>(refreshed!);
  });
}
