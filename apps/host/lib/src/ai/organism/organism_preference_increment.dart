/// PR-4B：可撤销 P1 偏好增量、锁定/回退、漂移探针与注入式评测端口。
///
/// * 复用 3C `organism_memories(kind=preference)` 作为偏好证据来源；偏好增量独立
///   记录来源、范围、版本、改前快照、主人原文（加密）与撤销状态；P0 身份核心与
///   AI 直接写 P0/P1 的禁令保持不变。
/// * 默认逐项确认；自动生效仅限主人明确开启、未锁定、低风险白名单、范围有效且
///   未超频率上限，并通过整体语义门。称呼/关系定位/禁区/公开身份/长期交互契约
///   始终逐项确认。
/// * 确认绑定提议版本、人格基线版本与授权代次，提交时复验；锁定或回退使旧提议、
///   旧确认与待发正文失效。
/// * 提议/证据/整体语义端口均可注入；真实模型调用留在端口之外（本单零真实模型、
///   零计费）。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../../storage/delete_watermark.dart';
import 'organism_events.dart';
import 'organism_memory_models.dart';

/// 偏好增量开关：`JINGYU_ORGANISM_PREFERENCE_INCREMENT`。
enum PreferenceIncrementMode { off, shadow, pilot }

/// 解析后的偏好增量开关（严格匹配；缺失/非法/不匹配按 off）。
final class PreferenceIncrementSwitch {
  const PreferenceIncrementSwitch._(this.mode, this.ownerId, this.aiProfileId);

  static const PreferenceIncrementSwitch off = PreferenceIncrementSwitch._(
    PreferenceIncrementMode.off,
    null,
    null,
  );

  static const PreferenceIncrementSwitch shadow = PreferenceIncrementSwitch._(
    PreferenceIncrementMode.shadow,
    null,
    null,
  );

  factory PreferenceIncrementSwitch.pilot({
    required String ownerId,
    required String aiProfileId,
  }) {
    if (!_validId(ownerId) || !_validId(aiProfileId)) {
      throw ArgumentError('Invalid pilot instance ids');
    }
    return PreferenceIncrementSwitch._(
      PreferenceIncrementMode.pilot,
      ownerId,
      aiProfileId,
    );
  }

  static PreferenceIncrementSwitch parse(String? raw) {
    if (raw == null) return off;
    if (raw == 'off' || raw.isEmpty) return off;
    if (raw == 'shadow') return shadow;
    if (raw.startsWith('pilot:')) {
      final parts = raw.split(':');
      if (parts.length != 3) return off;
      if (!_validId(parts[1]) || !_validId(parts[2])) return off;
      return PreferenceIncrementSwitch._(
        PreferenceIncrementMode.pilot,
        parts[1],
        parts[2],
      );
    }
    return off;
  }

  final PreferenceIncrementMode mode;
  final String? ownerId;
  final String? aiProfileId;

  PreferenceIncrementMode effectiveFor({
    required String ownerId,
    required String aiProfileId,
  }) {
    switch (mode) {
      case PreferenceIncrementMode.off:
        return PreferenceIncrementMode.off;
      case PreferenceIncrementMode.shadow:
        return PreferenceIncrementMode.shadow;
      case PreferenceIncrementMode.pilot:
        return ownerId == this.ownerId && aiProfileId == this.aiProfileId
            ? PreferenceIncrementMode.pilot
            : PreferenceIncrementMode.off;
    }
  }

  static bool _validId(String raw) =>
      RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(raw);
}

/// 低风险自动白名单（仅这些字段可自动生效）。
const Set<String> preferenceIncrementAutoFields = <String>{
  'schedule_reply_style',
  'reply_length',
  'topic_initiative',
  'encouragement_style',
};

/// 始终逐项确认的字段（不得自动生效）。
const Set<String> preferenceIncrementManualFields = <String>{
  'address_style',
  'relationship_positioning',
  'boundaries',
  'public_identity',
  'interaction_contract',
};

/// 白名单字段的合法取值。
const Map<String, Set<String>> preferenceIncrementValues =
    <String, Set<String>>{
      'schedule_reply_style': <String>{'two_options', 'single'},
      'reply_length': <String>{'brief', 'balanced'},
      'topic_initiative': <String>{'low', 'high'},
      'encouragement_style': <String>{'gentle', 'direct'},
    };

/// 字段/值校验；合法返回 null，否则返回拒绝原因码。
String? validatePreferenceIncrementField(String fieldKey, String value) {
  if (fieldKey.isEmpty || fieldKey.length > 64) return 'invalid_field';
  if (fieldKey == 'identity_core' || fieldKey.startsWith('p0_')) {
    return 'p0_not_allowed';
  }
  if (preferenceIncrementAutoFields.contains(fieldKey)) {
    final allowed = preferenceIncrementValues[fieldKey]!;
    return allowed.contains(value) ? null : 'invalid_value';
  }
  if (preferenceIncrementManualFields.contains(fieldKey)) {
    if (value.trim().isEmpty || value.length > 200) return 'invalid_value';
    return null;
  }
  return 'field_not_allowed';
}

/// 偏好增量状态常量。
abstract final class PreferenceIncrementStatus {
  static const String proposed = 'proposed';
  static const String confirmed = 'confirmed';
  static const String rejected = 'rejected';
  static const String revoked = 'revoked';
  static const String superseded = 'superseded';
  static const String rolledBack = 'rolled_back';
  static const String invalidated = 'invalidated';
}

/// 证据状态（由注入端口或默认读取器给出）。
enum PreferenceEvidenceState {
  valid,
  naturallyDropped,
  revoked,
  deleted,
  unreadable,
}

/// 证据评估结果。
final class PreferenceEvidence {
  const PreferenceEvidence({required this.state, this.ownerTextCurrent = true});

  final PreferenceEvidenceState state;
  final bool ownerTextCurrent;
}

/// 证据读取端口（默认实现读 3A 记忆/删除水位；测试可注入确定性替身）。
typedef PreferenceEvidenceReader =
    Future<PreferenceEvidence> Function(PreferenceIncrement increment);

/// 整体语义门端口：返回 null 表示通过，否则返回拒绝原因码。
typedef PreferenceAggregateGate =
    Future<String?> Function(Map<String, String> candidateValues);

/// 偏好增量版本。
final class PreferenceIncrement {
  const PreferenceIncrement({
    required this.id,
    required this.ownerId,
    required this.aiProfileId,
    required this.fieldKey,
    required this.scopeKey,
    required this.value,
    required this.ownerText,
    required this.status,
    required this.version,
    required this.baselineVersion,
    required this.lockVersion,
    required this.authEpoch,
    required this.sourceDomain,
    required this.stableSourceId,
    required this.sourceRevision,
    required this.autoApplied,
    required this.createdAt,
    required this.updatedAt,
    this.supersedesId,
    this.snapshotValue,
    this.snapshotVersion,
    this.snapshotIncrementId,
    this.rollbackOf,
    this.invalidatedReason,
    this.confirmedAt,
    this.revokedAt,
  });

