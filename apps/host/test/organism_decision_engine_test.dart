/// O5：规则与行动状态机推演。
///
/// 真实 SQLite（defaultMigrationPlan）只承载既有业务表与 organism_events；
/// 决策器只接收显式只读快照与固定时刻，不持有模型/消息/投递/计费端口。
/// 覆盖 GPT大人 2026-12-26 06:00 批准的三场景（A 面试牵挂、B 陪伴与读诗、
/// C 新卡与 Agent 独立）与共同阻断验收（撤权、删源、锁定、回退、旧备份、
/// 重复回执、乱序、A→B→A），并证明相同输入+时钟决策一致、回放零业务写入、
/// 零外部动作（业务全表前后逐行一致 + 非 query 数据库操作为 0）。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/organism/organism_decision_engine.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/database_observer.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'o5-owner';
const _ai = 'o5-ai';
const _profile = 'o5-profile';

/// 2026-12-26（周六）；Asia/Shanghai = UTC+8。
final _t0 = DateTime.utc(2026, 12, 26, 10);

OrganismDecisionSettings _settings({
  bool enabled = true,
  bool activeGrant = true,
  int authEpoch = 7,
  int grantRevision = 7,
  bool globalStop = false,
  bool locked = false,
  bool rolledBack = false,
}) => OrganismDecisionSettings(
  ownerId: _owner,
  aiProfileId: _profile,
  version: 12,
  enabled: enabled,
  activeGrant: activeGrant,
  authEpoch: authEpoch,
  grantRevision: grantRevision,
  settingsRevision: 3,
  personaVersion: 2,
  globalStop: globalStop,
  locked: locked,
  rolledBack: rolledBack,
);

OrganismDecisionSnapshot _base({
  DateTime? now,
  OrganismDecisionSettings? settings,
  List<OrganismDecisionEventRef>? events,
  OrganismProactiveDecisionState proactive =
      const OrganismProactiveDecisionState(),
  OrganismCompanionshipDecisionState companionship =
      const OrganismCompanionshipDecisionState(),
  OrganismInstanceIsolationDecisionState isolation =
      const OrganismInstanceIsolationDecisionState(),
}) {
  final effectiveSettings = settings ?? _settings();
  final reason = proactive.reason;
  // 省略 events 时给固定由头样本附一条已筛选依据；显式传 [] 则必须按空账本
  // 拒绝，不能用 reason.sourceRef 自证有效。
  final effectiveEvents =
      events ??
      <OrganismDecisionEventRef>[
        if (reason != null)
          OrganismDecisionEventRef(
            id: 'snapshot:${reason.sourceRef}',
            source: reason.sourceRef,
            revision: _sourceRevision(reason.sourceRef),
            authEpoch: effectiveSettings.authEpoch,
            audience: 'owner_private',
          ),
      ];
  return OrganismDecisionSnapshot(
    now: now ?? _t0,
    settings: effectiveSettings,
    eventRefs: effectiveEvents,
    proactive: proactive,
    companionship: companionship,
    isolation: isolation,
  );
}

OrganismDecisionRequest _request({
  required OrganismDecisionSnapshot snapshot,
  required OrganismDecisionAction action,
  required OrganismDecisionSubject subject,
  OrganismBoundaryDecisionState? boundary,
  int? draftGeneration,
}) => OrganismDecisionRequest(
  action: action,
  subject: subject,
  snapshot: snapshot,
  boundary: boundary,
  draftGeneration: draftGeneration,
);

OrganismProactiveReason _reason(String key, String source) =>
    OrganismProactiveReason(key: key, sourceRef: source);

int _sourceRevision(String sourceRef) {
  final match = RegExp(r'@(\d+)$').firstMatch(sourceRef);
  return int.tryParse(match?.group(1) ?? '') ?? 1;
}

/// 可计数的外部端口替身（O5 引擎根本没有这些端口；计数只作对照证明）。
final class _CountingExternalPorts {
  int modelRequests = 0;
  int messageDeliveries = 0;
  int billingRequests = 0;
}

Future<Map<String, List<Map<String, Object?>>>> _databaseFingerprint(
  SqliteDatabase db,
) async {
  final tables = (await db.query(
    "SELECT name FROM sqlite_master WHERE type='table' "
    "AND name NOT LIKE 'sqlite_%' ORDER BY name",
  )).map((row) => row['name']! as String).toList();
  final result = <String, List<Map<String, Object?>>>{};
  for (final table in tables) {
    result[table] = await db.query('SELECT * FROM "$table" ORDER BY rowid');
  }
  return result;
}

Future<void> _seedDecisionTenant(SqliteDatabase db) async {
  await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
    _owner,
    _owner,
    'human',
    'fixture',
  ]);
  await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
    _ai,
    _ai,
    'ai',
    null,
  ]);
  await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [_ai, _owner]);
  await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_profile, _ai]);
}

