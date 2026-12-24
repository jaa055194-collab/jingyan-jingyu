import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';
import '../organism/life_fact_events.dart';
import 'life_engine.dart';
import 'life_plan.dart';
import 'life_presence.dart';
import 'life_scheduler.dart';

/// Read model for the current life state plus the recent heartbeat log.
///
/// [state] is null before the first heartbeat; [recent] is newest-first and
/// always machine-readable records (activity or gap), never prose.
final class LifeSnapshot {
  LifeSnapshot({required this.state, required List<LifeRecord> recent})
    : recent = List<LifeRecord>.unmodifiable(recent);

  final LifeState? state;
  final List<LifeRecord> recent;
}

/// Default-host composition for M06's rule-only life heartbeat (FR-42/FR-45).
///
/// It runs the existing [LifeEngine] for every canonical owner↔AI pair and
/// exposes a small read model for routes. It performs no model call, no
/// proactive message and no foreign-owner read: every method resolves the
/// canonical operator relation through the engine's own identity check.
///
/// [scheduler] is optional: when injected, one model-built (or rule-fallback)
/// daily plan is created after her wake time and the 60s heartbeat only reads
/// it; the heartbeat itself never calls a model. [presenceBridge] is best-effort
/// and mirrors the same state onto the existing world presence service.
final class LifeService {
  LifeService({
    required this.database,
    required this.clock,
    required this.ruleSelector,
    this.gapThreshold = const Duration(minutes: 5),
    this.scheduler,
    this.presenceBridge,
    this.factRecorder,
  });

  final Database database;
  final Clock clock;
  final LifeRuleSelector ruleSelector;
  final Duration gapThreshold;
  final LifeScheduler? scheduler;
  final LifePresenceBridge? presenceBridge;

  /// PR-2B：可选 organism 生活事实事件登记器（与活动行同事务提交）。
  final LifeFactEventRecorder? factRecorder;

  LifeEngine engine(String owner) => LifeEngine.forOwner(
    ownerId: owner,
    db: database,
    clock: clock,
    ruleSelector: ruleSelector,
    gapThreshold: gapThreshold,
    factRecorder: factRecorder,
  );

  LifeEngine _engine(String owner, LifeRuleSelector selector) =>
      LifeEngine.forOwner(
        ownerId: owner,
        db: database,
        clock: clock,
        ruleSelector: selector,
        gapThreshold: gapThreshold,
        factRecorder: factRecorder,
      );

  /// One 60s heartbeat for every canonical owner↔AI pair.
  ///
  /// A pair whose identity changed mid-transaction is skipped; a storage error
  /// for one pair must not stop the other pairs. Records written in this tick
  /// (activity or one honest gap record) are returned newest-last, in query
  /// order, for the caller's persona sync.
  Future<Result<List<LifeRecord>>> tickAll() async {
    final pairs = await database.query('''
SELECT DISTINCT o.operator_id AS owner,p.id AS profile FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
''');
    final records = <LifeRecord>[];
    for (final pair in pairs) {
      final owner = pair['owner'] as String;
      final profile = pair['profile'] as String;
      try {
        final ai = AiId.parse(profile);
        LifePlan? plan;
        try {
          plan = await scheduler?.ensurePlanForTick(owner, ai);
        } catch (_) {
          plan = null;
        }
        final selector =
            scheduler?.selectorFor(plan, fallback: ruleSelector) ??
            ruleSelector;
        final result = await _engine(owner, selector).tick(ai);
        final record = result.valueOrNull;
        if (record != null) {
          records.add(record);
          if (record.kind == LifeRecordKind.activity && record.state != null) {
            final bridge = presenceBridge;
            if (bridge != null) {
              final account = await _aiAccount(owner, ai);
              if (account != null) {
                final item = scheduler?.currentPlanItem(plan);
                final window = item == null
                    ? null
                    : scheduler!.windowForItem(item);
                await bridge.sync(
                  owner: owner,
                  ai: ai,
                  aiAccountId: account,
                  state: record.state!,
                  windowStart: window?.start,
                  windowEnd: window?.end,
                );
              }
            }
          }
        }
      } catch (_) {
        // One pair's storage/identity failure must not stop the other pairs;
        // the next 60s tick retries and the gap policy keeps offline honest.
      }
    }
    return Ok(records);
  }

  Future<String?> _aiAccount(String owner, AiId ai) async {
    final rows = await database.query(
      '''SELECT p.account_id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
      [owner, ai.value],
    );
    return rows.length == 1 ? rows.single['account_id'] as String? : null;
  }

  /// Current state plus the recent activity log for one owner-owned AI.
  Future<Result<LifeSnapshot>> snapshot(
    String owner,
    AiId ai, {
    int limit = 20,
  }) async {
    final current = engine(owner);
    final state = await current.currentState(ai);
    if (state.isErr) return Err(state.failureOrNull!);
    final recent = await current.recentActivity(ai, limit: limit);
    if (recent.isErr) return Err(recent.failureOrNull!);
    return Ok(LifeSnapshot(state: state.value, recent: recent.value));
  }
}
