/// O6 动作偏好（`ai_action_preferences`）读写与 CAS。
///
/// 只承载 O2 新动作（`voice.listen`/`voice.read`/`favorite.read`/`world.sit`）
/// 的主人偏好，不复制既有域开关。规则：
/// * **双版本校验**：`expectedRevision` 比对偏好行修订（0=尚未设置），
///   `expectedAuthEpoch` 比对当前直连授权代次（`owner_ai_direct_grants.revision`）
///   与行的 `auth_epoch`。两者分开核验：同一 epoch 内改偏好只推进偏好修订。
/// * 写入事务内重新核验归属（principal owner + 有效 profile/operator/account）、
///   有效授权、当前偏好修订与写者门。
/// * 有效偏好 = 存储行且 `row.auth_epoch == currentAuthEpoch`；代次不一致的行
///   一律视为失效（回退安全默认 `ask` 需确认），不继承旧 allow。未设置过的行也
///   回退安全默认（O2 `defaultPreference`）。
/// * 冲突返回最新值前，先通过当前读取权限校验（`activeGrant == true` 且归属
///   仍属于 principal）；否则只返回 notFound，不带任何值。
/// * 相同内容幂等写入不递增修订；收紧（allow→ask/disabled 等）由 1338 触发器在
///   同一事务内写入 `organism_action_revoked` 证据，供旧备份恢复重放。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/organism_capabilities.dart';

import '../../storage/database.dart';
import '../context/organism_instance_ports.dart';
import 'organism_store_support.dart';

final class OrganismActionPreferenceRow {
  const OrganismActionPreferenceRow({
    required this.ownerId,
    required this.aiProfileId,
    required this.actionId,
    required this.scopeId,
    required this.preference,
    required this.revision,
    required this.authEpoch,
    required this.createdAt,
    required this.updatedAt,
    this.isStale = false,
  });

  final String ownerId;
  final String aiProfileId;
  final String actionId;
  final String scopeId;
  final Preference preference;
  final int revision;
  final int authEpoch;
  final String createdAt;
  final String updatedAt;
  final bool isStale;

  static OrganismActionPreferenceRow fromRow(
    Map<String, Object?> row, {
    int? currentAuthEpoch,
  }) {
    final preference = organismPreferenceFromWire(
      row['preference']! as String,
    )!;
    final authEpoch = (row['auth_epoch']! as num).toInt();
    return OrganismActionPreferenceRow(
      ownerId: row['owner_id']! as String,
      aiProfileId: row['ai_profile_id']! as String,
      actionId: row['action_id']! as String,
      scopeId: row['scope_id']! as String,
      preference: preference,
      revision: (row['revision']! as num).toInt(),
      authEpoch: authEpoch,
      createdAt: row['created_at']! as String,
      updatedAt: row['updated_at']! as String,
      isStale: currentAuthEpoch != null && currentAuthEpoch != authEpoch,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'actionId': actionId,
    'scopeId': scopeId,
    'preference': preference.name,
    'revision': revision,
    'authEpoch': authEpoch,
    'isStale': isStale,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
  };
}

/// 某动作在当前时刻的四态判定视图（与 O2 `Availability` 对齐）。
final class OrganismActionPreferenceView {
  const OrganismActionPreferenceView({
    required this.actionId,
    required this.scopeId,
    required this.availability,
    required this.reason,
    required this.preference,
    required this.revision,
    required this.authEpoch,
    required this.currentAuthEpoch,
    required this.isDefault,
    required this.readOnly,
  });

  final String actionId;
  final String scopeId;
  final Availability availability;
  final String reason;

  /// 存储的偏好；无存储行或行代次失效时为安全默认值。
  final Preference preference;
  final int revision;
  final int authEpoch;
  final int currentAuthEpoch;
  final bool isDefault;

  /// 升级未 cutover 或已回滚时为 true（只读可读，写者关闭）。
  final bool readOnly;

  Map<String, Object?> toJson() => <String, Object?>{
    'actionId': actionId,
    'scopeId': scopeId,
    'availability': availability.name,
    'reason': reason,
    'preference': preference.name,
    'revision': revision,
    'authEpoch': authEpoch,
    'currentAuthEpoch': currentAuthEpoch,
    'isDefault': isDefault,
    'readOnly': readOnly,
  };
}

abstract interface class OrganismActionPreferenceStore {
  /// 读取当前生效视图；非本人实例/无权查看返回 notFound。
  Future<Result<OrganismActionPreferenceView>> read({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
    required String scopeId,
  });