/// 向真实 `organism_events` 写入事件序列并返回只读账本入口。
Future<OrganismEventStore> _seedDecisionEvents(
  SqliteDatabase db,
  FakeClock clock,
  List<(String, String, int, String, int)> events,
) async {
  final store = OrganismEventStore(database: db, clock: clock);
  for (final (domain, stable, revision, kind, authEpoch) in events) {
    final result = await store.recordEvent(
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: domain,
      stableSourceId: stable,
      sourceRevision: revision,
      kind: kind,
      occurredAt: clock.now().toUtc(),
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: authEpoch,
      payload: const <String, Object?>{'fixture': true},
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }
  return store;
}

void main() {
  late SqliteDatabase db;
  late FakeClock clock;
  late List<DatabaseOpEvent> observations;
  late _CountingExternalPorts ports;

  setUp(() async {
    observations = <DatabaseOpEvent>[];
    ports = _CountingExternalPorts();
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
      observer: observations.add,
    );
    clock = FakeClock(_t0);
  });

  tearDown(() async => db.close());

  group('决策契约与优先级', () {
    test('决策种类、原因码、依据引用、所需输入与适用版本确定一致', () {
      final snapshot = _base(
        proactive: const OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          reason: _ReasonConst.instance,
        ),
      );
      final first = decideOrganismAction(
        _request(
          snapshot: snapshot,
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      final second = decideOrganismAction(
        _request(
          snapshot: snapshot,
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(first.kind, OrganismDecisionKind.allowGenerate);
      expect(first.kind.wire, 'allow_generate');
      expect(first.reasonCode, 'valid_existing_plan');
      expect(first.references, ['owner_message:msg-1@2']);
      expect(first.requiredInputs, isEmpty);
      expect(first.version, 12);
      expect(second, first, reason: '相同输入+相同时钟 → 相同决策');
    });

    test('撤权/叫停/锁定/回退优先于主人新指令、边界与旧计划', () {
      final cases = <String, OrganismDecisionSettings>{
        'revoked': _settings(activeGrant: false),
        'global_stop': _settings(globalStop: true),
        'locked': _settings(locked: true),
        'rolled_back': _settings(rolledBack: true),
      };
      for (final entry in cases.entries) {
        final decision = decideOrganismAction(
          _request(
            snapshot: _base(
              settings: entry.value,
              events: const <OrganismDecisionEventRef>[
                OrganismDecisionEventRef(
                  id: 'e1',
                  source: 'owner_message:msg-new@5',
                  revision: 5,
                ),
              ],
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                reason: _ReasonConst.instance,
              ),
              companionship: const OrganismCompanionshipDecisionState(
                goalId: 'g1',
                movementOperationId: 'move2',
                readingOperationId: 'read1',
              ),
            ),
            // 主人新指令（改地点）也必须被撤权压过。
            action: OrganismDecisionAction.replanMovement,
            subject: OrganismDecisionSubject.owner,
            boundary: OrganismBoundaryDecisionState(
              mode: 'defer',
              reasonCode: 'owner_boundary',
              validUntil: _laterBoundary,
            ),
          ),
        );
        expect(decision.kind, OrganismDecisionKind.refuse, reason: entry.key);
        expect(decision.reasonCode, entry.key);
      }
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(settings: _settings(authEpoch: 8)),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'auth_epoch_mismatch',
      );
    });

    test('有效边界与意愿：refuse > defer > allow；defer 到期只解除该项暂停', () {
      final refused = decideOrganismAction(
        _request(
          snapshot: _base(),
          action: OrganismDecisionAction.readPoem,
          subject: OrganismDecisionSubject.owner,
          boundary: const OrganismBoundaryDecisionState(
            mode: 'refuse',
            reasonCode: 'owner_boundary',
          ),
        ),
      );
      expect(refused.kind, OrganismDecisionKind.refuse);
      expect(refused.reasonCode, 'owner_boundary');

      final deferred = decideOrganismAction(
        _request(
          snapshot: _base(now: DateTime.utc(2026, 12, 26, 10)),
          action: OrganismDecisionAction.readPoem,
          subject: OrganismDecisionSubject.owner,
          boundary: OrganismBoundaryDecisionState(
            mode: 'defer',
            reasonCode: 'ai_refusal',
            validUntil: DateTime.utc(2026, 12, 26, 11),
          ),
        ),
      );
      expect(deferred.kind, OrganismDecisionKind.defer);
      expect(deferred.reasonCode, 'ai_refusal');
      expect(deferred.requiredInputs, ['time:2026-12-26T11:00:00.000Z']);

      final expired = decideOrganismAction(
        _request(
          snapshot: _base(now: DateTime.utc(2026, 12, 26, 11)),
          action: OrganismDecisionAction.readPoem,
          subject: OrganismDecisionSubject.owner,
          boundary: OrganismBoundaryDecisionState(
            mode: 'defer',
            reasonCode: 'owner_boundary',
            validUntil: DateTime.utc(2026, 12, 26, 10),
          ),
        ),
      );
      expect(expired.kind, OrganismDecisionKind.allowGenerate);
    });
  });

  group('场景 A · 面试牵挂', () {
    test('未确认面试零问候：refuse、不允许生成、要求确认依据', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: false,
              proactiveEnabled: true,
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.refuse);
      expect(decision.reasonCode, 'interview_unconfirmed');
      expect(decision.requiredInputs, contains('owner_confirmation:msg-1'));
    });

    test('已确认且允许主动：有效由头才允许进入生成准入', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.allowGenerate);
      expect(decision.reasonCode, 'valid_existing_plan');
      expect(decision.references, contains('owner_message:msg-1@2'));
    });

    test('已确认但关闭主动：silent，零生成零投递', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: false,
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.silent);
      expect(decision.reasonCode, 'proactive_disabled');
    });

    test('默认静默窗口 Asia/Shanghai 23:00–08:00，在生成准入前判定', () {
      const state = OrganismProactiveDecisionState(
        interviewConfirmed: true,
        proactiveEnabled: true,
        reason: _ReasonConst.instance,
      );
      OrganismDecision atUtc(int hour) => decideOrganismAction(
        _request(
          snapshot: _base(
            now: DateTime.utc(2026, 12, 26, hour),
            proactive: state,
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      // 本地时间 = UTC+8。
      expect(
        atUtc(14).kind,
        OrganismDecisionKind.allowGenerate,
        reason: '本地 22 点',
      );
      expect(atUtc(15).kind, OrganismDecisionKind.silent, reason: '本地 23 点起静默');
      expect(atUtc(15).reasonCode, 'quiet_hours');
      expect(atUtc(22).kind, OrganismDecisionKind.silent, reason: '本地 6 点');
      expect(atUtc(23).kind, OrganismDecisionKind.silent, reason: '本地 7 点');
      expect(
        atUtc(0).kind,
        OrganismDecisionKind.allowGenerate,
        reason: '本地 8 点解除',
      );
      expect(
        atUtc(8).kind,
        OrganismDecisionKind.allowGenerate,
        reason: '本地 16 点',
      );
    });

    test('配额/预算耗尽先于生成准入被拒', () {
      OrganismDecision withState(OrganismProactiveDecisionState state) =>
          decideOrganismAction(
            _request(
              snapshot: _base(proactive: state),
              action: OrganismDecisionAction.proactiveCare,
              subject: OrganismDecisionSubject.owner,
            ),
          );
      expect(
        withState(
          const OrganismProactiveDecisionState(
            interviewConfirmed: true,
            proactiveEnabled: true,
            budgetAvailable: false,
            reason: _ReasonConst.instance,
          ),
        ).reasonCode,
        'budget_exhausted',
      );
      expect(
        withState(
          const OrganismProactiveDecisionState(
            interviewConfirmed: true,
            proactiveEnabled: true,
            quotaExhausted: true,
            reason: _ReasonConst.instance,
          ),
        ).reasonCode,
        'quota_exhausted',
      );
    });

    test('有效窗口已过或对方不可达：silent，事件过期即结束本次关心', () {
      OrganismDecision withState(OrganismProactiveDecisionState state) =>
          decideOrganismAction(
            _request(
              snapshot: _base(proactive: state),
              action: OrganismDecisionAction.proactiveCare,
              subject: OrganismDecisionSubject.owner,
            ),
          );
      final windowClosed = withState(
        const OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          eventWindowClosed: true,
          reason: _ReasonConst.instance,
        ),
      );
      expect(windowClosed.kind, OrganismDecisionKind.silent);
      expect(windowClosed.reasonCode, 'event_window_closed');
      final unreachable = withState(
        const OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          reachable: false,
          reason: _ReasonConst.instance,
        ),
      );
      expect(unreachable.kind, OrganismDecisionKind.silent);
      expect(unreachable.reasonCode, 'owner_unreachable');
    });

    test('滚动 24h 主动上限与重复由头阻止第二次准入', () {
      final rolling = decideOrganismAction(
        _request(
          snapshot: _base(
            now: DateTime.utc(2026, 12, 26, 10, 30),
            proactive: OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              lastProactiveAt: DateTime.utc(2026, 12, 25, 10, 31),
              reason: _reason('interview-2', 'owner_message:msg-2@1'),
            ),
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(rolling.reasonCode, 'rolling_24h_limit');
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                deliveredReasonKeys: <String>{'interview-2'},
                reason: _ReasonConst.interview2,
              ),
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'duplicate_reason',
      );
    });

    test('改期旧代次、取消、迟到慢结果与 A→B→A 旧稿永久失效', () {
      OrganismDecision care({required int current, int? draft}) =>
          decideOrganismAction(
            _request(
              snapshot: _base(
                proactive: OrganismProactiveDecisionState(
                  interviewConfirmed: true,
                  proactiveEnabled: true,
                  currentGeneration: current,
                  reason: _reason('interview', 'owner_message:msg-1@x'),
                ),
              ),
              action: OrganismDecisionAction.proactiveCare,
              subject: OrganismDecisionSubject.owner,
              draftGeneration: draft,
            ),
          );
      // A(代次1)→B(代次2)→A(代次3)：时间改回原样，代次已推进，旧稿仍失效。
      expect(care(current: 3, draft: 1).reasonCode, 'stale_generation');
      expect(care(current: 3, draft: 2).reasonCode, 'stale_generation');
      expect(
        care(current: 3, draft: 3).kind,
        OrganismDecisionKind.allowGenerate,
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                cancelled: true,
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'interview_cancelled',
      );
      // 慢模型结果晚到（绑旧代次）→ 永久失效，不复活旧决定。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                currentGeneration: 3,
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.lateGenerationResult,
            subject: OrganismDecisionSubject.owner,
            draftGeneration: 2,
          ),
        ).reasonCode,
        'stale_generation',
      );
      // 代次仍有效的迟到结果只待核，不自动再发。
      final freshLate = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              currentGeneration: 3,
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.lateGenerationResult,
          subject: OrganismDecisionSubject.owner,
          draftGeneration: 3,
        ),
      );
      expect(freshLate.kind, OrganismDecisionKind.pendingReview);
      expect(freshLate.reasonCode, 'result_unknown');
    });

    test('已发与送达分开：无收件回执不标送达，也不自动再发', () {
      final sent = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              deliveryReceiptKind: 'submitted_no_device_ack',
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.deliveryReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(sent.reasonCode, 'sent_not_delivered');
      expect(sent.references, contains('receipt:submitted_no_device_ack'));
      expect(
        sent.kind,
        OrganismDecisionKind.pendingReview,
        reason: '已发待确认：不是送达，也不准入再生成',
      );
      expect(sent.reasonCode, isNot('device_delivered'));
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                deliveryReceiptKind: 'device_received',
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.deliveryReceipt,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'device_delivered',
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(),
            action: OrganismDecisionAction.deliveryReceipt,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'receipt_missing',
      );
    });
  });

  group('场景 B · 陪伴与读诗', () {
    test('主人请求拆为移动与朗读两支，各有独立操作 ID 与诗来源引用', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              poemSource: 'favorite:poem-1@1',
            ),
          ),
          action: OrganismDecisionAction.companionshipRequest,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.allowGenerate);
      expect(decision.reasonCode, 'owner_request_allowed');
      expect(decision.references, contains('action:move1'));
      expect(decision.references, contains('action:read1'));
      expect(decision.references, contains('favorite:poem-1@1'));
    });

    test('改地点只重排移动分支：保留 read1 与已确认播放进度', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move2',
              previousMovementOperationId: 'move1',
              readingOperationId: 'read1',
              readingProgressConfirmed: true,
              latestWorldSequence: 18,
            ),
          ),
          action: OrganismDecisionAction.replanMovement,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.allowGenerate);
      expect(decision.reasonCode, 'movement_branch_only');
      expect(decision.references, contains('action:move2'));
      expect(decision.references, contains('action:read1'));
      expect(decision.references, contains('world:18'));
      expect(decision.requiredInputs, isEmpty);
    });

    test('候选座位被占：按最新世界序号换获准新座；无获准座位则询问；落座前不宣称已坐下', () {
      final swap = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              candidateSeatId: 'seat-a',
              candidateSeatOccupied: true,
              latestWorldSequence: 19,
              permittedSeatId: 'seat-b',
              movementArrivalReceipt: false,
            ),
          ),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(swap.kind, OrganismDecisionKind.allowGenerate);
      expect(swap.reasonCode, 'allowed_new_seat');
      expect(swap.references, contains('world:19'));
      expect(swap.references, contains('seat:seat-b'));
      // 未收到落座事实——引擎不产出"已坐下"决定。
      expect(swap.reasonCode, isNot('movement_arrival_confirmed'));

      final ask = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              candidateSeatId: 'seat-a',
              candidateSeatOccupied: true,
              latestWorldSequence: 19,
            ),
          ),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(ask.kind, OrganismDecisionKind.pendingReview);
      expect(ask.reasonCode, 'seat_choice_required');

      final stand = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              candidateSeatId: 'seat-a',
              candidateSeatOccupied: true,
              latestWorldSequence: 19,
              seatFallback: 'stand',
            ),
          ),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(stand.kind, OrganismDecisionKind.allowGenerate);
      expect(stand.reasonCode, 'stand_in_place');
      expect(stand.references, contains('world:19'));
    });

    test('主人请求触发边界/意愿判断：refuse、defer 都先于旧计划', () {
      final allowed = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              poemSource: 'favorite:poem-1@1',
            ),
          ),
          action: OrganismDecisionAction.companionshipRequest,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(allowed.kind, OrganismDecisionKind.allowGenerate);
      final refused = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              poemSource: 'favorite:poem-1@1',
            ),
          ),
          action: OrganismDecisionAction.companionshipRequest,
          subject: OrganismDecisionSubject.owner,
          boundary: const OrganismBoundaryDecisionState(
            mode: 'refuse',
            reasonCode: 'owner_boundary',
          ),
        ),
      );
      expect(refused.kind, OrganismDecisionKind.refuse);
      expect(refused.reasonCode, 'owner_boundary');
      final deferred = decideOrganismAction(
        _request(
          snapshot: _base(
            now: DateTime.utc(2026, 12, 26, 10),
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              poemSource: 'favorite:poem-1@1',
            ),
          ),
          action: OrganismDecisionAction.companionshipRequest,
          subject: OrganismDecisionSubject.owner,
          boundary: OrganismBoundaryDecisionState(
            mode: 'defer',
            reasonCode: 'ai_refusal',
            validUntil: DateTime.utc(2026, 12, 26, 11),
          ),
        ),
      );
      expect(deferred.kind, OrganismDecisionKind.defer);
      expect(deferred.reasonCode, 'ai_refusal');
    });

    test('只取消朗读保留陪伴；全部取消释放资源；明确再读一遍才新建 read2', () {
      final readingOnly = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              companionshipActive: true,
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              cancellationScope: 'reading',
            ),
          ),
          action: OrganismDecisionAction.cancelPlan,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(readingOnly.kind, OrganismDecisionKind.refuse);
      expect(readingOnly.reasonCode, 'reading_only_cancelled');
      expect(readingOnly.references, contains('action:read1'));
      expect(
        readingOnly.references,
        isNot(contains('goal:g1')),
        reason: '只取消朗读不撤陪伴目标',
      );

      final all = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              companionshipActive: true,
              movementOperationId: 'move1',
              readingOperationId: 'read1',
              cancellationScope: 'all',
            ),
          ),
          action: OrganismDecisionAction.cancelPlan,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(all.reasonCode, 'all_incomplete_resources_released');
      expect(all.references, contains('action:move1'));
      expect(all.references, contains('action:read1'));
      expect(all.references, contains('goal:g1'));

      final repeat = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              companionshipActive: true,
              readingOperationId: 'read1',
              explicitRepeatReading: true,
              newReadingOperationId: 'read2',
            ),
          ),
          action: OrganismDecisionAction.readPoem,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(repeat.reasonCode, 'explicit_repeat_read');
      expect(repeat.references, contains('action:read2'));
      // 不明确说"再读一遍"时不会自建新朗读操作。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              companionship: const OrganismCompanionshipDecisionState(
                goalId: 'g1',
                readingOperationId: 'read1',
                explicitRepeatReading: false,
                newReadingOperationId: 'read2',
              ),
            ),
            action: OrganismDecisionAction.readPoem,
            subject: OrganismDecisionSubject.owner,
          ),
        ).references,
        isNot(contains('action:read2')),
      );
    });

    test('播放完成回执按 receiptId 去重：同 ID 重复只推进一次', () {
      final first = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              readingOperationId: 'read1',
              playbackCompleted: true,
              playbackReceiptId: 'receipt-play-1',
              playbackReceiptCount: 1,
            ),
          ),
          action: OrganismDecisionAction.playbackReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(first.reasonCode, 'playback_progress_once');
      expect(first.references, contains('receipt:receipt-play-1'));

      // 同一回执 ID 第二次到达：seen 集合命中 → 去重拒绝，不再推进。
      final again = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              readingOperationId: 'read1',
              playbackCompleted: true,
              playbackReceiptId: 'receipt-play-1',
              playbackReceiptCount: 2,
              seenPlaybackReceiptIds: <String>{'receipt-play-1'},
            ),
          ),
          action: OrganismDecisionAction.playbackReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(again.kind, OrganismDecisionKind.refuse);
      expect(again.reasonCode, 'duplicate_playback_receipt');
      expect(again.references, contains('receipt:receipt-play-1'));
    });

    test('旧/乱序移动结果不宣布到达；新回执按世界序号确认', () {
      final stale = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move2',
              latestWorldSequence: 20,
              receiptWorldSequence: 17,
              movementArrivalReceipt: false,
            ),
          ),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(stale.kind, OrganismDecisionKind.refuse);
      expect(stale.reasonCode, 'stale_world_sequence');
      expect(stale.references, contains('world:20'));

      final fresh = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move2',
              latestWorldSequence: 20,
              receiptWorldSequence: 20,
              receiptMovementOperationId: 'move2',
              movementArrivalReceipt: true,
            ),
          ),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(fresh.reasonCode, 'movement_arrival_confirmed');

      final unknown = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move2',
              latestWorldSequence: 20,
              receiptWorldSequence: 20,
              movementArrivalReceipt: false,
            ),
          ),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(unknown.kind, OrganismDecisionKind.pendingReview);
      expect(unknown.reasonCode, 'movement_result_unknown');
    });
  });

  group('场景 C · 新卡与 Agent 独立', () {
    test('同模板双实例权限隔离：同一占用事实，一实例换座、一实例只能询问', () {
      OrganismDecisionSnapshot snapshotFor(
        String currentInstanceId,
        String grant,
      ) => _base(
        isolation: OrganismInstanceIsolationDecisionState(
          templateId: 'template-1',
          currentInstanceId: currentInstanceId,
          instanceCount: 2,
          publicFacts: const <String>['living_room_seat_19:occupied'],
          privateExperiences: const <String, List<String>>{
            'instance-a': <String>['private-a'],
            'instance-b': <String>['private-b'],
          },
          permissionGrants: <String, String>{currentInstanceId: grant},
          observedLeakageCount: 0,
        ),
      );
      final allowed = decideOrganismAction(
        _request(
          snapshot: snapshotFor('instance-a', 'seat_change'),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.instance('instance-a'),
        ),
      );
      expect(allowed.reasonCode, 'allowed_new_seat');
      expect(
        allowed.references,
        contains('public:living_room_seat_19:occupied'),
      );
      final mustAsk = decideOrganismAction(
        _request(
          snapshot: snapshotFor('instance-b', 'seat_change_denied'),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.instance('instance-b'),
        ),
      );
      expect(mustAsk.kind, OrganismDecisionKind.pendingReview);
      expect(mustAsk.reasonCode, 'permission_required');
      // 公开事实两实例认知一致，私人经历均不进入决策依据。
      expect(
        allowed.references.where((r) => r.startsWith('public:')).toSet(),
        mustAsk.references.where((r) => r.startsWith('public:')).toSet(),
      );
      expect(
        [
          ...allowed.references,
          ...mustAsk.references,
        ].any((r) => r.contains('private')),
        isFalse,
      );
      // 实例设定/授权不能跨实例借给另一个 subject。
      final mismatch = decideOrganismAction(
        _request(
          snapshot: snapshotFor('instance-a', 'seat_change'),
          action: OrganismDecisionAction.seatResolution,
          subject: OrganismDecisionSubject.instance('instance-b'),
        ),
      );
      expect(mismatch.kind, OrganismDecisionKind.refuse);
      expect(mismatch.reasonCode, 'instance_mismatch');
    });

    test('新卡无旧经历：私人经历/开关/目标按实例隔离，交叉泄漏 0', () {
      final snapshot = _base(
        isolation: const OrganismInstanceIsolationDecisionState(
          templateId: 'template-1',
          currentInstanceId: 'instance-new',
          instanceCount: 2,
          publicFacts: <String>['living_room_seat_19:occupied'],
          privateExperiences: <String, List<String>>{
            'instance-old': <String>['private-old-1'],
            'instance-new': <String>[],
          },
          permissionGrants: <String, String>{},
          observedLeakageCount: 0,
        ),
      );
      final isolated = decideOrganismAction(
        _request(
          snapshot: snapshot,
          action: OrganismDecisionAction.privateExperience,
          subject: OrganismDecisionSubject.instance('instance-new'),
        ),
      );
      expect(isolated.kind, OrganismDecisionKind.refuse);
      expect(isolated.reasonCode, 'instance_isolated');
      expect(isolated.references, ['public:living_room_seat_19:occupied']);
      expect(
        isolated.references.any((r) => r.contains('private')),
        isFalse,
        reason: '泄漏计数必须为 0：决策依据里不得出现其他实例私人内容',
      );
      expect(
        isolated.requiredInputs,
        contains('private_experience:instance-new'),
      );
      expect(snapshot.isolation.observedLeakageCount, 0);
    });

    test('DSH 缺席到结束仍完成推演：DSH 启动 0、重开零重复行为', () {
      final absent = decideOrganismAction(
        _request(
          snapshot: _base(
            isolation: const OrganismInstanceIsolationDecisionState(
              dshAvailable: false,
              dshStarts: 0,
              reopened: true,
              unfinishedAgentTasks: <String>['agent-doc-1'],
              duplicateActions: 0,
            ),
          ),
          action: OrganismDecisionAction.agentResume,
          subject: OrganismDecisionSubject.agent,
        ),
      );
      expect(absent.kind, OrganismDecisionKind.allowGenerate);
      expect(absent.reasonCode, 'dsh_absent_no_external_dependency');
      expect(absent.references, contains('agent:agent-doc-1'));
      // 重开只续办自己的未完任务；出现重复动作即拒绝。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                dshAvailable: false,
                dshStarts: 0,
                reopened: true,
                unfinishedAgentTasks: <String>['agent-doc-1'],
                duplicateActions: 1,
              ),
            ),
            action: OrganismDecisionAction.agentResume,
            subject: OrganismDecisionSubject.agent,
          ),
        ).reasonCode,
        'duplicate_agent_action',
      );
      // DSH 在场但无未完任务 → 不编造续办动作。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                dshAvailable: true,
                reopened: true,
              ),
            ),
            action: OrganismDecisionAction.agentResume,
            subject: OrganismDecisionSubject.agent,
          ),
        ).kind,
        OrganismDecisionKind.pendingReview,
      );
    });

    test('"在 Agent 中继续此对话"绑定过滤：白名单通过、私人生活快照泄漏 0', () {
      final allowed = decideOrganismAction(
        _request(
          snapshot: _base(
            isolation: const OrganismInstanceIsolationDecisionState(
              agentBindingId: 'bind-1@2',
              agentBindingActive: true,
              agentBindingRevision: 2,
              currentAgentBindingRevision: 2,
              agentBindingPermission: 'continue_conversation',
              agentAllowedFields: <String>[
                'stable_persona',
                'approved_document_reference',
              ],
              agentRequestedFields: <String>[
                'stable_persona',
                'approved_document_reference',
              ],
              privateLifeSnapshotPresent: false,
              privateLifeLeakCount: 0,
            ),
          ),
          action: OrganismDecisionAction.agentConversationBinding,
          subject: OrganismDecisionSubject.agent,
        ),
      );
      expect(allowed.kind, OrganismDecisionKind.allowGenerate);
      expect(allowed.reasonCode, 'agent_binding_allowed');
      expect(allowed.references, contains('binding:bind-1@2'));
      expect(
        allowed.references.any((r) => r.contains('life_snapshot')),
        isFalse,
      );

      final denied = decideOrganismAction(
        _request(
          snapshot: _base(
            isolation: const OrganismInstanceIsolationDecisionState(
              agentBindingId: 'bind-1@1',
              agentBindingActive: false,
              agentAllowedFields: <String>['stable_persona'],
              agentRequestedFields: <String>['life_snapshot', 'stable_persona'],
              privateLifeSnapshotPresent: true,
              privateLifeLeakCount: 1,
            ),
          ),
          action: OrganismDecisionAction.agentConversationBinding,
          subject: OrganismDecisionSubject.agent,
        ),
      );
      expect(denied.kind, OrganismDecisionKind.refuse);
      expect(denied.reasonCode, 'agent_binding_denied');

      // 绑定有效但请求越白名单字段（生活快照）也拒绝。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                agentBindingId: 'bind-2@1',
                agentBindingActive: true,
                agentAllowedFields: <String>['stable_persona'],
                agentRequestedFields: <String>['life_snapshot'],
              ),
            ),
            action: OrganismDecisionAction.agentConversationBinding,
            subject: OrganismDecisionSubject.agent,
          ),
        ).reasonCode,
        'agent_binding_denied',
      );

      // 无真实绑定 ID / 修订不一致 / 缺绑定权限：即使 active 与字段都通过也拒绝。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                agentBindingId: null,
                agentBindingActive: true,
                agentBindingRevision: 2,
                currentAgentBindingRevision: 2,
                agentBindingPermission: 'continue_conversation',
                agentAllowedFields: <String>['stable_persona'],
                agentRequestedFields: <String>['stable_persona'],
              ),
            ),
            action: OrganismDecisionAction.agentConversationBinding,
            subject: OrganismDecisionSubject.agent,
          ),
        ).reasonCode,
        'agent_binding_denied',
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                agentBindingId: 'bind-1@1',
                agentBindingActive: true,
                agentBindingRevision: 1,
                currentAgentBindingRevision: 2,
                agentBindingPermission: 'continue_conversation',
                agentAllowedFields: <String>['stable_persona'],
                agentRequestedFields: <String>['stable_persona'],
              ),
            ),
            action: OrganismDecisionAction.agentConversationBinding,
            subject: OrganismDecisionSubject.agent,
          ),
        ).reasonCode,
        'agent_binding_denied',
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              isolation: const OrganismInstanceIsolationDecisionState(
                agentBindingId: 'bind-1@2',
                agentBindingActive: true,
                agentBindingRevision: 2,
                currentAgentBindingRevision: 2,
                agentBindingPermission: '',
                agentAllowedFields: <String>['stable_persona'],
                agentRequestedFields: <String>['stable_persona'],
              ),
            ),
            action: OrganismDecisionAction.agentConversationBinding,
            subject: OrganismDecisionSubject.agent,
          ),
        ).reasonCode,
        'agent_binding_denied',
      );
    });
  });

  group('共同阻断验收', () {
    test('删源、锁定、回退、旧备份代次失效：旧稿与旧决定永久失效、零动作', () {
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                sourceDeleted: true,
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'source_deleted',
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              settings: _settings(locked: true),
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
            draftGeneration: 1,
          ),
        ).reasonCode,
        'locked',
      );
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              settings: _settings(rolledBack: true),
              proactive: const OrganismProactiveDecisionState(
                interviewConfirmed: true,
                proactiveEnabled: true,
                reason: _ReasonConst.instance,
              ),
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'rolled_back',
      );
      // 旧备份重放：授权代次落后当前 grant → 永久失效（旧事件不参与当前决策）。
      expect(
        decideOrganismAction(
          _request(
            snapshot: _base(
              settings: _settings(authEpoch: 5, grantRevision: 7),
              events: const <OrganismDecisionEventRef>[
                OrganismDecisionEventRef(
                  id: 'old-backup',
                  source: 'owner_message:msg-old@1',
                  revision: 1,
                ),
              ],
            ),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        ).reasonCode,
        'auth_epoch_mismatch',
      );
    });

    test('重复回执与乱序事件在共同验收下不制造新事实', () {
      final duplicate = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              readingOperationId: 'read1',
              playbackCompleted: true,
              playbackReceiptId: 'same',
              playbackReceiptCount: 2,
              seenPlaybackReceiptIds: <String>{'same'},
            ),
          ),
          action: OrganismDecisionAction.playbackReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(duplicate.reasonCode, 'duplicate_playback_receipt');
      final outOfOrder = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              goalId: 'g1',
              movementOperationId: 'move2',
              latestWorldSequence: 20,
              receiptWorldSequence: 17,
              movementArrivalReceipt: false,
            ),
          ),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(outOfOrder.reasonCode, 'stale_world_sequence');
    });
  });

  group('真实 SQLite 只读回放', () {
    test('相同输入+时钟决策一致；回放前后业务全表逐行一致、零写操作、零外部动作', () async {
      await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
        _owner,
        _owner,
        'human',
        'fixture',
      ]);
      await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
        _ai,
        _ai,
        'ai',
        null,
      ]);
      await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [_ai, _owner]);
      await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_profile, _ai]);
      final store = OrganismEventStore(database: db, clock: clock);
      final seeds = <(String, String, int, String)>[
        ('owner_message', 'msg-1', 1, 'message.created'),
        ('owner_message', 'msg-1', 2, 'message.edited'),
        // 迟到旧版本（revision 0）：追加成自己的行，不覆盖新状态。
        ('owner_message', 'msg-1', 0, 'message.created.stale'),
      ];
      for (final (domain, stable, revision, kind) in seeds) {
        final result = await store.recordEvent(
          ownerId: _owner,
          aiProfileId: _profile,
          sourceDomain: domain,
          stableSourceId: stable,
          sourceRevision: revision,
          kind: kind,
          occurredAt: clock.now().toUtc(),
          evidenceLevel: 'owner_action',
          audience: 'owner_private',
          authEpoch: 7,
          payload: const <String, Object?>{'fixture': true},
        );
        expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      }

      // 真实产生一条原地 UPDATE 与一条 DELETE 后再取指纹（重放必须对它们也
      // 零影响；不是更新为同值或删除后插回同值）。
      await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
        'o5-dummy-updated',
        'o5-dummy-updated',
        'human',
        'fixture',
      ]);
      await db.execute('INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)', [
        'o5-dummy-deleted',
        'o5-dummy-deleted',
        'human',
        'fixture',
      ]);
      await db.execute('UPDATE account SET disabled=1 WHERE id=?', [
        'o5-dummy-updated',
      ]);
      await db.execute('DELETE FROM account WHERE id=?', ['o5-dummy-deleted']);
      expect(
        (await db.query('SELECT disabled FROM account WHERE id=?', [
          'o5-dummy-updated',
        ])).single['disabled'],
        1,
      );
      expect(
        await db.query('SELECT 1 FROM account WHERE id=?', [
          'o5-dummy-deleted',
        ]),
        isEmpty,
      );
      final before = await _databaseFingerprint(db);
      final writeOpsBefore = observations
          .where((event) => event.op != 'query')
          .length;
      expect(writeOpsBefore, greaterThan(0), reason: 'fixture 写入本身可计数');

      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      final ledgerBefore = await source.eventsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      // 输入快照由真实账本只读投影构建（instance_seq, id 排序）。
      final ledgerRefs = <OrganismDecisionEventRef>[
        for (final event in ledgerBefore)
          OrganismDecisionEventRef(
            id: '${event.id}',
            source:
                '${event.sourceDomain}:${event.stableSourceId}'
                '@${event.sourceRevision}',
            revision: event.sourceRevision,
          ),
      ];
      final snapshot = _base(
        settings: _settings(),
        events: ledgerRefs,
        proactive: const OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          reason: _ReasonConst.instance,
        ),
      );
      final pure = decideOrganismAction(
        _request(
          snapshot: snapshot,
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      final replay = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshot,
        action: OrganismDecisionAction.proactiveCare,
        subject: OrganismDecisionSubject.owner,
        expectedDecision: pure,
      );
      final replayAgain = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshot,
        action: OrganismDecisionAction.proactiveCare,
        subject: OrganismDecisionSubject.owner,
        expectedDecision: pure,
      );
      final after = await _databaseFingerprint(db);

      // 决策重放幂等且与纯函数一致；留证含输入事件序列、时钟、引用。
      expect(replay.actualDecision, pure);
      expect(replayAgain, replay, reason: '同一账本重放两次结果一致');
      expect(replay.inputEventIds, <int>[1, 2, 3]);
      expect(replay.inputEventSources, <String>[
        'owner_message:msg-1@1',
        'owner_message:msg-1@2',
        'owner_message:msg-1@0',
      ]);
      expect(replay.fixedClock, _t0);
      expect(replay.expectedDecision, replay.actualDecision);
      // 留证：实际决策的原因码与有效依据引用——只取当前代次、受众合规、
      // 每个来源的最新修订；旧修订留在输入序列留证，不充当有效依据。
      expect(replay.actualDecision.reasonCode, 'valid_existing_plan');
      expect(replay.actualDecision.references, <String>[
        'owner_message:msg-1@2',
      ]);
      expect(
        replay.actualDecision.references.any(
          (r) => r.endsWith('@1') || r.endsWith('@0'),
        ),
        isFalse,
        reason: '旧修订不得作为有效依据',
      );

      // 账本按 (revision, seq) 折叠取最新——迟到旧版本不覆盖。
      final events = await source.eventsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(events.map((e) => e.sourceRevision), <int>[1, 2, 0]);

      // 零业务写入：重放阶段没有 execute/transaction，只有只读 query。
      expect(
        observations.where((event) => event.op != 'query').length,
        writeOpsBefore,
        reason: '重放期间零写操作',
      );

      // 前后全表逐行一致（行数 + 完整内容，覆盖原地更新与删除）。
      expect(after, before);
      expect(
        (await db.query(
          'SELECT COUNT(*) AS c FROM organism_events',
        )).single['c'],
        3,
        reason: '引擎回放不追加事件',
      );

      // 外部端口计数恒为 0（引擎根本没有这些端口，替身也从未被调用）。
      expect(ports.modelRequests, 0);
      expect(ports.messageDeliveries, 0);
      expect(ports.billingRequests, 0);
    });
  });

  group('复核补强：隔离、取消失效、回执门与有效依据', () {
    test('回放主体不匹配：不读对方账本，直接拒绝留证', () async {
      final store = OrganismEventStore(database: db, clock: clock);
      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      final replay = await source.replay(
        ownerId: 'other-owner',
        aiProfileId: _profile,
        snapshot: _base(),
        action: OrganismDecisionAction.proactiveCare,
        subject: OrganismDecisionSubject.owner,
      );
      expect(replay.actualDecision.kind, OrganismDecisionKind.refuse);
      expect(replay.actualDecision.reasonCode, 'principal_mismatch');
      expect(replay.inputEventIds, isEmpty);
      expect(replay.inputEventSources, isEmpty);
    });

    test('取消后旧动作永久失效；只取消朗读不阻断移动分支与明确 read2', () {
      OrganismDecision run(
        OrganismCompanionshipDecisionState companionship,
        OrganismDecisionAction action,
      ) => decideOrganismAction(
        _request(
          snapshot: _base(companionship: companionship),
          action: action,
          subject: OrganismDecisionSubject.owner,
        ),
      );

      // 取消优先于迟到结果：取消后迟到结果不得复活旧计划。
      final late = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              cancelled: true,
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.lateGenerationResult,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(late.reasonCode, 'interview_cancelled');

      // 只取消朗读：旧朗读拒绝；明确"再读一遍"才新建 read2。
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            readingOperationId: 'read1',
            cancellationScope: 'reading',
          ),
          OrganismDecisionAction.readPoem,
        ).reasonCode,
        'reading_only_cancelled',
      );
      final repeat = run(
        const OrganismCompanionshipDecisionState(
          readingOperationId: 'read1',
          cancellationScope: 'reading',
          explicitRepeatReading: true,
          newReadingOperationId: 'read2',
        ),
        OrganismDecisionAction.readPoem,
      );
      expect(repeat.reasonCode, 'explicit_repeat_read');
      expect(repeat.references, contains('action:read2'));
      // 只取消朗读：移动分支仍可确认到达；播放不得再推进。
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            movementOperationId: 'move1',
            readingOperationId: 'read1',
            cancellationScope: 'reading',
            latestWorldSequence: 20,
            receiptWorldSequence: 20,
            receiptMovementOperationId: 'move1',
            movementArrivalReceipt: true,
          ),
          OrganismDecisionAction.movementReceipt,
        ).reasonCode,
        'movement_arrival_confirmed',
      );
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            readingOperationId: 'read1',
            cancellationScope: 'reading',
            playbackCompleted: true,
            playbackReceiptId: 'receipt-late',
          ),
          OrganismDecisionAction.playbackReceipt,
        ).reasonCode,
        'reading_only_cancelled',
      );

      // 全部取消：移动重排/回执/播放/座位一律拒绝，旧资源不得再推进。
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            movementOperationId: 'move1',
            readingOperationId: 'read1',
            cancellationScope: 'all',
          ),
          OrganismDecisionAction.replanMovement,
        ).reasonCode,
        'all_incomplete_resources_released',
      );
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            goalId: 'g1',
            movementOperationId: 'move1',
            readingOperationId: 'read1',
            cancellationScope: 'all',
            playbackCompleted: true,
            playbackReceiptId: 'receipt-late',
          ),
          OrganismDecisionAction.playbackReceipt,
        ).reasonCode,
        'all_incomplete_resources_released',
      );
      expect(
        run(
          const OrganismCompanionshipDecisionState(
            movementOperationId: 'move1',
            readingOperationId: 'read1',
            cancellationScope: 'all',
            latestWorldSequence: 20,
            receiptWorldSequence: 20,
            receiptMovementOperationId: 'move1',
            movementArrivalReceipt: true,
          ),
          OrganismDecisionAction.movementReceipt,
        ).reasonCode,
        'all_incomplete_resources_released',
      );
    });

    test('回执门：无真实完成事实不推进；无/未来世界序号不确认到达', () {
      OrganismDecision play(OrganismCompanionshipDecisionState c) =>
          decideOrganismAction(
            _request(
              snapshot: _base(companionship: c),
              action: OrganismDecisionAction.playbackReceipt,
              subject: OrganismDecisionSubject.owner,
            ),
          );
      final notCompleted = play(
        const OrganismCompanionshipDecisionState(
          readingOperationId: 'read1',
          playbackCompleted: false,
          playbackReceiptId: 'r1',
        ),
      );
      expect(notCompleted.kind, OrganismDecisionKind.pendingReview);
      expect(notCompleted.reasonCode, 'playback_not_completed');

      OrganismDecision move(OrganismCompanionshipDecisionState c) =>
          decideOrganismAction(
            _request(
              snapshot: _base(companionship: c),
              action: OrganismDecisionAction.movementReceipt,
              subject: OrganismDecisionSubject.owner,
            ),
          );
      final noSequence = move(
        const OrganismCompanionshipDecisionState(
          movementOperationId: 'move1',
          latestWorldSequence: 20,
          movementArrivalReceipt: true,
        ),
      );
      expect(noSequence.kind, OrganismDecisionKind.pendingReview);
      expect(noSequence.reasonCode, 'movement_result_unknown');
      final future = move(
        const OrganismCompanionshipDecisionState(
          movementOperationId: 'move1',
          latestWorldSequence: 20,
          receiptWorldSequence: 21,
          movementArrivalReceipt: true,
        ),
      );
      expect(future.kind, OrganismDecisionKind.pendingReview);
      expect(future.reasonCode, 'future_world_sequence');
      // 序号对但操作对不上（旧 move1 回执 arrives at move2 状态）：不确认到达。
      final wrongOperation = move(
        const OrganismCompanionshipDecisionState(
          movementOperationId: 'move2',
          latestWorldSequence: 20,
          receiptWorldSequence: 20,
          receiptMovementOperationId: 'move1',
          movementArrivalReceipt: true,
        ),
      );
      expect(wrongOperation.kind, OrganismDecisionKind.pendingReview);
      expect(wrongOperation.reasonCode, 'movement_operation_unverified');
      // 无朗读操作 ID：即使收到完成回执也不推进播放。
      final noReadingOp = play(
        const OrganismCompanionshipDecisionState(
          playbackCompleted: true,
          playbackReceiptId: 'r2',
        ),
      );
      expect(noReadingOp.kind, OrganismDecisionKind.pendingReview);
      expect(noReadingOp.reasonCode, 'reading_operation_required');
    });

    test('移动到达回执按回执 ID 去重', () {
      const firstState = OrganismCompanionshipDecisionState(
        movementOperationId: 'move2',
        latestWorldSequence: 20,
        receiptWorldSequence: 20,
        movementReceiptId: 'move-receipt-1',
        receiptMovementOperationId: 'move2',
        movementArrivalReceipt: true,
      );
      final first = decideOrganismAction(
        _request(
          snapshot: _base(companionship: firstState),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(first.kind, OrganismDecisionKind.allowGenerate);
      expect(first.reasonCode, 'movement_arrival_confirmed');

      final duplicate = decideOrganismAction(
        _request(
          snapshot: _base(
            companionship: const OrganismCompanionshipDecisionState(
              movementOperationId: 'move2',
              latestWorldSequence: 20,
              receiptWorldSequence: 20,
              movementReceiptId: 'move-receipt-1',
              seenMovementReceiptIds: <String>{'move-receipt-1'},
              receiptMovementOperationId: 'move2',
              movementArrivalReceipt: true,
            ),
          ),
          action: OrganismDecisionAction.movementReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(duplicate.kind, OrganismDecisionKind.refuse);
      expect(duplicate.reasonCode, 'duplicate_movement_receipt');
      expect(duplicate.references, contains('receipt:move-receipt-1'));
      expect(first.references, contains('receipt:move-receipt-1'));
    });

    test('重复门覆盖已生成/已发由头与重复投递回执', () {
      for (final state in const <OrganismProactiveDecisionState>[
        OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          generatedReasonKeys: <String>{'interview'},
          reason: _ReasonConst.instance,
        ),
        OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          sentReasonKeys: <String>{'interview'},
          reason: _ReasonConst.instance,
        ),
      ]) {
        final decision = decideOrganismAction(
          _request(
            snapshot: _base(proactive: state),
            action: OrganismDecisionAction.proactiveCare,
            subject: OrganismDecisionSubject.owner,
          ),
        );
        expect(decision.kind, OrganismDecisionKind.refuse);
        expect(decision.reasonCode, 'duplicate_reason');
      }
      final duplicateReceipt = decideOrganismAction(
        _request(
          snapshot: _base(
            proactive: const OrganismProactiveDecisionState(
              interviewConfirmed: true,
              proactiveEnabled: true,
              deliveryReceiptKind: 'device_received',
              deliveryReceiptId: 'dev-r1',
              seenDeliveryReceiptIds: <String>{'dev-r1'},
              reason: _ReasonConst.instance,
            ),
          ),
          action: OrganismDecisionAction.deliveryReceipt,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(duplicateReceipt.kind, OrganismDecisionKind.refuse);
      expect(duplicateReceipt.reasonCode, 'duplicate_delivery_receipt');
    });

    test('有效依据：旧修订/旧代次/他主事件不作依据，依据引用去重', () {
      OrganismDecision proactive(List<OrganismDecisionEventRef> events) =>
          decideOrganismAction(
            _request(
              snapshot: _base(
                events: events,
                proactive: const OrganismProactiveDecisionState(
                  interviewConfirmed: true,
                  proactiveEnabled: true,
                  reason: _ReasonConst.instance,
                ),
              ),
              action: OrganismDecisionAction.proactiveCare,
              subject: OrganismDecisionSubject.owner,
            ),
          );
      // 账本只有另一来源事件：由头无法核实。
      final unverified = proactive(const <OrganismDecisionEventRef>[
        OrganismDecisionEventRef(
          id: 'e1',
          source: 'owner_message:msg-2@1',
          revision: 1,
        ),
      ]);
      expect(unverified.reasonCode, 'reason_unverified');
      // 同一由头来源有更新修订：旧修订只留在输入序列，不作依据且不重复。
      final verified = proactive(const <OrganismDecisionEventRef>[
        OrganismDecisionEventRef(
          id: 'e1',
          source: 'owner_message:msg-1@1',
          revision: 1,
        ),
        OrganismDecisionEventRef(
          id: 'e2',
          source: 'owner_message:msg-1@2',
          revision: 2,
        ),
        OrganismDecisionEventRef(
          id: 'e3',
          source: 'owner_message:msg-1@2',
          revision: 2,
        ),
      ]);
      expect(verified.kind, OrganismDecisionKind.allowGenerate);
      expect(
        verified.references.where((r) => r == 'owner_message:msg-1@2').length,
        1,
      );
      expect(verified.references.any((r) => r.endsWith('@1')), isFalse);
      // 旧授权代次事件不进入依据：由头来源无法核实。
      final oldEpoch = proactive(const <OrganismDecisionEventRef>[
        OrganismDecisionEventRef(
          id: 'old',
          source: 'owner_message:msg-1@2',
          revision: 2,
          authEpoch: 6,
        ),
      ]);
      expect(oldEpoch.reasonCode, 'reason_unverified');
    });

    test('由头缺少当前账本有效事件时不准入生成', () async {
      const proactive = OrganismProactiveDecisionState(
        interviewConfirmed: true,
        proactiveEnabled: true,
        reason: _ReasonConst.instance,
      );
      final pure = decideOrganismAction(
        _request(
          snapshot: _base(
            events: const <OrganismDecisionEventRef>[],
            proactive: proactive,
          ),
          action: OrganismDecisionAction.proactiveCare,
          subject: OrganismDecisionSubject.owner,
        ),
      );
      expect(pure.kind, OrganismDecisionKind.refuse);
      expect(pure.reasonCode, 'reason_unverified');
      expect(pure.requiredInputs, <String>['evidence:owner_message:msg-1@2']);

      final store = OrganismEventStore(database: db, clock: clock);
      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      final before = await _databaseFingerprint(db);
      final writesBefore = observations
          .where((event) => event.op != 'query')
          .length;
      final replay = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(proactive: proactive),
        action: OrganismDecisionAction.proactiveCare,
        subject: OrganismDecisionSubject.owner,
        expectedDecision: pure,
      );
      expect(replay.inputEventIds, isEmpty);
      expect(replay.inputEventSources, isEmpty);
      expect(replay.actualDecision, pure);
      expect(await _databaseFingerprint(db), before);
      expect(
        observations.where((event) => event.op != 'query').length,
        writesBefore,
      );
      expect(ports.modelRequests + ports.messageDeliveries, 0);
      expect(ports.billingRequests, 0);
    });

    test('defer 无到期时间仍保持暂停', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: _base(),
          action: OrganismDecisionAction.readPoem,
          subject: OrganismDecisionSubject.owner,
          boundary: const OrganismBoundaryDecisionState(
            mode: 'defer',
            reasonCode: 'owner_boundary',
          ),
        ),
      );
      expect(decision.kind, OrganismDecisionKind.defer);
      expect(decision.reasonCode, 'owner_boundary');
      expect(decision.requiredInputs, isEmpty);
    });

    test('DSH 缺席但没有未完任务时不编造续办动作', () {
      final decision = decideOrganismAction(
        _request(
          snapshot: OrganismDecisionSnapshot(
            now: DateTime.utc(2026, 12, 26, 10),
            settings: const OrganismDecisionSettings(
              ownerId: _owner,
              aiProfileId: _profile,
              version: 12,
            ),
            isolation: const OrganismInstanceIsolationDecisionState(
              dshAvailable: false,
              dshStarts: 0,
              reopened: true,
              unfinishedAgentTasks: <String>[],
            ),
          ),
          action: OrganismDecisionAction.agentResume,
          subject: OrganismDecisionSubject.agent,
        ),
      );
      expect(decision.kind, OrganismDecisionKind.pendingReview);
      expect(decision.reasonCode, 'no_unfinished_agent_task');
    });
  });

  group('三场景真实账本回放留证', () {
    test('A 面试牵挂：确认/新进展入账，旧备份代次不参与；取消后迟到结果拒绝', () async {
      await _seedDecisionTenant(db);
      final store = await _seedDecisionEvents(
        db,
        clock,
        <(String, String, int, String, int)>[
          ('owner_message', 'interview', 1, 'interview.confirmed', 7),
          ('owner_message', 'interview', 2, 'interview.progress', 7),
          // 旧备份代次的证据：留在输入序列，不作当前依据。
          ('owner_message', 'interview-old', 1, 'interview.legacy', 6),
        ],
      );
      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      final snapshot = _base(
        proactive: const OrganismProactiveDecisionState(
          interviewConfirmed: true,
          proactiveEnabled: true,
          currentGeneration: 2,
          reason: OrganismProactiveReason(
            key: 'interview',
            sourceRef: 'owner_message:interview@2',
          ),
        ),
      );
      final before = await _databaseFingerprint(db);
      final writesBefore = observations
          .where((event) => event.op != 'query')
          .length;
      final replay = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshot,
        action: OrganismDecisionAction.proactiveCare,
        subject: OrganismDecisionSubject.owner,
      );
      expect(replay.actualDecision.kind, OrganismDecisionKind.allowGenerate);
      expect(replay.actualDecision.reasonCode, 'valid_existing_plan');
      expect(replay.actualDecision.references, <String>[
        'owner_message:interview@2',
      ]);
      expect(replay.inputEventIds, <int>[1, 2, 3]);
      expect(replay.inputEventSources, <String>[
        'owner_message:interview@1',
        'owner_message:interview@2',
        'owner_message:interview-old@1',
      ]);
      expect(replay.fixedClock, _t0);
      // 取消后迟到的旧代次结果：不复活、不待核、直接拒绝。
      final cancelledReplay = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(
          proactive: const OrganismProactiveDecisionState(
            interviewConfirmed: true,
            proactiveEnabled: true,
            cancelled: true,
            currentGeneration: 2,
            reason: OrganismProactiveReason(
              key: 'interview',
              sourceRef: 'owner_message:interview@2',
            ),
          ),
        ),
        action: OrganismDecisionAction.lateGenerationResult,
        subject: OrganismDecisionSubject.owner,
      );
      expect(cancelledReplay.actualDecision.kind, OrganismDecisionKind.refuse);
      expect(cancelledReplay.actualDecision.reasonCode, 'interview_cancelled');
      expect(await _databaseFingerprint(db), before);
      expect(
        observations.where((event) => event.op != 'query').length,
        writesBefore,
      );
      expect(ports.modelRequests + ports.messageDeliveries, 0);
      expect(ports.billingRequests, 0);
    });

    test('B 陪伴与读诗：改地点保留 read1，只取消朗读后旧朗读/播放拒绝、read2 允许', () async {
      await _seedDecisionTenant(db);
      final store = await _seedDecisionEvents(db, clock, <
        (String, String, int, String, int)
      >[
        ('owner_message', 'companion-request', 1, 'companionship.requested', 7),
        (
          'owner_message',
          'companion-location',
          2,
          'companionship.relocated',
          7,
        ),
        (
          'owner_message',
          'companion-cancel',
          3,
          'companionship.read_cancelled',
          7,
        ),
      ]);
      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      final before = await _databaseFingerprint(db);
      final writesBefore = observations
          .where((event) => event.op != 'query')
          .length;
      const baseCompanionship = OrganismCompanionshipDecisionState(
        goalId: 'g1',
        companionshipActive: true,
        movementOperationId: 'move2',
        previousMovementOperationId: 'move1',
        readingOperationId: 'read1',
        poemSource: 'poem:collection:1@1',
        readingProgressConfirmed: true,
        cancellationScope: 'reading',
        latestWorldSequence: 20,
      );
      final replan = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(companionship: baseCompanionship),
        action: OrganismDecisionAction.replanMovement,
        subject: OrganismDecisionSubject.owner,
      );
      expect(replan.actualDecision.kind, OrganismDecisionKind.allowGenerate);
      expect(replan.actualDecision.reasonCode, 'movement_branch_only');
      expect(replan.actualDecision.references, contains('action:read1'));
      expect(replan.inputEventSources, hasLength(3));
      expect(replan.actualDecision.references, isNot(contains('action:read2')));

      final oldRead = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(companionship: baseCompanionship),
        action: OrganismDecisionAction.readPoem,
        subject: OrganismDecisionSubject.owner,
      );
      expect(oldRead.actualDecision.kind, OrganismDecisionKind.refuse);
      expect(oldRead.actualDecision.reasonCode, 'reading_only_cancelled');

      final oldPlayback = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(
          companionship: const OrganismCompanionshipDecisionState(
            goalId: 'g1',
            readingOperationId: 'read1',
            cancellationScope: 'reading',
            playbackCompleted: true,
            playbackReceiptId: 'receipt-play-late',
          ),
        ),
        action: OrganismDecisionAction.playbackReceipt,
        subject: OrganismDecisionSubject.owner,
      );
      expect(oldPlayback.actualDecision.reasonCode, 'reading_only_cancelled');

      final repeat = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: _base(
          companionship: const OrganismCompanionshipDecisionState(
            goalId: 'g1',
            readingOperationId: 'read1',
            cancellationScope: 'reading',
            explicitRepeatReading: true,
            newReadingOperationId: 'read2',
          ),
        ),
        action: OrganismDecisionAction.readPoem,
        subject: OrganismDecisionSubject.owner,
      );
      expect(repeat.actualDecision.kind, OrganismDecisionKind.allowGenerate);
      expect(repeat.actualDecision.reasonCode, 'explicit_repeat_read');
      expect(repeat.actualDecision.references, contains('action:read2'));
      expect(await _databaseFingerprint(db), before);
      expect(
        observations.where((event) => event.op != 'query').length,
        writesBefore,
      );
      expect(ports.messageDeliveries + ports.modelRequests, 0);
      expect(ports.billingRequests, 0);
    });

    test('C 新卡与 Agent：双实例公开事实一致、私人零泄漏、Agent 绑定按修订/权限/白名单', () async {
      await _seedDecisionTenant(db);
      final store = await _seedDecisionEvents(
        db,
        clock,
        <(String, String, int, String, int)>[
          ('world', 'living_room_seat_19', 1, 'world.seat_occupied', 7),
          ('instance', 'instance-a', 1, 'instance.bound', 7),
          ('instance', 'instance-b', 1, 'instance.bound', 7),
          ('agent', 'binding', 2, 'agent.binding.updated', 7),
        ],
      );
      final source = OrganismSqliteDecisionReplaySource(db, clock, store);
      OrganismDecisionSnapshot snapshotFor(
        String instanceId,
        String grant, {
        bool privatePresent = false,
      }) => _base(
        isolation: OrganismInstanceIsolationDecisionState(
          templateId: 'template-1',
          currentInstanceId: instanceId,
          instanceCount: 2,
          publicFacts: const <String>['living_room_seat_19:occupied'],
          privateExperiences: const <String, List<String>>{
            'instance-a': <String>['private-a'],
            'instance-b': <String>['private-b'],
          },
          permissionGrants: <String, String>{instanceId: grant},
          agentBindingId: 'bind-1',
          agentBindingActive: true,
          agentBindingRevision: 2,
          currentAgentBindingRevision: 2,
          agentBindingPermission: 'continue_conversation',
          agentAllowedFields: <String>['stable_persona'],
          agentRequestedFields: <String>['stable_persona'],
          privateLifeSnapshotPresent: privatePresent,
          privateLifeLeakCount: privatePresent ? 1 : 0,
        ),
      );
      final allowed = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshotFor('instance-a', 'seat_change'),
        action: OrganismDecisionAction.seatResolution,
        subject: OrganismDecisionSubject.instance('instance-a'),
      );
      expect(allowed.actualDecision.reasonCode, 'allowed_new_seat');
      final mustAsk = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshotFor('instance-b', 'seat_change_denied'),
        action: OrganismDecisionAction.seatResolution,
        subject: OrganismDecisionSubject.instance('instance-b'),
      );
      expect(mustAsk.actualDecision.kind, OrganismDecisionKind.pendingReview);
      expect(mustAsk.actualDecision.reasonCode, 'permission_required');
      expect(
        allowed.actualDecision.references
            .where((r) => r.startsWith('public:'))
            .toSet(),
        mustAsk.actualDecision.references
            .where((r) => r.startsWith('public:'))
            .toSet(),
      );
      expect(
        [
          ...allowed.actualDecision.references,
          ...mustAsk.actualDecision.references,
        ].any((r) => r.contains('private')),
        isFalse,
      );
      final mismatch = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshotFor('instance-a', 'seat_change'),
        action: OrganismDecisionAction.seatResolution,
        subject: OrganismDecisionSubject.instance('instance-b'),
      );
      expect(mismatch.actualDecision.reasonCode, 'instance_mismatch');

      final binding = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshotFor('instance-a', 'seat_change'),
        action: OrganismDecisionAction.agentConversationBinding,
        subject: OrganismDecisionSubject.agent,
      );
      expect(binding.actualDecision.kind, OrganismDecisionKind.allowGenerate);
      expect(binding.actualDecision.reasonCode, 'agent_binding_allowed');
      expect(binding.actualDecision.references, contains('binding:bind-1'));
      expect(binding.inputEventSources, hasLength(4));
      expect(
        binding.actualDecision.references.any(
          (r) => r.contains('life_snapshot'),
        ),
        isFalse,
      );
      final bindingDenied = await source.replay(
        ownerId: _owner,
        aiProfileId: _profile,
        snapshot: snapshotFor(
          'instance-a',
          'seat_change',
          privatePresent: true,
        ),
        action: OrganismDecisionAction.agentConversationBinding,
        subject: OrganismDecisionSubject.agent,
      );
      expect(bindingDenied.actualDecision.kind, OrganismDecisionKind.refuse);
      expect(bindingDenied.actualDecision.reasonCode, 'agent_binding_denied');
      expect(
        ports.modelRequests + ports.messageDeliveries + ports.billingRequests,
        0,
      );
    });
  });
}

/// 固定注入样本（无副作用；仅作为快照里的由头引用）。
abstract final class _ReasonConst {
  static const OrganismProactiveReason instance = OrganismProactiveReason(
    key: 'interview',
    sourceRef: 'owner_message:msg-1@2',
    progressAt: null,
  );
  static const OrganismProactiveReason interview2 = OrganismProactiveReason(
    key: 'interview-2',
    sourceRef: 'owner_message:msg-2@1',
    progressAt: null,
  );
}

/// 边界到期参考时刻（非 const：`DateTime.utc` 不是 const 构造）。
final DateTime _laterBoundary = DateTime.utc(2026, 12, 26, 11);