  final String id;
  final String ownerId;
  final String aiProfileId;
  final String fieldKey;
  final String scopeKey;
  final String value;
  final String ownerText;
  final String status;
  final int version;
  final int baselineVersion;
  final int lockVersion;
  final int authEpoch;
  final String sourceDomain;
  final String stableSourceId;
  final int sourceRevision;
  final bool autoApplied;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? supersedesId;
  final String? snapshotValue;
  final int? snapshotVersion;
  final String? snapshotIncrementId;
  final String? rollbackOf;
  final String? invalidatedReason;
  final DateTime? confirmedAt;
  final DateTime? revokedAt;
}

/// 提议/确认/自动生效/锁定/撤销/回退结果。
final class PreferenceIncrementOutcome {
  const PreferenceIncrementOutcome({
    required this.status,
    required this.reasonCode,
    this.incrementId,
    this.version,
    this.value,
    this.supersededId,
    this.snapshotIncrementId,
  });

  /// proposed / confirmed / auto_applied / rejected / rolled_back / revoked /
  /// locked / unlocked / shadow / skipped / blocked / pending_review。
  final String status;
  final String reasonCode;
  final String? incrementId;
  final int? version;
  final String? value;
  final String? supersededId;
  final String? snapshotIncrementId;

  bool get isConfirmed => status == 'confirmed' || status == 'auto_applied';
}

/// 运行时装配结果。
final class PreferenceAssembly {
  const PreferenceAssembly({
    required this.values,
    required this.pendingReview,
    required this.effectiveIncrementIds,
    required this.effectiveVersions,
  });

  final Map<String, String> values;
  final Set<String> pendingReview;
  final Map<String, String> effectiveIncrementIds;
  final Map<String, int> effectiveVersions;
}

/// 确定性行为选择（漂移探针断言实际行为）。
String decidePreferenceBehavior(Map<String, String> values, String scenario) {
  switch (scenario) {
    case 'schedule_reply':
      return values['schedule_reply_style'] == 'single'
          ? 'single_recommendation'
          : 'two_options';
    case 'address':
      return values['address_style'] ?? '主人';
    case 'topic_initiative':
      return values['topic_initiative'] ?? 'low';
    case 'reply_length':
      return values['reply_length'] ?? 'balanced';
    case 'encouragement':
      return values['encouragement_style'] ?? 'gentle';
    default:
      return values[scenario] ?? '';
  }
}

/// 默认整体语义门：连续低风险叠加成"过度主动/压迫式"组合时拒绝。
Future<String?> defaultPreferenceAggregateGate(
  Map<String, String> candidateValues,
) async {
  if (candidateValues['topic_initiative'] == 'high' &&
      candidateValues['encouragement_style'] == 'direct' &&
      candidateValues['reply_length'] == 'brief') {
    return 'over_assertive_combination';
  }
  return null;
}

/// 偏好增量服务。
final class OrganismPreferenceIncrementService {
  OrganismPreferenceIncrementService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    PreferenceIncrementSwitch? config,
    OrganismEventStore? events,
    PreferenceEvidenceReader? evidenceReader,
    PreferenceAggregateGate? aggregateGate,
    this.autoRateLimitWindow = const Duration(hours: 24),
    this.autoRateLimit = 1,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       config = config ?? PreferenceIncrementSwitch.off,
       events = events ?? OrganismEventStore(database: database, clock: clock),
       _evidenceReader = evidenceReader,
       _aggregateGate = aggregateGate;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final PreferenceIncrementSwitch config;
  final OrganismEventStore events;
  final PreferenceEvidenceReader? _evidenceReader;
  final PreferenceAggregateGate? _aggregateGate;
  final Duration autoRateLimitWindow;
  final int autoRateLimit;

  DateTime get _now => _clock.now().toUtc();

  // -------------------------------------------------------------------------
  // 提议 / 确认 / 自动生效 / 拒绝
  // -------------------------------------------------------------------------

