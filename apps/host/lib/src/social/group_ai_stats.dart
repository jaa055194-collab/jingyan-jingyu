import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// R3/M4 group AI status read model (`GET .../ai-stats`).
///
/// Success counts come only from `group_ai_admissions` (the canonical message +
/// admission transaction). Model cost is read independently from T4
/// `usage_attempts` and is visible only to the AI's ledger operator; unknown or
/// pending attempts are never reported as zero/known.
final class GroupAiStats {
  GroupAiStats({
    required AccountId actorId,
    required Database database,
    required Clock clock,
  }) : _actor = actorId.value,
       _db = database,
       _clock = clock;

  final String _actor;
  final Database _db;
  final Clock _clock;

  static const _minIntervalMs = 30000;

  bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<Result<Map<String, Object?>>> read(ConversationId group) async {
    if (!_validId(group.value)) {
      return err(FailureCode.invalidArgument, 'Invalid input');
    }
    return _db.transaction((tx) async {
      final groupId = group.value;
      final groups = await tx.query(
        'SELECT 1 FROM social_conversations WHERE id=?',
        [groupId],
      );
      if (groups.isEmpty) return err(FailureCode.notFound, 'Not found');
      final member = await tx.query(
        'SELECT 1 FROM social_members WHERE conversation_id=? AND account_id=?',
        [groupId, _actor],
      );
      if (member.isEmpty) return err(FailureCode.notFound, 'Not found');
      final actor = await tx.query(
        'SELECT kind FROM account WHERE id=? AND disabled=0',
        [_actor],
      );
      if (actor.isEmpty) return err(FailureCode.notFound, 'Not found');
      if (actor.single['kind'] == 'ai') {
        final canonical = await tx.query(
          '''SELECT 1 FROM account a JOIN ai_operator o ON o.ai_id=a.id
          JOIN account h ON h.id=o.operator_id WHERE a.id=? AND a.kind='ai'
          AND a.disabled=0 AND h.kind='human' AND h.disabled=0''',
          [_actor],
        );
        if (canonical.isEmpty) return err(FailureCode.notFound, 'Not found');
      }
      final settingsRows = await tx.query(
        'SELECT * FROM group_ai_settings WHERE group_id=?',
        [groupId],
      );
      if (settingsRows.isEmpty) {
        return err(FailureCode.notFound, 'Not configured');
      }
      final settings = settingsRows.single;
      final dailyCap = settings['daily_cap']! as int;
      final groupIntervalMs = settings['min_interval_ms']! as int;
      final gapMs = settings['interjection_gap_ms']! as int < 600000
          ? 600000
          : settings['interjection_gap_ms']! as int;
      final autonomous = settings['autonomous_interjection'] == 1;

      // Budget day: same civil-day identity the gate uses. Prefer the offset of
      // the group's latest admission; otherwise the first configured group AI
      // budget offset; otherwise UTC. The day key is returned to the client.
      final latestAdmission = await tx.query(
        'SELECT offset_minutes FROM group_ai_admissions WHERE group_id=? '
        'ORDER BY posted_at DESC, id DESC LIMIT 1',
        [groupId],
      );
      var offset = 0;
      if (latestAdmission.isNotEmpty) {
        offset = latestAdmission.single['offset_minutes']! as int;
      } else {
        final configured = await tx.query(
          '''SELECT ub.offset_minutes AS offset FROM usage_budget ub
          JOIN ai_profile p ON p.id=ub.ai_id
          JOIN ai_operator o ON o.ai_id=p.account_id
          JOIN social_members m ON m.account_id=p.account_id AND m.conversation_id=?
          WHERE ub.offset_minutes IS NOT NULL ORDER BY p.account_id LIMIT 1''',
          [groupId],
        );
        if (configured.isNotEmpty) {
          offset = configured.single['offset']! as int;
        }
      }
      final now = _clock.now().toUtc();
      final budgetDay = dayKey(now.add(Duration(minutes: offset)));

      final usedRows = await tx.query(
        'SELECT COUNT(*) AS n FROM group_ai_admissions WHERE group_id=? AND budget_day=?',
        [groupId, budgetDay],
      );
      final usedToday = usedRows.single['n']! as int;

      final aiRows = await tx.query(
        '''SELECT a.id AS id, o.operator_id AS operator, p.id AS profile
        FROM social_members m
        JOIN account a ON a.id=m.account_id AND a.kind='ai' AND a.disabled=0
        JOIN ai_operator o ON o.ai_id=a.id
        JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
        LEFT JOIN ai_profile p ON p.account_id=a.id
        WHERE m.conversation_id=? ORDER BY a.id''',
        [groupId],
      );
      final mutes = await tx.query(
        'SELECT ai_id,muted FROM group_ai_mutes WHERE group_id=?',
        [groupId],
      );
      final mutedByAi = {
        for (final row in mutes) row['ai_id'] as String: row['muted'] == 1,
      };
      final overrides = await tx.query(
        'SELECT ai_id,min_interval_ms FROM group_ai_intervals WHERE group_id=?',
        [groupId],
      );
      final overrideByAi = {
        for (final row in overrides)
          row['ai_id'] as String: row['min_interval_ms']! as int,
      };
      final perAiUsed = await tx.query(
        'SELECT ai_id,COUNT(*) AS n FROM group_ai_admissions '
        'WHERE group_id=? AND budget_day=? GROUP BY ai_id',
        [groupId, budgetDay],
      );
      final usedByAi = {
        for (final row in perAiUsed) row['ai_id'] as String: row['n']! as int,
      };
      final lastByAiRows = await tx.query(
        'SELECT ai_id,MAX(posted_at) AS at FROM group_ai_admissions '
        'WHERE group_id=? GROUP BY ai_id',
        [groupId],
      );
      final lastByAi = {
        for (final row in lastByAiRows)
          row['ai_id'] as String: row['at']! as int,
      };
      final lastAutonomousRows = await tx.query(
        'SELECT MAX(posted_at) AS at FROM group_ai_admissions '
        'WHERE group_id=? AND mentioned=0',
        [groupId],
      );
      final lastAutonomous = lastAutonomousRows.single['at'] as int?;

      final perAi = <Map<String, Object?>>[];
      final callerProfiles = <String>[];
      var costVisible = false;
      for (final row in aiRows) {
        final aiId = row['id']! as String;
        final operator = row['operator']! as String;
        final profile = row['profile'] as String?;
        if (operator == _actor) {
          costVisible = true;
          if (profile != null) callerProfiles.add(profile);
        }
        final intervalMs = _effectiveInterval(
          groupIntervalMs,
          overrideByAi[aiId],
        );
        int? nextMs;
        final last = lastByAi[aiId];
        if (last != null) nextMs = last + intervalMs;
        if (autonomous && lastAutonomous != null) {
          final gapNext = lastAutonomous + gapMs;
          if (nextMs == null || gapNext > nextMs) nextMs = gapNext;
        }
        perAi.add({
          'accountId': aiId,
          'usedToday': usedByAi[aiId] ?? 0,
          'muted': mutedByAi[aiId] ?? false,
          'effectiveIntervalSeconds': (intervalMs + 999) ~/ 1000,
          'nextAllowedAt': nextMs == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(
                  nextMs,
                  isUtc: true,
                ).toIso8601String(),
        });
      }

      return Ok({
        'dailyCap': dailyCap,
        'usedToday': usedToday,
        'remainingToday': dailyCap - usedToday < 0 ? 0 : dailyCap - usedToday,
        'budgetDay': budgetDay,
        'perAi': perAi,
        'cost': await _cost(
          tx,
          visible: costVisible,
          profiles: callerProfiles,
          budgetDay: budgetDay,
        ),
      });
    });
  }