  /// CAS 写入偏好；返回写入（或幂等命中）后的行。
  Future<Result<OrganismActionPreferenceRow>> write({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
    required String scopeId,
    required Preference preference,
    required int expectedRevision,
    required int expectedAuthEpoch,
  });

  /// 列出实例偏好行；`includeStale=false` 时只返回当前授权代次的行。
  Future<Result<List<OrganismActionPreferenceRow>>> listForInstance({
    required String ownerId,
    required String aiProfileId,
    bool includeStale = false,
  });
}

final class SqliteOrganismActionPreferenceStore
    implements OrganismActionPreferenceStore {
  SqliteOrganismActionPreferenceStore({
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

  static Future<OrganismActionPreferenceRow?> _rowInTx(
    Tx tx, {
    required String ownerId,
    required String aiProfileId,
    required String actionId,
    required String scopeId,
    int? currentAuthEpoch,
  }) async {
    final rows = await tx.query(
      'SELECT * FROM ai_action_preferences '
      'WHERE owner_id = ? AND ai_profile_id = ? AND action_id = ? AND scope_id = ?',
      [ownerId, aiProfileId, actionId, scopeId],
    );
    if (rows.isEmpty) return null;
    return OrganismActionPreferenceRow.fromRow(
      rows.single,
      currentAuthEpoch: currentAuthEpoch,
    );
  }

  @override
  Future<Result<OrganismActionPreferenceView>> read({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
    required String scopeId,
  }) => _database.transaction((tx) async {
    final defaultPreference = organismDefaultPreferenceFor(actionId);
    if (!_validKey(ownerId) || !_validKey(aiProfileId) || !_validKey(scopeId)) {
      return err<OrganismActionPreferenceView>(
        FailureCode.invalidArgument,
        'Invalid preference key',
      );
    }
    if (defaultPreference == null) {
      return err<OrganismActionPreferenceView>(
        FailureCode.invalidArgument,
        'Unknown organism action',
      );
    }
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) {
      return err<OrganismActionPreferenceView>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final auth = await _authorization.readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    final readOnly = !await organismWritersEnabledInTx(tx);
    final row = await _rowInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      actionId: actionId,
      scopeId: scopeId,
      currentAuthEpoch: auth.authEpoch,
    );
    if (!auth.activeGrant) {
      return ok<OrganismActionPreferenceView>(
        OrganismActionPreferenceView(
          actionId: actionId,
          scopeId: scopeId,
          availability: Availability.unavailable,
          reason: 'grant_required',
          preference: defaultPreference,
          revision: 0,
          authEpoch: 0,
          currentAuthEpoch: auth.authEpoch,
          isDefault: true,
          readOnly: readOnly,
        ),
      );
    }
    if (row == null || row.isStale) {
      final (availability, reason) = switch (defaultPreference) {
        Preference.allow => (Availability.available, 'ready'),
        Preference.ask => (
          Availability.confirmationRequired,
          row == null ? 'approval_required' : 'auth_epoch_mismatch',
        ),
        Preference.disabled => (
          Availability.ownerDisabled,
          row == null ? 'owner_disabled' : 'auth_epoch_mismatch',
        ),
      };
      return ok<OrganismActionPreferenceView>(
        OrganismActionPreferenceView(
          actionId: actionId,
          scopeId: scopeId,
          availability: availability,
          reason: reason,
          preference: defaultPreference,
          revision: row?.revision ?? 0,
          authEpoch: row?.authEpoch ?? 0,
          currentAuthEpoch: auth.authEpoch,
          isDefault: true,
          readOnly: readOnly,
        ),
      );
    }
    // 回退只读时，旧 allow 不直接展示为可执行放行（需重新确认），但撤权/关闭
    // 仍然保留为 owner_disabled——回退可读且撤权保留。
    final (
      availability,
      reason,
    ) = readOnly && row.preference == Preference.allow
        ? (Availability.confirmationRequired, 'upgrade_read_only')
        : switch (row.preference) {
            Preference.allow => (Availability.available, 'ready'),
            Preference.ask => (
              Availability.confirmationRequired,
              'approval_required',
            ),
            Preference.disabled => (
              Availability.ownerDisabled,
              'owner_disabled',
            ),
          };
    return ok<OrganismActionPreferenceView>(
      OrganismActionPreferenceView(
        actionId: actionId,
        scopeId: scopeId,
        availability: availability,
        reason: reason,
        preference: row.preference,
        revision: row.revision,
        authEpoch: row.authEpoch,
        currentAuthEpoch: auth.authEpoch,
        isDefault: false,
        readOnly: readOnly,
      ),
    );
  });

  @override
  Future<Result<OrganismActionPreferenceRow>> write({
    required String ownerId,
    required String aiProfileId,
    required String actionId,
    required String scopeId,
    required Preference preference,
    required int expectedRevision,
    required int expectedAuthEpoch,
  }) => _database.transaction((tx) async {
    if (!_validKey(ownerId) || !_validKey(aiProfileId) || !_validKey(scopeId)) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.invalidArgument,
        'Invalid preference key',
      );
    }
    if (organismCapabilityFor(actionId) == null) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.invalidArgument,
        'Unknown organism action',
      );
    }
    if (expectedRevision < 0 || expectedAuthEpoch < 1) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.invalidArgument,
        'Invalid expected revision or epoch',
      );
    }
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final auth = await _authorization.readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (!auth.activeGrant) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    if (!await organismWritersEnabledInTx(tx)) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.conflict,
        'Organism upgrade is not writable',
      );
    }
    final row = await _rowInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      actionId: actionId,
      scopeId: scopeId,
      currentAuthEpoch: auth.authEpoch,
    );
    final currentRevision = row?.revision ?? 0;
    Map<String, Object?> latest() => <String, Object?>{
      'latestRevision': currentRevision,
      'latestAuthEpoch': row?.authEpoch ?? auth.authEpoch,
      'latestPreference': row?.preference.name,
      'currentAuthEpoch': auth.authEpoch,
    };
    if (expectedAuthEpoch != auth.authEpoch) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.conflict,
        'Authorization epoch changed',
        latest(),
      );
    }
    if (expectedRevision != currentRevision) {
      return err<OrganismActionPreferenceRow>(
        FailureCode.conflict,
        'Preference revision changed',
        latest(),
      );
    }
    // 同一 epoch 相同值的重复写入是幂等 no-op，不递增修订也不产生新证据。
    if (row != null && !row.isStale && row.preference == preference) {
      return ok<OrganismActionPreferenceRow>(row);
    }
    final nowIso = organismNowIso(_clock);
    await tx.execute(
      'INSERT INTO ai_action_preferences '
      '(owner_id, ai_profile_id, action_id, scope_id, preference, revision, '
      'auth_epoch, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(owner_id, ai_profile_id, action_id, scope_id) DO UPDATE SET '
      'preference = excluded.preference, revision = excluded.revision, '
      'auth_epoch = excluded.auth_epoch, updated_at = excluded.updated_at',
      [
        ownerId,
        aiProfileId,
        actionId,
        scopeId,
        preference.name,
        currentRevision + 1,
        auth.authEpoch,
        row?.createdAt ?? nowIso,
        nowIso,
      ],
    );
    final updated = await _rowInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
      actionId: actionId,
      scopeId: scopeId,
      currentAuthEpoch: auth.authEpoch,
    );
    return ok<OrganismActionPreferenceRow>(updated!);
  });

  @override
  Future<Result<List<OrganismActionPreferenceRow>>> listForInstance({
    required String ownerId,
    required String aiProfileId,
    bool includeStale = false,
  }) => _database.transaction((tx) async {
    if (!_validKey(ownerId) || !_validKey(aiProfileId)) {
      return err<List<OrganismActionPreferenceRow>>(
        FailureCode.invalidArgument,
        'Invalid instance identifier',
      );
    }
    final identity = await canonicalInstanceInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (identity == null) {
      return err<List<OrganismActionPreferenceRow>>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final auth = await _authorization.readInTx(
      tx,
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (!auth.activeGrant) {
      return err<List<OrganismActionPreferenceRow>>(
        FailureCode.notFound,
        'Organism instance not found',
      );
    }
    final rows = await tx.query(
      'SELECT * FROM ai_action_preferences '
      'WHERE owner_id = ? AND ai_profile_id = ? '
      'ORDER BY action_id, scope_id',
      [ownerId, aiProfileId],
    );
    final mapped = [
      for (final row in rows)
        OrganismActionPreferenceRow.fromRow(
          row,
          currentAuthEpoch: auth.authEpoch,
        ),
    ];
    return ok<List<OrganismActionPreferenceRow>>([
      for (final row in mapped)
        if (includeStale || !row.isStale) row,
    ]);
  });
}
