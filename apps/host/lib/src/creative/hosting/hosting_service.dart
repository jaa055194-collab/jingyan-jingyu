/// CR-08 AI 群主持人宿主权威服务。
///
/// 设置复用 M04 `group_ai_settings`。开启/关闭及共享间隔均通过既有公开
/// [GroupAiPolicy.updateSettings] 在同一事务完成，因此开启即由 M04 原子联动
/// `autonomousInterjection=true`（A-4），提交前回读验证与设置审计也在该事务内。
///
/// [evaluateAction]/[recordAction] 只评估和记录意图，不生成文案、不调用消息
/// 写入、不伪造投票/精华产物。当前宿主未装配生产群 AI 触发链，实际发言及
/// “意图记录→真实 admission/message”的事务串联是明确后续缺口。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../social/group_ai_policy.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 群主持设置、纯行为闸门与意图记录服务。
final class HostingService {
  HostingService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
  }) : _database = database,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit {
    // 统一 creative 构造装配；行为记录没有自由正文，无需状态枚举加密。
  }

  final Database _database;
  final Clock clock;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  /// 默认关闭主动主持；日限 3 条是未配置时的保守防刷屏上限；30s 是规格底线。
  static const bool defaultEnabled = false;
  static const int defaultDailyCap = 3;
  static const int defaultMinIntervalSeconds = 30;
  static const int maxDurationSeconds = 9223372036854;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;
  static const int recordLimit = 100;

  static const Set<String> actionTypes = <String>{
    'daily_topic',
    'icebreaker_question',
    'organize_poll',
    'chain_reminder',
    'group_highlights',
  };

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  static bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  static bool _validOffset(int offset) =>
      offset >= minUtcOffsetMinutes && offset <= maxUtcOffsetMinutes;

  static String _dayKey(DateTime now, int offset) =>
      dayKey(now.toUtc().add(Duration(minutes: offset)));

  _HostingConfiguration _configurationFromRow(Map<String, Object?>? row) {
    if (row == null) return const _HostingConfiguration.defaults();
    final milliseconds = row['min_interval_ms']! as int;
    final gapMilliseconds = row['interjection_gap_ms']! as int;
    return _HostingConfiguration(
      enabled: row['hosting'] == 1,
      dailyCap: row['daily_cap']! as int,
      // 历史异常行也不能把 CR-08 的 30s 底线降下来。
      minIntervalSeconds: max(
        defaultMinIntervalSeconds,
        (milliseconds / 1000).ceil(),
      ),
      autonomousInterjection: row['autonomous_interjection'] == 1,
      // R3/M4：历史宽松行读到/回写时按有效值收敛（每轮 1 条、自主间隔 ≥600s），
      // 这样群主之后只改日限/主持开关时不会因旧值被新写入校验拒绝。
      maxPerRound: GroupAiPolicy.effectiveMaxPerRound,
      interjectionGap: Duration(
        milliseconds: max(
          GroupAiPolicy.minInterjectionGap.inMilliseconds,
          gapMilliseconds,
        ),
      ),
    );
  }

  _HostingConfiguration _configurationFromSettings(GroupAiSettings settings) =>
      _HostingConfiguration(
        enabled: settings.hosting,
        dailyCap: settings.dailyCap,
        minIntervalSeconds: max(
          defaultMinIntervalSeconds,
          (settings.minInterval.inMilliseconds / 1000).ceil(),
        ),
        autonomousInterjection: settings.autonomousInterjection,
        maxPerRound: settings.maxPerRound,
        interjectionGap: settings.interjectionGap,
      );

  Map<String, Object?> _settingsView(_HostingConfiguration value) =>
      <String, Object?>{
        'enabled': value.enabled,
        'dailyCap': value.dailyCap,
        'minIntervalSeconds': value.minIntervalSeconds,
        'autonomousInterjection': value.autonomousInterjection,
      };

  /// 群主管理口径与 M04 一致：群成员但非群主 403；不存在/非成员/非活人 404。
  Future<Failure?> _ownerPermission(
    Tx tx,
    String ownerAccountId,
    String conversationId,
  ) async {
    final groups = await tx.query(
      'SELECT owner_account_id FROM social_conversations WHERE id=?',
      [conversationId],
    );
    if (groups.isEmpty) {
      return const Failure(FailureCode.notFound, 'Group not found');
    }
    final actors = await tx.query(
      '''
SELECT a.kind FROM account a
JOIN social_members m ON m.account_id=a.id AND m.conversation_id=?
WHERE a.id=? AND a.disabled=0
''',
      [conversationId, ownerAccountId],
    );
    if (actors.isEmpty || actors.single['kind'] != 'human') {
      return const Failure(FailureCode.notFound, 'Group not found');
    }
    if (groups.single['owner_account_id'] != ownerAccountId) {
      return const Failure(FailureCode.forbidden, 'Not the group owner');
    }
    return null;
  }

  Future<Result<_HostingConfiguration>> _configurationForOwner({
    required String ownerAccountId,
    required String conversationId,
  }) => _database.transaction((tx) async {
    final denied = await _ownerPermission(tx, ownerAccountId, conversationId);
    if (denied != null) return Err<_HostingConfiguration>(denied);
    final rows = await tx.query(
      'SELECT * FROM group_ai_settings WHERE group_id=?',
      [conversationId],
    );
    return Ok(_configurationFromRow(rows.isEmpty ? null : rows.single));
  });

  /// 仅当前人类群主读取。未配置时显示关闭态，而不是伪造一个已开启策略。
  Future<Result<Map<String, Object?>>> getSettings({
    required String ownerAccountId,
    required String conversationId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(conversationId)) {
      return err(FailureCode.invalidArgument, 'Invalid hosting settings input');
    }
    final result = await _configurationForOwner(
      ownerAccountId: ownerAccountId,
      conversationId: conversationId,
    );
    if (result.isErr) return Err(result.failureOrNull!);
    return Ok(_settingsView(result.value));
  }

  /// 部分更新主持设置。A-4 与既有 maxPerRound/interjectionGap 均由公开策略处理。
  Future<Result<Map<String, Object?>>> updateSettings({
    required String ownerAccountId,
    required String conversationId,
    bool? enabled,
    int? dailyCap,
    int? minIntervalSeconds,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(conversationId) ||
        (enabled == null && dailyCap == null && minIntervalSeconds == null) ||
        (dailyCap != null && dailyCap < 0) ||
        (minIntervalSeconds != null &&
            (minIntervalSeconds < defaultMinIntervalSeconds ||
                minIntervalSeconds > maxDurationSeconds))) {
      return err(FailureCode.invalidArgument, 'Invalid hosting settings input');
    }
    final current = await _configurationForOwner(
      ownerAccountId: ownerAccountId,
      conversationId: conversationId,
    );
    if (current.isErr) return Err(current.failureOrNull!);
    final previous = current.value;
    final nextEnabled = enabled ?? previous.enabled;
    final nextCap = dailyCap ?? previous.dailyCap;

    // Public M04 API is the authoritative A-4 composition point. It also
    // rechecks current group ownership inside its own transaction.
    final policy = GroupAiPolicy.configuration(
      actorId: AccountId.parse(ownerAccountId),
      database: _database,
      clock: clock,
    );
    GroupAiSettings? readback;
    final updated = await policy.updateSettings(
      ConversationId.parse(conversationId),
      GroupAiSettings(
        dailyCap: nextCap,
        // Null means this partial update leaves the shared interval untouched.
        minInterval: minIntervalSeconds == null
            ? null
            : Duration(seconds: minIntervalSeconds),
        maxPerRound: previous.maxPerRound,
        autonomousInterjection: previous.autonomousInterjection,
        interjectionGap: previous.interjectionGap,
        hosting: nextEnabled,
      ),
      afterUpdate: (tx, settings) async {
        if (settings.hosting != nextEnabled ||
            settings.dailyCap != nextCap ||
            (minIntervalSeconds != null &&
                settings.minInterval !=
                    Duration(seconds: minIntervalSeconds)) ||
            (nextEnabled && !settings.autonomousInterjection)) {
          throw StateError('Hosting settings readback mismatch');
        }
        await _audit(
          tx,
          actorId: ownerAccountId,
          action: 'hosting.settings.update',
          targetKind: 'conversation',
          targetId: conversationId,
        );
        readback = settings;
      },
    );
    if (updated.isErr) return Err(updated.failureOrNull!);
    final effective = readback;
    if (effective == null) {
      throw StateError('Hosting settings update omitted readback');
    }
    return Ok(_settingsView(_configurationFromSettings(effective)));
  }

  /// 纯主持行为闸门。每日上限按该 AI+自然日统计主持意图；间隔同时参考该 AI
  /// 的真实消息、既有群 AI admission 与主持意图，并尊重更高的 per-AI override。
  Future<Result<Map<String, Object?>>> evaluateAction({
    required String conversationId,
    required String aiAccountId,
    required String actionType,
    required bool mentioned,
    required int utcOffsetMinutes,
  }) async {
    if (!_validId(conversationId) ||
        !_validId(aiAccountId) ||
        !actionTypes.contains(actionType) ||
        !_validOffset(utcOffsetMinutes)) {
      return err(FailureCode.invalidArgument, 'Invalid hosting action input');
    }
    final now = clock.now().toUtc();
    return _database.transaction(
      (tx) => _evaluateActionInTx(
        tx,
        conversationId: conversationId,
        aiAccountId: aiAccountId,
        actionType: actionType,
        mentioned: mentioned,
        utcOffsetMinutes: utcOffsetMinutes,
        now: now,
      ),
    );
  }

  Future<Result<Map<String, Object?>>> _evaluateActionInTx(
    Tx tx, {
    required String conversationId,
    required String aiAccountId,
    required String actionType,
    required bool mentioned,
    required int utcOffsetMinutes,
    required DateTime now,
  }) async {
    final groups = await tx.query(
      'SELECT id FROM social_conversations WHERE id=?',
      [conversationId],
    );
    if (groups.isEmpty) {
      return err(FailureCode.notFound, 'Group not found');
    }
    final members = await tx.query(
      '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
JOIN social_members m ON m.account_id=a.id AND m.conversation_id=?
WHERE a.id=? AND a.kind='ai' AND a.disabled=0
''',
      [conversationId, aiAccountId],
    );
    if (members.isEmpty) {
      return err(FailureCode.notFound, 'Group AI not found');
    }
    final day = _dayKey(now, utcOffsetMinutes);
    Map<String, Object?> decision(bool allowed, String? reason) =>
        <String, Object?>{
          'allowed': allowed,
          'reason': reason,
          'conversationId': conversationId,
          'aiAccountId': aiAccountId,
          'actionType': actionType,
          'dayKey': day,
        };

    final settingsRows = await tx.query(
      'SELECT * FROM group_ai_settings WHERE group_id=?',
      [conversationId],
    );
    if (settingsRows.isEmpty || settingsRows.single['hosting'] != 1) {
      return Ok(decision(false, 'disabled'));
    }
    final settings = settingsRows.single;
    final mutes = await tx.query(
      'SELECT muted FROM group_ai_mutes WHERE group_id=? AND ai_id=?',
      [conversationId, aiAccountId],
    );
    if (mutes.isNotEmpty && mutes.single['muted'] == 1) {
      return Ok(decision(false, 'muted'));
    }
    if (!mentioned && settings['autonomous_interjection'] != 1) {
      return Ok(decision(false, 'autonomousInterjection'));
    }

    final dailyRows = await tx.query(
      '''
SELECT COUNT(*) AS count FROM hosting_action_records
WHERE conversation_id=? AND ai_account_id=? AND day_key=?
''',
      [conversationId, aiAccountId, day],
    );
    if ((dailyRows.single['count']! as int) >=
        (settings['daily_cap']! as int)) {
      return Ok(decision(false, 'dailyCap'));
    }

    var intervalMs = max(
      defaultMinIntervalSeconds * 1000,
      settings['min_interval_ms']! as int,
    );
    final overrides = await tx.query(
      'SELECT min_interval_ms FROM group_ai_intervals '
      'WHERE group_id=? AND ai_id=?',
      [conversationId, aiAccountId],
    );
    if (overrides.isNotEmpty) {
      intervalMs = max(intervalMs, overrides.single['min_interval_ms']! as int);
    }
    int? lastMs;
    void include(int? value) {
      if (value != null && (lastMs == null || value > lastMs!)) lastMs = value;
    }

    final hosted = await tx.query(
      '''
SELECT MAX(created_at_ms) AS at FROM hosting_action_records
WHERE conversation_id=? AND ai_account_id=?
''',
      [conversationId, aiAccountId],
    );
    include(hosted.single['at'] as int?);
    final admissions = await tx.query(
      '''
SELECT MAX(posted_at) AS at FROM group_ai_admissions
WHERE group_id=? AND ai_id=?
''',
      [conversationId, aiAccountId],
    );
    include(admissions.single['at'] as int?);
    final messages = await tx.query(
      '''
SELECT sent_at FROM messages WHERE conversation_id=? AND sender_id=?
ORDER BY julianday(sent_at) DESC LIMIT 1
''',
      [conversationId, aiAccountId],
    );
    if (messages.isNotEmpty) {
      final sentAt = DateTime.tryParse(messages.single['sent_at']! as String);
      if (sentAt != null) include(sentAt.toUtc().millisecondsSinceEpoch);
    }
    final nowMs = now.millisecondsSinceEpoch;
    if (lastMs != null && nowMs - lastMs! < intervalMs) {
      return Ok(decision(false, 'minInterval'));
    }
    return Ok(decision(true, null));
  }

  /// 在同一事务重评后保存意图。拒绝时不生成 id、不写记录、不消耗任何发言。
  Future<Result<Map<String, Object?>>> recordAction({
    required String conversationId,
    required String aiAccountId,
    required String actionType,
    required bool mentioned,
    required int utcOffsetMinutes,
  }) async {
    if (!_validId(conversationId) ||
        !_validId(aiAccountId) ||
        !actionTypes.contains(actionType) ||
        !_validOffset(utcOffsetMinutes)) {
      return err(FailureCode.invalidArgument, 'Invalid hosting action input');
    }
    final now = clock.now().toUtc();
    return _database.transaction((tx) async {
      final evaluated = await _evaluateActionInTx(
        tx,
        conversationId: conversationId,
        aiAccountId: aiAccountId,
        actionType: actionType,
        mentioned: mentioned,
        utcOffsetMinutes: utcOffsetMinutes,
        now: now,
      );
      if (evaluated.isErr) return Err(evaluated.failureOrNull!);
      final decision = evaluated.value;
      if (decision['allowed'] != true) {
        final code = switch (decision['reason']) {
          'minInterval' || 'dailyCap' => FailureCode.rateLimited,
          'autonomousInterjection' || 'muted' => FailureCode.forbidden,
          _ => FailureCode.conflict,
        };
        return err<Map<String, Object?>>(code, 'Hosting action is not allowed');
      }
      final String id;
      try {
        id = validateId(_newId(), kind: 'hosting_action');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'Invalid generated hosting id');
      }
      await tx.execute(
        '''
INSERT INTO hosting_action_records
(id,conversation_id,ai_account_id,action_type,mentioned,day_key,status,
 created_at,created_at_ms) VALUES(?,?,?,?,?,?,'intent_recorded',?,?)
''',
        [
          id,
          conversationId,
          aiAccountId,
          actionType,
          mentioned ? 1 : 0,
          decision['dayKey'],
          now.toIso8601String(),
          now.millisecondsSinceEpoch,
        ],
      );
      await _audit(
        tx,
        actorId: aiAccountId,
        action: 'hosting.action.record',
        targetKind: 'hosting_action',
        targetId: id,
      );
      return Ok(<String, Object?>{
        'id': id,
        'conversationId': conversationId,
        'aiAccountId': aiAccountId,
        'actionType': actionType,
        'mentioned': mentioned,
        'dayKey': decision['dayKey'],
        'status': 'intent_recorded',
        'createdAt': now.toIso8601String(),
      });
    });
  }

  /// 群主可见的有界记录（最新在前），没有任何自由正文。
  Future<Result<Map<String, Object?>>> listRecords({
    required String ownerAccountId,
    required String conversationId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(conversationId)) {
      return err(FailureCode.invalidArgument, 'Invalid hosting records input');
    }
    return _database.transaction((tx) async {
      final denied = await _ownerPermission(tx, ownerAccountId, conversationId);
      if (denied != null) return Err<Map<String, Object?>>(denied);
      final rows = await tx.query(
        '''
SELECT * FROM hosting_action_records WHERE conversation_id=?
ORDER BY created_at_ms DESC,rowid DESC LIMIT ?
''',
        [conversationId, recordLimit],
      );
      return Ok(<String, Object?>{
        'items': List<Map<String, Object?>>.unmodifiable(rows.map(_recordView)),
      });
    });
  }

  Map<String, Object?> _recordView(Map<String, Object?> row) =>
      <String, Object?>{
        'id': row['id'],
        'conversationId': row['conversation_id'],
        'aiAccountId': row['ai_account_id'],
        'actionType': row['action_type'],
        'mentioned': row['mentioned'] == 1,
        'dayKey': row['day_key'],
        'status': row['status'],
        'createdAt': row['created_at'],
      };

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String action,
    required String targetKind,
    required String targetId,
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: actorId,
        action: action,
        targetKind: targetKind,
        targetId: targetId,
        meta: const <String, Object?>{},
      ),
    );
  }
}

final class _HostingConfiguration {
  const _HostingConfiguration({
    required this.enabled,
    required this.dailyCap,
    required this.minIntervalSeconds,
    required this.autonomousInterjection,
    required this.maxPerRound,
    required this.interjectionGap,
  });

  const _HostingConfiguration.defaults()
    : enabled = HostingService.defaultEnabled,
      dailyCap = HostingService.defaultDailyCap,
      minIntervalSeconds = HostingService.defaultMinIntervalSeconds,
      autonomousInterjection = false,
      maxPerRound = 1,
      interjectionGap = const Duration(minutes: 10);

  final bool enabled;
  final int dailyCap;
  final int minIntervalSeconds;
  final bool autonomousInterjection;
  final int maxPerRound;
  final Duration interjectionGap;
}