  int _effectiveInterval(int groupMs, int? overrideMs) {
    var value = groupMs < _minIntervalMs ? _minIntervalMs : groupMs;
    final override = overrideMs;
    if (override != null && override > value) value = override;
    return value;
  }

  Future<Map<String, Object?>> _cost(
    Tx tx, {
    required bool visible,
    required List<String> profiles,
    required String budgetDay,
  }) async {
    if (!visible) return const {'visible': false};
    var modelCalls = 0,
        settled = 0,
        pendingReview = 0,
        noCharge = 0,
        reserved = 0;
    if (profiles.isNotEmpty && await _hasUsageAttempts(tx)) {
      final placeholders = List.filled(profiles.length, '?').join(',');
      final rows = await tx.query(
        'SELECT state,COUNT(*) AS n FROM usage_attempts '
        'WHERE owner_id=? AND ai_id IN ($placeholders) AND budget_day=? '
        "AND origin='group' GROUP BY state",
        [_actor, ...profiles, budgetDay],
      );
      for (final row in rows) {
        final n = row['n']! as int;
        modelCalls += n;
        switch (row['state']) {
          case 'settled':
            settled += n;
          case 'pendingReview':
            pendingReview += n;
          case 'noCharge':
            noCharge += n;
          case 'reserved':
            reserved += n;
        }
      }
    }
    return {
      'visible': true,
      'modelCalls': modelCalls,
      'settled': settled,
      'pendingReview': pendingReview,
      'noCharge': noCharge,
      // Unknown/pending usage is never flattened to zero or "known".
      'costKnown': pendingReview == 0 && reserved == 0,
    };
  }

  Future<bool> _hasUsageAttempts(Tx tx) async => (await tx.query(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='usage_attempts'",
  )).isNotEmpty;
}