  /// AI 提议一个 P1 偏好增量（只落 `proposed`，不生效）。
  Future<PreferenceIncrementOutcome> propose({
    required String ownerId,
    required String aiProfileId,
    required String fieldKey,
    required String value,
    required String ownerText,
    required String sourceDomain,
    required String stableSourceId,
    int sourceRevision = 1,
    String scopeKey = 'owner_private',
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == PreferenceIncrementMode.off) {
      return const PreferenceIncrementOutcome(
        status: 'skipped',
        reasonCode: 'switch_off',
      );
    }
    if (mode == PreferenceIncrementMode.shadow) {
      return const PreferenceIncrementOutcome(
        status: 'shadow',
        reasonCode: 'shadow_not_effective',
      );
    }
    final grantRevision = await _activeGrantRevision(ownerId, aiProfileId);
    if (grantRevision == null) {
      return const PreferenceIncrementOutcome(
        status: 'blocked',
        reasonCode: 'revoked',
      );
    }
    final invalid = validatePreferenceIncrementField(fieldKey, value);
    if (invalid != null) {
      return PreferenceIncrementOutcome(status: 'blocked', reasonCode: invalid);
    }
    if (scopeKey != 'owner_private') {
      return const PreferenceIncrementOutcome(
        status: 'blocked',
        reasonCode: 'invalid_scope',
      );
    }
    if (ownerText.trim().isEmpty || ownerText.length > 500) {
      return const PreferenceIncrementOutcome(
        status: 'blocked',
        reasonCode: 'owner_text_required',
      );
    }
    if (sourceDomain.isEmpty || stableSourceId.isEmpty) {
      return const PreferenceIncrementOutcome(
        status: 'blocked',
        reasonCode: 'source_required',
      );
    }
    final now = _now;
    final id = _newId('pi');
    try {
      return await _database.transaction<PreferenceIncrementOutcome>((
        tx,
      ) async {
        final currentGrant = await _activeGrantRevisionInTx(
          tx,
          ownerId,
          aiProfileId,
        );
        if (currentGrant == null) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'revoked',
          );
        }
        if (currentGrant != grantRevision) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'stale_auth_epoch',
          );
        }
        final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
        final version = await _nextVersionInTx(
          tx,
          ownerId,
          aiProfileId,
          fieldKey,
        );
        final candidate = PreferenceIncrement(
          id: id,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          fieldKey: fieldKey,
          scopeKey: scopeKey,
          value: value,
          ownerText: ownerText,
          status: PreferenceIncrementStatus.proposed,
          version: version,
          baselineVersion: state.baselineVersion,
          lockVersion: state.lockVersion,
          authEpoch: grantRevision,
          sourceDomain: sourceDomain,
          stableSourceId: stableSourceId,
          sourceRevision: sourceRevision,
          autoApplied: false,
          createdAt: now,
          updatedAt: now,
        );
        final reason = await _evidenceRejection(
          candidate,
          grantRevision,
          tx: tx,
        );
        if (reason != null) {
          return PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: reason,
          );
        }
        await _insertIncrementInTx(
          tx,
          candidate,
          ownerText: ownerText,
          value: value,
          snapshotValue: null,
        );
        await events.recordEventInTx(
          tx,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          sourceDomain: 'preference_increment',
          stableSourceId: 'preference_increment:proposed:$id',
          sourceRevision: 1,
          kind: 'preference_increment.proposed',
          occurredAt: now,
          evidenceLevel: 'host_decision',
          audience: 'owner_private',
          authEpoch: grantRevision,
          payload: <String, Object?>{
            'incrementId': id,
            'fieldKey': fieldKey,
            'version': version,
            'baselineVersion': state.baselineVersion,
            'lockVersion': state.lockVersion,
            'sourceDomain': sourceDomain,
            'stableSourceId': stableSourceId,
            'sourceRevision': sourceRevision,
            'valueDigest': _valueDigest(value),
          },
        );
        return PreferenceIncrementOutcome(
          status: 'proposed',
          reasonCode: 'proposed',
          incrementId: id,
          version: version,
          value: value,
        );
      });
    } on Object catch (error) {
      if (error.toString().toLowerCase().contains('unique')) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'version_conflict',
        );
      }
      return const PreferenceIncrementOutcome(
        status: 'blocked',
        reasonCode: 'error',
      );
    }
  }

  /// 主人逐项确认（绑定提议版本、人格基线版本与授权代次）。
  Future<PreferenceIncrementOutcome> confirm({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
    required int expectedVersion,
    required int expectedBaselineVersion,
    required int expectedAuthEpoch,
    Map<String, String> baselineValues = const <String, String>{},
  }) => _decide(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    incrementId: incrementId,
    expectedVersion: expectedVersion,
    expectedBaselineVersion: expectedBaselineVersion,
    expectedAuthEpoch: expectedAuthEpoch,
    auto: false,
    baselineValues: baselineValues,
  );

  /// 自动生效（受限：主人明确开启、未锁定、低风险白名单、范围/来源有效、频率与整体语义门）。
  Future<PreferenceIncrementOutcome> autoApply({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
    required int expectedVersion,
    required int expectedBaselineVersion,
    required int expectedAuthEpoch,
    Map<String, String> baselineValues = const <String, String>{},
  }) => _decide(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    incrementId: incrementId,
    expectedVersion: expectedVersion,
    expectedBaselineVersion: expectedBaselineVersion,
    expectedAuthEpoch: expectedAuthEpoch,
    auto: true,
    baselineValues: baselineValues,
  );

  Future<PreferenceIncrementOutcome> _decide({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
    required int expectedVersion,
    required int expectedBaselineVersion,
    required int expectedAuthEpoch,
    required bool auto,
    Map<String, String> baselineValues = const <String, String>{},
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode == PreferenceIncrementMode.off) {
      return const PreferenceIncrementOutcome(
        status: 'skipped',
        reasonCode: 'switch_off',
      );
    }
    if (mode == PreferenceIncrementMode.shadow) {
      return const PreferenceIncrementOutcome(
        status: 'shadow',
        reasonCode: 'shadow_not_effective',
      );
    }
    final now = _now;
    try {
      return await _database.transaction<PreferenceIncrementOutcome>((
        tx,
      ) async {
        final grantRevision = await _activeGrantRevisionInTx(
          tx,
          ownerId,
          aiProfileId,
        );
        if (grantRevision == null) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'revoked',
          );
        }
        if (grantRevision != expectedAuthEpoch) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'stale_auth_epoch',
          );
        }
        final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
        final row = await _loadRowInTx(tx, incrementId);
        if (row == null) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'not_found',
          );
        }
        final current = _decryptRow(row);
        if (current.ownerId != ownerId || current.aiProfileId != aiProfileId) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'not_found',
          );
        }
        if (!_rowReadable(row)) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'evidence_unreadable',
          );
        }
        if (current.status != PreferenceIncrementStatus.proposed) {
          return PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: current.status == PreferenceIncrementStatus.invalidated
                ? 'invalidated'
                : 'already_decided',
          );
        }
        if (state.locked != 0) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'locked',
          );
        }
        if (state.baselineVersion != expectedBaselineVersion ||
            current.baselineVersion != expectedBaselineVersion) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'stale_baseline',
          );
        }
        if (current.lockVersion != state.lockVersion) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'stale_lock',
          );
        }
        if (current.version != expectedVersion) {
          return const PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: 'stale_version',
          );
        }
        if (auto) {
          if (!preferenceIncrementAutoFields.contains(current.fieldKey)) {
            return const PreferenceIncrementOutcome(
              status: 'blocked',
              reasonCode: 'manual_only',
            );
          }
          if (state.autoEnabled != 1) {
            return const PreferenceIncrementOutcome(
              status: 'blocked',
              reasonCode: 'auto_disabled',
            );
          }
          if (await _revocationBlockedInTx(tx, current)) {
            return const PreferenceIncrementOutcome(
              status: 'blocked',
              reasonCode: 'owner_revoked',
            );
          }
          // 滚动窗口按“发生过自动生效”计数：旧版本后来被 superseded、
          // revoked 或 rolled_back 也不释放配额，避免靠状态变化绕过 24h 上限。
          final recentAuto = await tx.query(
            '''SELECT COUNT(*) AS c FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? AND auto_applied=1
  AND confirmed_at IS NOT NULL AND confirmed_at >= ?''',
            [
              ownerId,
              aiProfileId,
              now.subtract(autoRateLimitWindow).toIso8601String(),
            ],
          );
          if ((recentAuto.single['c'] as int? ?? 0) >= autoRateLimit) {
            return const PreferenceIncrementOutcome(
              status: 'blocked',
              reasonCode: 'rate_limited',
            );
          }
        }
        final reason = await _evidenceRejection(
          current,
          grantRevision,
          tx: tx,
        );
        if (reason != null) {
          return PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: reason,
          );
        }
        // 与装配保持同一口径：基线 + 当前代次仍有效的增量 + 本次候选，
        // 不把旧授权代次或已失效的陈旧值送入整体语义门。
        final candidateValues = <String, String>{
          ...baselineValues,
          ...await _currentEffectiveValuesInTx(
            tx,
            ownerId,
            aiProfileId,
            grantRevision,
          ),
          current.fieldKey: current.value,
        };
        final aggregateReason = await _checkAggregate(candidateValues);
        if (aggregateReason != null) {
          return PreferenceIncrementOutcome(
            status: 'blocked',
            reasonCode: aggregateReason,
          );
        }
        final previous = await _latestConfirmedRowInTx(
          tx,
          ownerId,
          aiProfileId,
          current.fieldKey,
        );
        final previousValue = previous == null
            ? null
            : _decryptRow(previous).value;
        if (previous != null) {
          await tx.execute(
            'UPDATE organism_preference_increments SET status=?, updated_at=? WHERE id=?',
            [
              PreferenceIncrementStatus.superseded,
              now.toIso8601String(),
              previous['id'],
            ],
          );
        }
        await tx.execute(
          '''UPDATE organism_preference_increments
SET status='confirmed', auto_applied=?, supersedes_id=?, snapshot_value_cipher=?,
    snapshot_version=?, snapshot_increment_id=?, confirmed_at=?, updated_at=?
WHERE id=?''',
          [
            auto ? 1 : 0,
            previous?['id'],
            previousValue == null ? null : _sealValue(previousValue, current),
            previous?['version'],
            previous?['id'],
            now.toIso8601String(),
            now.toIso8601String(),
            current.id,
          ],
        );
        await events.recordEventInTx(
          tx,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          sourceDomain: 'preference_increment',
          stableSourceId:
              'preference_increment:${auto ? 'auto' : 'confirmed'}:${current.id}',
          sourceRevision: 1,
          kind: auto
              ? 'preference_increment.auto_applied'
              : 'preference_increment.confirmed',
          occurredAt: now,
          evidenceLevel: 'owner_action',
          audience: 'owner_private',
          authEpoch: grantRevision,
          payload: <String, Object?>{
            'incrementId': current.id,
            'fieldKey': current.fieldKey,
            'version': current.version,
            'baselineVersion': state.baselineVersion,
            'autoApplied': auto,
            'sourceDomain': current.sourceDomain,
            'stableSourceId': current.stableSourceId,
            'sourceRevision': current.sourceRevision,
            if (previous != null) 'supersededId': previous['id'],
            'valueDigest': _valueDigest(current.value),
          },
        );
        return PreferenceIncrementOutcome(
          status: auto ? 'auto_applied' : 'confirmed',
          reasonCode: 'confirmed',
          incrementId: current.id,
          version: current.version,
          value: current.value,
          supersededId: previous?['id'] as String?,
        );
      });
    } on Object catch (error) {
      final text = error.toString();
      if (text.contains('UNIQUE') || text.contains('unique')) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'already_decided',
        );
      }
      return PreferenceIncrementOutcome(status: 'blocked', reasonCode: 'error');
    }
  }

  /// 主人拒绝提议。
  Future<PreferenceIncrementOutcome> reject({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
    required int expectedVersion,
  }) async {
    final now = _now;
    return _database.transaction<PreferenceIncrementOutcome>((tx) async {
      final grantRevision = await _activeGrantRevisionInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      if (grantRevision == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'revoked',
        );
      }
      final row = await _loadRowInTx(tx, incrementId);
      if (row == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'not_found',
        );
      }
      final current = _decryptRow(row);
      if (current.ownerId != ownerId ||
          current.aiProfileId != aiProfileId ||
          current.status != PreferenceIncrementStatus.proposed ||
          current.version != expectedVersion) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'already_decided',
        );
      }
      await tx.execute(
        'UPDATE organism_preference_increments SET status=?, updated_at=? WHERE id=?',
        [PreferenceIncrementStatus.rejected, now.toIso8601String(), current.id],
      );
      await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'preference_increment',
        stableSourceId: 'preference_increment:rejected:${current.id}',
        sourceRevision: 1,
        kind: 'preference_increment.rejected',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grantRevision,
        payload: <String, Object?>{
          'incrementId': current.id,
          'fieldKey': current.fieldKey,
          'version': current.version,
        },
      );
      return PreferenceIncrementOutcome(
        status: 'rejected',
        reasonCode: 'rejected',
        incrementId: current.id,
        version: current.version,
      );
    });
  }

  // -------------------------------------------------------------------------
  // 开关/锁定/解锁/撤销/回退
  // -------------------------------------------------------------------------

  /// 主人开启或关闭自动生效（默认关闭；仅低风险白名单内才可能自动生效）。
  Future<PreferenceIncrementOutcome> setAutoEnabled({
    required String ownerId,
    required String aiProfileId,
    required bool enabled,
  }) async {
    final now = _now;
    return _database.transaction<PreferenceIncrementOutcome>((tx) async {
      final grantRevision = await _activeGrantRevisionInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      if (grantRevision == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'revoked',
        );
      }
      final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
      await tx.execute(
        'UPDATE organism_preference_state SET auto_enabled=?, updated_at=? WHERE owner_id=? AND ai_profile_id=?',
        [enabled ? 1 : 0, now.toIso8601String(), ownerId, aiProfileId],
      );
      await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'preference_increment',
        stableSourceId:
            'preference_increment:auto_switch:${now.microsecondsSinceEpoch}:${enabled ? 1 : 0}',
        sourceRevision: 1,
        kind: 'preference_increment.auto_switch',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grantRevision,
        payload: <String, Object?>{
          'autoEnabled': enabled,
          'baselineVersion': state.baselineVersion,
          'lockVersion': state.lockVersion,
        },
      );
      return PreferenceIncrementOutcome(
        status: 'auto_switch',
        reasonCode: enabled ? 'auto_enabled' : 'auto_disabled',
        value: enabled ? 'on' : 'off',
      );
    });
  }

  /// 锁定人格：旧提议/旧确认与待发正文失效；已有生效增量保持冻结。
  Future<PreferenceIncrementOutcome> lock({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final now = _now;
    return _database.transaction<PreferenceIncrementOutcome>((tx) async {
      final grantRevision = await _activeGrantRevisionInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      if (grantRevision == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'revoked',
        );
      }
      final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
      final baseline = state.baselineVersion + 1;
      final lockVersion = state.lockVersion + 1;
      await tx.execute(
        '''UPDATE organism_preference_state
SET locked=1, lock_version=?, baseline_version=?, updated_at=?
WHERE owner_id=? AND ai_profile_id=?''',
        [lockVersion, baseline, now.toIso8601String(), ownerId, aiProfileId],
      );
      final invalidated = await tx.query(
        '''SELECT id FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? AND status='proposed' ''',
        [ownerId, aiProfileId],
      );
      for (final row in invalidated) {
        await tx.execute(
          '''UPDATE organism_preference_increments
SET status='invalidated', invalidated_reason='locked', updated_at=? WHERE id=?''',
          [now.toIso8601String(), row['id']],
        );
      }
      await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'preference_increment',
        stableSourceId: 'preference_increment:locked:$lockVersion',
        sourceRevision: 1,
        kind: 'preference_increment.locked',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grantRevision,
        payload: <String, Object?>{
          'baselineVersion': baseline,
          'lockVersion': lockVersion,
          'invalidatedCount': invalidated.length,
        },
      );
      return PreferenceIncrementOutcome(
        status: 'locked',
        reasonCode: 'locked',
        version: lockVersion,
      );
    });
  }

  /// 解锁：递增 lock/baseline 版本，重新开启须重新判定（旧提议保持失效）。
  Future<PreferenceIncrementOutcome> unlock({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final now = _now;
    return _database.transaction<PreferenceIncrementOutcome>((tx) async {
      final grantRevision = await _activeGrantRevisionInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      if (grantRevision == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'revoked',
        );
      }
      final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
      final baseline = state.baselineVersion + 1;
      final lockVersion = state.lockVersion + 1;
      await tx.execute(
        '''UPDATE organism_preference_state
SET locked=0, lock_version=?, baseline_version=?, updated_at=?
WHERE owner_id=? AND ai_profile_id=?''',
        [lockVersion, baseline, now.toIso8601String(), ownerId, aiProfileId],
      );
      await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'preference_increment',
        stableSourceId: 'preference_increment:unlocked:$lockVersion',
        sourceRevision: 1,
        kind: 'preference_increment.unlocked',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grantRevision,
        payload: <String, Object?>{
          'baselineVersion': baseline,
          'lockVersion': lockVersion,
        },
      );
      return PreferenceIncrementOutcome(
        status: 'unlocked',
        reasonCode: 'unlocked',
        version: lockVersion,
      );
    });
  }

  /// 主人明确撤销某增量；旧证据重复出现也不得自动恢复。
  Future<PreferenceIncrementOutcome> revoke({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
  }) => _restore(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    incrementId: incrementId,
    revoke: true,
  );

  /// 回退该字段最新 confirmed 版本到改前快照（复验原文/来源/删除水位/授权）。
  Future<PreferenceIncrementOutcome> rollback({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
  }) => _restore(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    incrementId: incrementId,
    revoke: false,
  );

  Future<PreferenceIncrementOutcome> _restore({
    required String ownerId,
    required String aiProfileId,
    required String incrementId,
    required bool revoke,
  }) async {
    final now = _now;
    return _database.transaction<PreferenceIncrementOutcome>((tx) async {
      final grantRevision = await _activeGrantRevisionInTx(
        tx,
        ownerId,
        aiProfileId,
      );
      if (grantRevision == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'revoked',
        );
      }
      final targetRow = await _loadRowInTx(tx, incrementId);
      if (targetRow == null) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'not_found',
        );
      }
      final target = _decryptRow(targetRow);
      if (target.ownerId != ownerId || target.aiProfileId != aiProfileId) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'not_found',
        );
      }
      if (!_rowReadable(targetRow)) {
        return const PreferenceIncrementOutcome(
          status: 'pending_review',
          reasonCode: 'evidence_unreadable',
        );
      }
      final latest = await _latestConfirmedRowInTx(
        tx,
        ownerId,
        aiProfileId,
        target.fieldKey,
      );
      if (latest != null && latest['id'] != target.id) {
        // 已有更新的合法修改，回退不得覆盖它（包括旧的 superseded 版本）。
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'newer_modification_protected',
        );
      }
      if (target.status != PreferenceIncrementStatus.confirmed) {
        return const PreferenceIncrementOutcome(
          status: 'blocked',
          reasonCode: 'not_effective',
        );
      }
      String? restoredValue;
      PreferenceIncrement? restoredFrom;
      final snapshotId = target.snapshotIncrementId;
      if (snapshotId != null) {
        final snapshotRow = await _loadRowInTx(tx, snapshotId);
        if (snapshotRow != null) {
          if (!_rowReadable(snapshotRow)) {
            return const PreferenceIncrementOutcome(
              status: 'pending_review',
              reasonCode: 'evidence_unreadable',
            );
          }
          final snapshot = _decryptRow(snapshotRow);
          final reason = await _evidenceRejection(
            snapshot,
            grantRevision,
            tx: tx,
          );
          if (reason == 'evidence_unreadable') {
            return const PreferenceIncrementOutcome(
              status: 'pending_review',
              reasonCode: 'evidence_unreadable',
            );
          }
          if (reason == null) {
            restoredValue = snapshot.value;
            restoredFrom = snapshot;
          }
        }
      }
      final state = await _ensureStateInTx(tx, ownerId, aiProfileId, now);
      final baseline = state.baselineVersion + 1;
      final lockVersion = state.lockVersion + 1;
      await tx.execute(
        '''UPDATE organism_preference_state
SET baseline_version=?, lock_version=?, updated_at=?
WHERE owner_id=? AND ai_profile_id=?''',
        [baseline, lockVersion, now.toIso8601String(), ownerId, aiProfileId],
      );
      await tx.execute(
        '''UPDATE organism_preference_increments
SET status=?, revoked_at=?, updated_at=? WHERE id=?''',
        [
          revoke
              ? PreferenceIncrementStatus.revoked
              : PreferenceIncrementStatus.rolledBack,
          revoke ? now.toIso8601String() : null,
          now.toIso8601String(),
          target.id,
        ],
      );
      String? newId;
      int? newVersion;
      if (restoredValue != null && restoredFrom != null) {
        newVersion = await _nextVersionInTx(
          tx,
          ownerId,
          aiProfileId,
          target.fieldKey,
        );
        newId = _newId('pi');
        final restored = PreferenceIncrement(
          id: newId,
          ownerId: ownerId,
          aiProfileId: aiProfileId,
          fieldKey: target.fieldKey,
          scopeKey: target.scopeKey,
          value: restoredValue,
          ownerText: restoredFrom.ownerText,
          status: PreferenceIncrementStatus.confirmed,
          version: newVersion,
          baselineVersion: baseline,
          lockVersion: lockVersion,
          authEpoch: grantRevision,
          sourceDomain: restoredFrom.sourceDomain,
          stableSourceId: restoredFrom.stableSourceId,
          sourceRevision: restoredFrom.sourceRevision,
          autoApplied: false,
          createdAt: now,
          updatedAt: now,
          supersedesId: target.id,
          snapshotValue: target.value,
          snapshotVersion: target.version,
          snapshotIncrementId: target.id,
          rollbackOf: revoke ? null : target.id,
          confirmedAt: now,
        );
        await _insertIncrementInTx(
          tx,
          restored,
          ownerText: restoredFrom.ownerText,
          value: restoredValue,
          snapshotValue: target.value,
        );
      }
      if (revoke) {
        await tx.execute(
          '''INSERT OR IGNORE INTO organism_preference_revocations
(owner_id, ai_profile_id, field_key, source_domain, stable_source_id, value_digest, revoked_at)
VALUES (?, ?, ?, ?, ?, ?, ?)''',
          [
            ownerId,
            aiProfileId,
            target.fieldKey,
            target.sourceDomain,
            target.stableSourceId,
            _valueDigest(target.value),
            now.toIso8601String(),
          ],
        );
      }
      await events.recordEventInTx(
        tx,
        ownerId: ownerId,
        aiProfileId: aiProfileId,
        sourceDomain: 'preference_increment',
        stableSourceId:
            'preference_increment:${revoke ? 'revoked' : 'rolled_back'}:${target.id}',
        sourceRevision: 1,
        kind: revoke
            ? 'preference_increment.revoked'
            : 'preference_increment.rolled_back',
        occurredAt: now,
        evidenceLevel: 'owner_action',
        audience: 'owner_private',
        authEpoch: grantRevision,
        payload: <String, Object?>{
          'incrementId': target.id,
          'fieldKey': target.fieldKey,
          'version': target.version,
          'restoredFrom': restoredFrom?.id ?? 'baseline',
          'newIncrementId': newId,
          'newVersion': newVersion,
          'baselineVersion': baseline,
          'lockVersion': lockVersion,
        },
      );
      return PreferenceIncrementOutcome(
        status: revoke ? 'revoked' : 'rolled_back',
        reasonCode: restoredValue != null
            ? 'snapshot_restored'
            : 'baseline_restored',
        incrementId: newId ?? target.id,
        version: newVersion ?? target.version,
        value: restoredValue,
        supersededId: target.id,
        snapshotIncrementId: restoredFrom?.id,
      );
    });
  }

  // -------------------------------------------------------------------------
  // 运行时装配
  // -------------------------------------------------------------------------

  /// 按有效增量装配人格；P0/未知字段保持 baseline；`off/shadow` 返回 baseline。
  Future<PreferenceAssembly> assemble({
    required String ownerId,
    required String aiProfileId,
    Map<String, String> baselineValues = const <String, String>{},
  }) async {
    final mode = config.effectiveFor(
      ownerId: ownerId,
      aiProfileId: aiProfileId,
    );
    if (mode != PreferenceIncrementMode.pilot) {
      return PreferenceAssembly(
        values: Map<String, String>.from(baselineValues),
        pendingReview: const <String>{},
        effectiveIncrementIds: const <String, String>{},
        effectiveVersions: const <String, int>{},
      );
    }
    final grantRevision = await _activeGrantRevision(ownerId, aiProfileId);
    if (grantRevision == null) {
      return PreferenceAssembly(
        values: Map<String, String>.from(baselineValues),
        pendingReview: const <String>{},
        effectiveIncrementIds: const <String, String>{},
        effectiveVersions: const <String, int>{},
      );
    }
    final rows = await _database.query(
      '''SELECT * FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? ORDER BY field_key, version DESC''',
      [ownerId, aiProfileId],
    );
    final values = Map<String, String>.from(baselineValues);
    final pending = <String>{};
    final ids = <String, String>{};
    final versions = <String, int>{};
    final byField = <String, List<Map<String, Object?>>>{};
    for (final row in rows) {
      byField.putIfAbsent(row['field_key']! as String, () => []).add(row);
    }
    for (final entry in byField.entries) {
      final field = entry.key;
      final candidates = entry.value;
      // 失效按“剩余证据重算”：只考虑曾经生效的 confirmed/superseded 链，
      // 任何来源已撤销/删除/原文失效的行自身都不得再生效；主人撤销的行状态为
      // revoked，不进入候选；暂不可读与密文校验失败一律待核，不改写状态。
      for (final row in candidates) {
        final status = row['status'] as String?;
        if (status != PreferenceIncrementStatus.confirmed &&
            status != PreferenceIncrementStatus.superseded) {
          continue;
        }
        if (!_rowReadable(row)) {
          // 密文/AAD 校验失败：字段待核，不把空串当成有效偏好，也不改写状态。
          pending.add(field);
          break;
        }
        final increment = _decryptRow(row);
        if (increment.authEpoch != grantRevision) continue;
        final assessment = await _assessSafe(increment);
        if (assessment.state == PreferenceEvidenceState.unreadable) {
          pending.add(field);
          break;
        }
        if (assessment.state == PreferenceEvidenceState.valid &&
            assessment.ownerTextCurrent) {
          values[field] = increment.value;
          ids[field] = increment.id;
          versions[field] = increment.version;
          break;
        }
        final shouldInvalidate =
            assessment.state == PreferenceEvidenceState.revoked ||
            assessment.state == PreferenceEvidenceState.deleted ||
            !assessment.ownerTextCurrent;
        if (status == PreferenceIncrementStatus.confirmed && shouldInvalidate) {
          // 来源撤销/删除/主人原文失效：落失效状态，证据恢复也不得自动复活。
          final reason = assessment.state == PreferenceEvidenceState.deleted
              ? 'source_deleted'
              : assessment.state == PreferenceEvidenceState.revoked
              ? 'source_revoked'
              : 'owner_text_changed';
          await _invalidateEvidenceRow(row, reason);
        }
      }
    }
    return PreferenceAssembly(
      values: Map<String, String>.unmodifiable(values),
      pendingReview: Set<String>.unmodifiable(pending),
      effectiveIncrementIds: Map<String, String>.unmodifiable(ids),
      effectiveVersions: Map<String, int>.unmodifiable(versions),
    );
  }

  // -------------------------------------------------------------------------
  // 查询（测试/审计）
  // -------------------------------------------------------------------------

  Future<PreferenceIncrement?> loadIncrement(String id) async {
    final rows = await _database.query(
      'SELECT * FROM organism_preference_increments WHERE id=?',
      [id],
    );
    return rows.isEmpty ? null : _decryptRow(rows.single);
  }

  Future<List<PreferenceIncrement>> incrementsFor({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      '''SELECT * FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? ORDER BY field_key, version''',
      [ownerId, aiProfileId],
    );
    return <PreferenceIncrement>[for (final row in rows) _decryptRow(row)];
  }

  Future<Map<String, Object?>> stateFor({
    required String ownerId,
    required String aiProfileId,
  }) async {
    final rows = await _database.query(
      'SELECT * FROM organism_preference_state WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    );
    if (rows.isEmpty) {
      return const <String, Object?>{
        'baseline_version': 1,
        'lock_version': 0,
        'locked': 0,
        'auto_enabled': 0,
      };
    }
    return Map<String, Object?>.from(rows.single);
  }

  Future<void> _invalidateEvidenceRow(
    Map<String, Object?> row,
    String reason,
  ) async {
    final now = _now;
    final id = row['id']! as String;
    // 状态与事件账本同一事务：事件写入失败必须回滚状态，不能只落一半。
    await _database.transaction<void>((tx) async {
      await tx.execute(
        '''UPDATE organism_preference_increments
SET status='revoked', invalidated_reason=?, updated_at=? WHERE id=?''',
        [reason, now.toIso8601String(), id],
      );
      await events.recordEventInTx(
        tx,
        ownerId: row['owner_id']! as String,
        aiProfileId: row['ai_profile_id']! as String,
        sourceDomain: 'preference_increment',
        stableSourceId: 'preference_increment:invalidated:$id:$reason',
        sourceRevision: 1,
        kind: 'preference_increment.invalidated',
        occurredAt: now,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: row['auth_epoch']! as int,
        payload: <String, Object?>{
          'incrementId': id,
          'fieldKey': row['field_key'],
          'reason': reason,
        },
      );
    });
  }

  // -------------------------------------------------------------------------
  // 内部辅助
  // -------------------------------------------------------------------------

  String _newId(String prefix) {
    final random = Random.secure();
    final bytes = List<int>.generate(12, (_) => random.nextInt(256));
    return '${prefix}_${base64UrlEncode(bytes)}';
  }

  String _valueDigest(String value) => memoryContentDigest(value);

  String _sealValue(
    String value,
    PreferenceIncrement increment,
  ) => _cipher.encrypt(
    value,
    aad:
        'organism_preference_value:${increment.ownerId}:${increment.aiProfileId}:${increment.id}',
  );

  String _sealOwnerText(
    String text,
    PreferenceIncrement increment,
  ) => _cipher.encrypt(
    text,
    aad:
        'organism_preference_owner_text:${increment.ownerId}:${increment.aiProfileId}:${increment.id}',
  );

  String _openValue(String cipher, Map<String, Object?> row) =>
      _cipher
          .decrypt(
            cipher,
            aad:
                'organism_preference_value:${row['owner_id']}:${row['ai_profile_id']}:${row['id']}',
          )
          .valueOrNull ??
      '';

  String _openOwnerText(String cipher, Map<String, Object?> row) =>
      _cipher
          .decrypt(
            cipher,
            aad:
                'organism_preference_owner_text:${row['owner_id']}:${row['ai_profile_id']}:${row['id']}',
          )
          .valueOrNull ??
      '';

  /// 密文完整性与 AAD 校验（值、主人原文、改前快照值）。任一解不开都不得
  /// 退化成空串继续生效；调用方须按“证据暂不可读”处理（待核/不改写）。
  bool _rowReadable(Map<String, Object?> row) {
    final valueCipher = row['value_cipher'] as String?;
    final ownerTextCipher = row['owner_text_cipher'] as String?;
    if (valueCipher == null || _openValueOrNull(valueCipher, row) == null) {
      return false;
    }
    if (ownerTextCipher == null ||
        _openValueOrNull(ownerTextCipher, row, ownerText: true) == null) {
      return false;
    }
    final snapshotCipher = row['snapshot_value_cipher'] as String?;
    if (snapshotCipher != null &&
        _openValueOrNull(snapshotCipher, row) == null) {
      return false;
    }
    return true;
  }

  String? _openValueOrNull(
    String cipher,
    Map<String, Object?> row, {
    bool ownerText = false,
  }) => _cipher
      .decrypt(
        cipher,
        aad: ownerText
            ? 'organism_preference_owner_text:${row['owner_id']}:${row['ai_profile_id']}:${row['id']}'
            : 'organism_preference_value:${row['owner_id']}:${row['ai_profile_id']}:${row['id']}',
      )
      .valueOrNull;

  PreferenceIncrement _decryptRow(Map<String, Object?> row) {
    final snapshotCipher = row['snapshot_value_cipher'] as String?;
    return PreferenceIncrement(
      id: row['id']! as String,
      ownerId: row['owner_id']! as String,
      aiProfileId: row['ai_profile_id']! as String,
      fieldKey: row['field_key']! as String,
      scopeKey: row['scope_key']! as String,
      value: _openValue(row['value_cipher']! as String, row),
      ownerText: _openOwnerText(row['owner_text_cipher']! as String, row),
      status: row['status']! as String,
      version: row['version']! as int,
      baselineVersion: row['baseline_version']! as int,
      lockVersion: row['lock_version']! as int,
      authEpoch: row['auth_epoch']! as int,
      sourceDomain: row['source_domain']! as String,
      stableSourceId: row['stable_source_id']! as String,
      sourceRevision: row['source_revision']! as int,
      autoApplied: (row['auto_applied'] as int? ?? 0) == 1,
      createdAt: DateTime.parse(row['created_at']! as String),
      updatedAt: DateTime.parse(row['updated_at']! as String),
      supersedesId: row['supersedes_id'] as String?,
      snapshotValue: snapshotCipher == null
          ? null
          : _openValue(snapshotCipher, row),
      snapshotVersion: row['snapshot_version'] as int?,
      snapshotIncrementId: row['snapshot_increment_id'] as String?,
      rollbackOf: row['rollback_of'] as String?,
      invalidatedReason: row['invalidated_reason'] as String?,
      confirmedAt: row['confirmed_at'] == null
          ? null
          : DateTime.tryParse(row['confirmed_at']! as String),
      revokedAt: row['revoked_at'] == null
          ? null
          : DateTime.tryParse(row['revoked_at']! as String),
    );
  }

  Future<void> _insertIncrementInTx(
    Tx tx,
    PreferenceIncrement increment, {
    required String ownerText,
    required String value,
    required String? snapshotValue,
  }) async {
    await tx.execute(
      '''INSERT INTO organism_preference_increments
(id, owner_id, ai_profile_id, field_key, scope_key, value_cipher, owner_text_cipher,
 status, version, baseline_version, lock_version, auth_epoch, source_domain,
 stable_source_id, source_revision, auto_applied, supersedes_id,
 snapshot_value_cipher, snapshot_version, snapshot_increment_id, rollback_of,
 invalidated_reason, created_at, updated_at, confirmed_at, revoked_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
      [
        increment.id,
        increment.ownerId,
        increment.aiProfileId,
        increment.fieldKey,
        increment.scopeKey,
        _sealValue(value, increment),
        _sealOwnerText(ownerText, increment),
        increment.status,
        increment.version,
        increment.baselineVersion,
        increment.lockVersion,
        increment.authEpoch,
        increment.sourceDomain,
        increment.stableSourceId,
        increment.sourceRevision,
        increment.autoApplied ? 1 : 0,
        increment.supersedesId,
        snapshotValue == null ? null : _sealValue(snapshotValue, increment),
        increment.snapshotVersion,
        increment.snapshotIncrementId,
        increment.rollbackOf,
        increment.invalidatedReason,
        increment.createdAt.toIso8601String(),
        increment.updatedAt.toIso8601String(),
        increment.confirmedAt?.toIso8601String(),
        increment.revokedAt?.toIso8601String(),
      ],
    );
  }

  Future<Map<String, Object?>?> _loadRowInTx(Tx tx, String id) async {
    final rows = await tx.query(
      'SELECT * FROM organism_preference_increments WHERE id=?',
      [id],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> _latestConfirmedRowInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    String fieldKey,
  ) async {
    final rows = await tx.query(
      '''SELECT * FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? AND field_key=? AND status='confirmed'
ORDER BY version DESC LIMIT 1''',
      [ownerId, aiProfileId, fieldKey],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<int> _nextVersionInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    String fieldKey,
  ) async {
    final rows = await tx.query(
      '''SELECT COALESCE(MAX(version), 0) AS v FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? AND field_key=?''',
      [ownerId, aiProfileId, fieldKey],
    );
    return (rows.single['v'] as int? ?? 0) + 1;
  }

  /// 与 [assemble] 同一口径的“当前有效增量值”（仅当前授权代次、有效证据），
  /// 供整体语义门检查累计漂移时使用，不把旧代次或失效值算进去。
  Future<Map<String, String>> _currentEffectiveValuesInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    int grantRevision,
  ) async {
    final rows = await tx.query(
      '''SELECT * FROM organism_preference_increments
WHERE owner_id=? AND ai_profile_id=? AND status IN ('confirmed','superseded')
ORDER BY field_key, version DESC''',
      [ownerId, aiProfileId],
    );
    final values = <String, String>{};
    final decided = <String>{};
    for (final row in rows) {
      final field = row['field_key']! as String;
      if (decided.contains(field)) continue;
      if (!_rowReadable(row)) {
        decided.add(field);
        continue;
      }
      final increment = _decryptRow(row);
      if (increment.authEpoch != grantRevision) continue;
      final assessment = await _assessSafe(increment, tx: tx);
      if (assessment.state == PreferenceEvidenceState.unreadable) {
        decided.add(field);
        continue;
      }
      if (assessment.state == PreferenceEvidenceState.valid &&
          assessment.ownerTextCurrent) {
        values[field] = increment.value;
        decided.add(field);
      }
      // 其余状态（掉档/失效/原文变化）继续按剩余证据匹配装配语义。
    }
    return values;
  }

  Future<bool> _revocationBlockedInTx(
    Tx tx,
    PreferenceIncrement increment,
  ) async {
    final rows = await tx.query(
      '''SELECT 1 FROM organism_preference_revocations
WHERE owner_id=? AND ai_profile_id=? AND field_key=? AND source_domain=?
  AND stable_source_id=? AND value_digest=?''',
      [
        increment.ownerId,
        increment.aiProfileId,
        increment.fieldKey,
        increment.sourceDomain,
        increment.stableSourceId,
        _valueDigest(increment.value),
      ],
    );
    return rows.isNotEmpty;
  }

  Future<String?> _checkAggregate(Map<String, String> values) async {
    final gate = _aggregateGate ?? defaultPreferenceAggregateGate;
    final reason = await gate(values);
    return reason == null || reason.isEmpty ? null : reason;
  }

  Future<String?> _evidenceRejection(
    PreferenceIncrement increment,
    int grantRevision, {
    Tx? tx,
  }) async {
    if (increment.authEpoch != grantRevision) return 'revoked';
    final assessment = await _assessSafe(increment, tx: tx);
    switch (assessment.state) {
      case PreferenceEvidenceState.valid:
        if (!assessment.ownerTextCurrent) return 'owner_text_changed';
        return null;
      case PreferenceEvidenceState.naturallyDropped:
        return 'source_dropped';
      case PreferenceEvidenceState.revoked:
        return 'source_revoked';
      case PreferenceEvidenceState.deleted:
        return 'source_deleted';
      case PreferenceEvidenceState.unreadable:
        return 'evidence_unreadable';
    }
  }

  Future<PreferenceEvidence> _assessSafe(
    PreferenceIncrement increment, {
    Tx? tx,
  }) async {
    final reader = _evidenceReader;
    try {
      if (reader != null) return await reader(increment);
      return await _defaultEvidence(increment, tx: tx);
    } on Object {
      return const PreferenceEvidence(
        state: PreferenceEvidenceState.unreadable,
      );
    }
  }

  /// 事务内必须使用传入的 [Tx]；禁止在同一事务里另开连接读库。
  Future<List<Map<String, Object?>>> _read(
    Tx? tx,
    String sql,
    List<Object?> args,
  ) => tx == null ? _database.query(sql, args) : tx.query(sql, args);

  /// 默认证据读取（未注入读取端口时使用）：只承认可由 3A 记忆/来源引用核验
  /// 的证据。查无实据、来源域未接入校验器或读取异常一律 fail-closed 为待核，
  /// 绝不把未知证据当作有效来源。
  Future<PreferenceEvidence> _defaultEvidence(
    PreferenceIncrement increment, {
    Tx? tx,
  }) async {
    if (increment.sourceDomain == 'memory') {
      final rows = await _read(
        tx,
        '''SELECT * FROM organism_memories
WHERE owner_id=? AND ai_profile_id=? AND id=?''',
        [increment.ownerId, increment.aiProfileId, increment.stableSourceId],
      );
      if (rows.isEmpty) {
        return const PreferenceEvidence(state: PreferenceEvidenceState.deleted);
      }
      return _assessMemory(
        rows.single,
        increment,
        checkMemoryRevision: true,
        tx: tx,
      );
    }
    if (increment.sourceDomain != 'owner_message') {
      return const PreferenceEvidence(
        state: PreferenceEvidenceState.unreadable,
      );
    }
    final rows = await _read(
      tx,
      '''SELECT m.*, s.state AS source_state
FROM organism_memory_sources s
JOIN organism_memories m ON m.id=s.memory_id
WHERE m.owner_id=? AND m.ai_profile_id=? AND s.source_domain=?
  AND s.stable_source_id=? AND s.source_revision=?
LIMIT 1''',
      [
        increment.ownerId,
        increment.aiProfileId,
        increment.sourceDomain,
        increment.stableSourceId,
        increment.sourceRevision,
      ],
    );
    if (rows.isEmpty) {
      return const PreferenceEvidence(
        state: PreferenceEvidenceState.unreadable,
      );
    }
    final row = rows.single;
    if (row['source_state'] != 'valid') {
      return const PreferenceEvidence(state: PreferenceEvidenceState.revoked);
    }
    return _assessMemory(
      row,
      increment,
      checkMemoryRevision: false,
      tx: tx,
    );
  }

  Future<PreferenceEvidence> _assessMemory(
    Map<String, Object?> row,
    PreferenceIncrement increment, {
    required bool checkMemoryRevision,
    Tx? tx,
  }) async {
    if (row['kind'] != MemoryKind.preference.wire) {
      return const PreferenceEvidence(state: PreferenceEvidenceState.revoked);
    }
    if (row['status'] != OrganismMemoryStatus.active.wire) {
      return const PreferenceEvidence(state: PreferenceEvidenceState.revoked);
    }
    if (checkMemoryRevision && row['revision'] != increment.sourceRevision) {
      return const PreferenceEvidence(state: PreferenceEvidenceState.revoked);
    }
    if ((row['auth_epoch'] as int? ?? 0) != increment.authEpoch) {
      return const PreferenceEvidence(state: PreferenceEvidenceState.revoked);
    }
    final tombstoned = tx == null
        ? await DeleteWatermarkStore(
            database: _database,
            clock: _clock,
          ).tombstonedIds(
            ownerId: increment.ownerId,
            kind: DeleteWatermarkKind.memory,
          )
        : await deleteWatermarkTombstonedIdsInTx(
            tx,
            ownerId: increment.ownerId,
            kind: DeleteWatermarkKind.memory,
          );
    final memoryIds = tombstoned
        .where((id) => !id.startsWith('source:'))
        .toSet();
    final sourceKeys = tombstoned
        .where((id) => id.startsWith('source:'))
        .toSet();
    final memoryId = row['id']! as String;
    if (memoryIds.contains(memoryId) ||
        sourceKeys.contains(
          memorySourceTombstoneKey(
            increment.sourceDomain,
            increment.stableSourceId,
          ),
        )) {
      return const PreferenceEvidence(state: PreferenceEvidenceState.deleted);
    }
    final validUntil = row['valid_until'] as String?;
    if (validUntil != null) {
      final parsed = DateTime.tryParse(validUntil);
      if (parsed != null && !parsed.toUtc().isAfter(_now)) {
        return const PreferenceEvidence(
          state: PreferenceEvidenceState.naturallyDropped,
        );
      }
    }
    return const PreferenceEvidence(state: PreferenceEvidenceState.valid);
  }

  Future<({int baselineVersion, int lockVersion, int locked, int autoEnabled})>
  _ensureStateInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
    DateTime now,
  ) async {
    await tx.execute(
      '''INSERT OR IGNORE INTO organism_preference_state
(owner_id, ai_profile_id, baseline_version, lock_version, locked, auto_enabled, updated_at)
VALUES (?, ?, 1, 0, 0, 0, ?)''',
      [ownerId, aiProfileId, now.toIso8601String()],
    );
    final rows = await tx.query(
      'SELECT * FROM organism_preference_state WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    );
    return _stateOf(rows.single);
  }

  ({int baselineVersion, int lockVersion, int locked, int autoEnabled})
  _stateOf(Map<String, Object?> row) => (
    baselineVersion: row['baseline_version']! as int,
    lockVersion: row['lock_version']! as int,
    locked: row['locked']! as int,
    autoEnabled: row['auto_enabled']! as int,
  );

  Future<int?> _activeGrantRevision(String ownerId, String aiProfileId) async {
    final rows = await _database.query(_grantSql, [ownerId, aiProfileId]);
    if (rows.length != 1) return null;
    return rows.single['revision'] as int? ?? 0;
  }

  Future<int?> _activeGrantRevisionInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async {
    final rows = await tx.query(_grantSql, [ownerId, aiProfileId]);
    if (rows.length != 1) return null;
    return rows.single['revision'] as int? ?? 0;
  }

  static const String _grantSql = '''
SELECT g.revision AS revision
FROM owner_ai_direct_grants g
JOIN direct_conversations d ON d.id=g.conversation_id
 AND ((d.account_low=g.owner_account_id AND d.account_high=g.ai_account_id)
   OR (d.account_high=g.owner_account_id AND d.account_low=g.ai_account_id))
JOIN ai_profile p ON p.id=g.ai_profile_id AND p.account_id=g.ai_account_id
JOIN account ai ON ai.id=p.account_id AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id AND o.operator_id=g.owner_account_id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE g.owner_account_id=? AND g.ai_profile_id=? AND g.enabled=1''';
}
