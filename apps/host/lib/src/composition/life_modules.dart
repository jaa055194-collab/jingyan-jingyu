import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/activity_evidence.dart';
import '../ai/context/attention_decision.dart';
import '../ai/context/request_time_snapshot.dart';
import '../ai/context/short_term_p2.dart';
import '../ai/life/life_module.dart';
import '../ai/life/life_persona_sync.dart';
import '../ai/life/life_presence.dart';
import '../ai/life/life_rules.dart';
import '../ai/life/life_scheduler.dart';
import '../ai/life/life_service.dart';
import '../ai/life/owner_model_proactive.dart';
import '../ai/life/owner_model_proactive_module.dart';
import '../ai/life/owner_rule_greeting.dart';
import '../ai/life/owner_rule_greeting_module.dart';
import '../ai/life/proactive_history.dart';
import '../ai/life/proactive_life_context.dart';
import '../ai/organism/commitment_followup_service.dart';
import '../ai/organism/life_fact_events.dart';
import '../ai/organism/organism_commitment_switch.dart';
import '../ai/organism/world_action_projection.dart';
import '../messages/sqlite_message_store.dart';
import '../models/model_runtime.dart';
import '../social/owner_ai_direct_consent.dart';
import '../world/journey.dart';
import '../world/presence.dart';
import '../world/sqlite_presence_service.dart';
import 'composition_inputs.dart';

typedef LifeInputs = ({
  StoragePorts storage,
  Clock clock,
  ModelRuntime? runtime,
  SqliteMessageStore messages,
  SqlitePresenceService presence,
  WorldJourneyService journeys,
  AiLifeActionService? actions,

  /// PR-1 开关原值（`JINGYU_ORGANISM_COMMITMENT_PROJECTION`）：
  /// `off`（缺省 / 缺失 / 非法 / 实例不匹配）| `shadow` | `pilot:<ownerId>:<aiProfileId>`。
  String? organismCommitmentProjection,

  /// PR-2B 生活域开关原值（`JINGYU_ORGANISM_LIFE_PROJECTION`）：与约定域独立。
  String? organismLifeProjection,

  /// PR-2B 短期 P2 投影接线槽位（模型/回复链路先于本模块构造）。
  ShortTermP2Slot? shortTermP2,

  /// PR-2C-3：世界动作证据端口（当前权威活动状态/阶段/时间窗）与世界动作账本
  /// 投影。由组合根注入；null 时「当前动作」省略，房间/在场者/生活事实不受影响。
  ActivityEvidencePort? activityEvidence,
  WorldActionProjection? worldActions,

  /// PR-2C-3：只读注意力决定账本，供调度器消费 continue/defer/abandon/unknown
  /// 选择（含依据引用与版本）；null 时调度器不读取、行为不变。
  AttentionDecisionJournal? attentionDecisions,
});

typedef LifeComposition = ({
  OwnerRuleGreetingModule ownerRuleGreetingModule,
  OwnerModelProactiveModule ownerModelProactiveModule,
  LifeModule lifeModule,
});

LifeComposition composeLife(LifeInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final runtime = inputs.runtime;
  final lifeScheduler = runtime == null
      ? null
      : LifeScheduler(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: runtime.chat,
          attentionDecisions: inputs.attentionDecisions,
        );
  final lifePresence = LifePresenceBridge(
    database: storage.database,
    presence: inputs.presence,
    clock: clock,
    journeys: inputs.journeys,
    actions: inputs.actions,
  );
  // PR-2B 生活域：独立开关 + 同事务事实登记 + 与约定域相同的 I6 授权探针。
  final lifeSwitch = OrganismCommitmentSwitch.parse(inputs.organismLifeProjection);
  final lifeFacts = LifeFactEventRecorder(
    database: storage.database,
    clock: clock,
    config: lifeSwitch,
    grantActiveInTx:
        (tx, {required String ownerId, required String aiProfileId}) async =>
            await OwnerAiDirectConsent.resolveForAiInTx(
              tx,
              ownerAccountId: ownerId,
              aiProfileId: aiProfileId,
            ) !=
            null,
  );
  final lifeService = LifeService(
    database: storage.database,
    clock: clock,
    ruleSelector: defaultLifeRuleSelector(random: Random.secure()),
    gapThreshold: const Duration(minutes: 5),
    scheduler: lifeScheduler,
    presenceBridge: lifePresence,
    factRecorder: lifeFacts,
  );
  final lifePersonaSync = LifePersonaSync(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    config: lifeSwitch,
    events: lifeFacts.events,
  )
    ..attachActivityEvidence(inputs.activityEvidence)
    ..attachWorldActionProjection(inputs.worldActions);
  // 短期 P2 读取端口接线：结构化提示与 raw-JSON 回退共用同一投影。
  inputs.shortTermP2?.reader = lifePersonaSync.projectedShortTerm;
  final proactiveHistory = ProactiveHistoryStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  // PR-1 约定追问投影：同一实例同时给主动消息上下文（选候选）与投递事务
  // （复验 + 唯一占位）。授权探针复用社交域的直连同意解析，撤权立即退出候选。
  final organismFollowups = OrganismCommitmentFollowups(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    config: OrganismCommitmentSwitch.parse(inputs.organismCommitmentProjection),
    grantActiveInTx:
        (tx, {required String ownerId, required String aiProfileId}) async =>
            await OwnerAiDirectConsent.resolveForAiInTx(
              tx,
              ownerAccountId: ownerId,
              aiProfileId: aiProfileId,
            ) !=
            null,
  );
  final proactiveLife = lifeScheduler == null
      ? null
      : LifeProactiveContext(
          scheduler: lifeScheduler,
          organism: organismFollowups,
        );
  return (
    ownerRuleGreetingModule: OwnerRuleGreetingModule(
      OwnerRuleGreeting(
        database: storage.database,
        messages: inputs.messages,
        clock: clock,
        proactiveHistory: proactiveHistory,
      ),
    ),
    ownerModelProactiveModule: OwnerModelProactiveModule(
      runtime == null
          ? OwnerModelProactive.withoutModel(
              database: storage.database,
              messages: inputs.messages,
              clock: clock,
              lifeContext: proactiveLife,
              organismFollowups: organismFollowups,
              history: proactiveHistory,
            )
          : OwnerModelProactive(
              database: storage.database,
              messages: inputs.messages,
              clock: clock,
              chat: runtime.chat,
              lifeContext: proactiveLife,
              organismFollowups: organismFollowups,
              history: proactiveHistory,
              requestTimeClock: RequestTimeClock(clock: clock),
              cipher: storage.cipher,
            ),
    ),
    lifeModule: LifeModule(
      database: storage.database,
      clock: clock,
      service: lifeService,
      personaSync: lifePersonaSync,
      scheduler: lifeScheduler,
      presenceBridge: lifePresence,
    ),
  );
}
