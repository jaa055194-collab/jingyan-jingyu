import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../../world_snapshot_port.dart';
import '../../creative/creative_time.dart';
import '../../models/model_gateway.dart';
import '../../models/openai_chat_adapter.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../context/attention_decision.dart';
import '../world/world_context.dart';
import 'life_engine.dart';
import 'life_plan.dart';
import 'life_rules.dart';

/// R3/W4：把某天日程项的本地分钟窗口换算成 UTC 绝对时刻（晚入相位/动作窗口
/// 依据）。只使用注入时刻与固定 UTC 偏移，不读取宿主本地时区。
({DateTime start, DateTime end}) activityWindowForItem({
  required LifePlanItem item,
  required DateTime now,
  required Duration utcOffset,
}) {
  final wall = now.toUtc().add(utcOffset);
  final midnight = DateTime.utc(wall.year, wall.month, wall.day);
  final start = midnight.add(Duration(minutes: item.start)).subtract(utcOffset);
  final end = midnight.add(Duration(minutes: item.end)).subtract(utcOffset);
  return (start: start, end: end);
}

/// Daily plan plus today's follow-ups, as consumed by the read routes.
final class LifePlanSnapshot {
  const LifePlanSnapshot({
    required this.day,
    required this.plan,
    required this.followups,
  });

  final String day;
  final LifePlan? plan;
  final List<LifeFollowup> followups;

  Map<String, Object?> toJson() => plan == null
      ? <String, Object?>{
          'day': day,
          'generatedAt': null,
          'items': const <Object?>[],
          'smallThings': const <Object?>[],
          'hobbies': const <Object?>[],
          'followups': [for (final item in followups) item.toJson()],
        }
      : plan!.toJson(followups: [for (final item in followups) item.toJson()]);
}

/// Trusted life-model port. Production passes `ModelRuntime.chat`; tests pass a
/// deterministic fake with no credentials or outbound networking.
typedef LifeChatPort =
    Future<Result<ChatCompletion>> Function({
      required String ownerId,
      required AiId ai,
      required List<ChatTurn> turns,
      required String requestId,
      required BudgetLayer layer,
      required TrustedChatContext context,
      int? maxTokens,
      String? expectedProviderId,
      String? expectedModel,
    });

/// Persona-card `v2.life` projection. Missing v2 (old card) yields empty values
/// and the pure rule plan still works.
final class LifePersonaConfig {
  const LifePersonaConfig({
    this.routine = '',
    this.smallThings = const <String>[],
    this.hobbies = const <({String name, String unit})>[],
    this.places = const <String>[],
    this.voiceSamples = const <String>[],
  });

  final String routine;
  final List<String> smallThings;
  final List<({String name, String unit})> hobbies;
  final List<String> places;
  final List<String> voiceSamples;
}

/// Daily life planning, on-demand detail and small-thing/hobby persistence.
///
/// The timer-owned rule heartbeat stays synchronous and model-free: this service
/// only runs when a plan for today is missing after her wake time, or when a
/// client explicitly asks for an activity detail. A model failure, budget
/// exhaustion or invalid output falls back to a pure rule plan and never
/// fabricates missing history.
final class LifeScheduler {
  LifeScheduler({
    required this.database,
    required this.cipher,
    required this.clock,
    required this.chat,
    this.timeZone = const UserTimeZone(Duration(hours: 8)),
    this.morningMinute = 8 * 60,
    this.remainingThresholdMinute = 12 * 60,
    this.maxPlanTokens = 1500,
    this.maxDetailTokens = 220,
    this.attentionDecisions,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final LifeChatPort chat;
  final UserTimeZone timeZone;
  final int morningMinute;
  final int remainingThresholdMinute;
  final int maxPlanTokens;
  final int maxDetailTokens;

  /// PR-2C-3：只读注意力决定账本。调度侧只能消费「允许保持既有活动」/
  /// 「不得重启」结论；本类没有任何根据决定启动或恢复活动的路径。
  final AttentionDecisionJournal? attentionDecisions;
  final Random _random = Random.secure();

  /// 读取一次已记录的注意力决定（不执行动作）。无有效归属/接线时返回 null。
  Future<AttentionDecision?> attentionDecisionFor(
    String owner,
    AiId ai,
    String triggerId,
  ) async {
    final journal = attentionDecisions;
    if (journal == null || !await _owned(owner, ai)) return null;
    return journal.find(ownerId: owner, aiProfileId: ai.value, triggerId: triggerId);
  }

  /// 调度消费口径：原样保留记录的 continue/defer/abandon/unknown、进度与依据
  /// 引用；只有 `continue` 且观察到真实进度才 `canContinueExisting`。任何结果
  /// 都不得触发启动或重启活动（本类没有此类路径）。
  Future<AttentionSchedulingResult?> attentionSchedulingForActivity(
    String owner,
    AiId ai,
    String actionId,
  ) async {
    final journal = attentionDecisions;
    if (journal == null || !await _owned(owner, ai)) return null;
    final decision = await journal.latestForActivity(
      ownerId: owner,
      aiProfileId: ai.value,
      actionId: actionId,
    );
    return decision == null ? null : AttentionSchedulingResult(decision);
  }

  WorldSnapshotPort? _worldSnapshots;

  /// 挂载世界快照端口（中立层 `WorldSnapshotPort`）。由 `LifeModule` 从
  /// HostServices 解析后注入；ai 侧只 import 中立端口，不产生 ai→world 新边。
  /// null（未挂载/宿主无 world 模块）时规划与细节退化为无世界接地的旧行为，
  /// 且不编造世界事实。
  void attachWorldSnapshotPort(WorldSnapshotPort? port) =>
      _worldSnapshots = port;

  /// 当前挂载的世界快照端口（主动性上下文经此复用，避免重复接线）。
  WorldSnapshotPort? get worldSnapshots => _worldSnapshots;

  /// 取一次该 AI 的世界快照并压成有界提示段（`buildWorldContext`，≤1024 字符，
  /// 自带措辞纪律）。缺端口、身份无法解析或快照失败一律返回 null——**不编造**。
  /// [intent] 为计划/意向（activity/roomId），在快照里标注为 intent 而非事实。
  /// 公开给主动性上下文（`LifeProactiveContext`）复用，避免重复接线。
  Future<String?> worldContextFor(
    String owner,
    AiId ai, {
    Map<String, Object?>? intent,
  }) async {
    final port = _worldSnapshots;
    if (port == null) return null;
    try {
      final rows = await database.query(
        'SELECT account_id FROM ai_profile WHERE id=?',
        [ai.value],
      );
      if (rows.length != 1) return null;
      final account = rows.single['account_id'] as String?;
      if (account == null || account.isEmpty) return null;
      final snapshot = await port.snapshotFor(
        ownerId: owner,
        selfResidentId: account,
        activity: intent?['activity'] as String?,
        intent: intent,
      );
      if (snapshot.isErr) return null;
      return buildWorldContext(snapshot.value);
    } catch (_) {
      return null;
    }
  }

  /// Creates today's plan exactly once when called after her wake time.
  ///
  /// Returns null before the wake time or when persistence failed; callers then
  /// use the existing pure rule selector. Existing plans (including rule
  /// fallbacks) are returned as-is and never overwrite user-visible history.
  Future<LifePlan?> ensurePlanForTick(String owner, AiId ai) async {
    final now = clock.now().toUtc();
    final wall = timeZone.toLocalWall(now);
    final day = dayKey(wall);
    final existing = await _readPlan(owner, ai, day);
    if (existing != null) return existing;
    final minute = wall.hour * 60 + wall.minute;
    if (minute < morningMinute) return null;
    try {
      return await _generateAndStore(owner, ai, now);
    } catch (_) {
      // Never take the heartbeat down; the caller falls back to the rule engine.
      return null;
    }
  }

  /// Read-only snapshot for the client; never generates a plan.
  Future<Result<LifePlanSnapshot>> snapshot(String owner, AiId ai) async {
    try {
      if (!await _owned(owner, ai)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      final day = dayKey(timeZone.toLocalWall(now));
      final plan = await _readPlan(owner, ai, day);
      final followups = plan == null
          ? const <LifeFollowup>[]
          : await _followups(owner, ai, day: day);
      return Ok(LifePlanSnapshot(day: day, plan: plan, followups: followups));
    } catch (_) {
      return err(FailureCode.internal, 'Life plan unavailable');
    }
  }

  /// Returns the permanently stored detail for [activityId], generating exactly
  /// one model completion on first access.
  Future<Result<String>> detail(
    String owner,
    AiId ai,
    String activityId,
  ) async {
    if (activityId.isEmpty || activityId.length > 128) {
      return err(FailureCode.invalidArgument, 'Invalid activity id');
    }
    try {
      if (!await _owned(owner, ai)) {
        return err(FailureCode.notFound, 'AI not found');
      }
      final now = clock.now().toUtc();
      final day = dayKey(timeZone.toLocalWall(now));
      final plan = await _readPlan(owner, ai, day);
      final item = plan?.itemById(activityId);
      if (item == null) return err(FailureCode.notFound, 'Activity not found');
      final stored = await _readDetail(owner, ai, activityId);
      if (stored != null) return Ok(stored);
      final persona = await _personaConfig(owner, ai);
      final worldContext = await worldContextFor(
        owner,
        ai,
        intent: <String, Object?>{'activity': item.activity.name},
      );
      final result = await chat(
        ownerId: owner,
        ai: ai,
        turns: <ChatTurn>[
          ChatTurn(
            role: 'system',
            content: _detailPrompt(
              item,
              persona,
              timeZone.toLocalWall(now),
              worldContext: worldContext,
            ),
          ),
        ],
        requestId: 'ld_${owner}_${ai.value}_$activityId',
        layer: BudgetLayer.b0Life,
        context: TrustedChatContext(
          initiator: AccountId.parse(owner),
          conversationKind: ChatConversationKind.private,
        ),
        maxTokens: maxDetailTokens,
      );
      if (result.isErr) return Err(result.failureOrNull!);
      // 只有明确的完整终止才能保存为生活细节；截断/过滤/未知终止不落库。
      if (completionVerdict(result.value.finishReason) !=
          CompletionVerdict.publishable) {
        return err(FailureCode.modelUnavailable, 'Provider chat unavailable');
      }
      var text = result.value.text.trim();
      if (text.isEmpty) {
        return err(FailureCode.modelUnavailable, 'Provider chat unavailable');
      }
      if (text.length > 300) text = text.substring(0, 300);
      final saved = await _saveDetail(owner, ai, activityId, text, now);
      return Ok(saved);
    } on FormatException {
      return err(FailureCode.internal, 'Life detail unavailable');
    }
  }

  /// Adds an owner-related follow-up for the proactive message to pick up.
  Future<Result<LifeFollowup>> addFollowup({
    required String owner,
    required AiId ai,
    required String what,
    required DateTime dueAt,
  }) async {
    final trimmed = what.trim();
    if (trimmed.isEmpty || trimmed.length > 500) {
      return err(FailureCode.invalidArgument, 'Invalid follow-up');
    }
    if (!await _owned(owner, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final now = clock.now().toUtc();
    final id =
        'lf_${List.generate(16, (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    await database.execute(
      '''INSERT INTO life_followups
(id,owner_id,ai_profile_id,encrypted_what,due_at,asked_at,created_at)
VALUES(?,?,?,?,?,NULL,?)''',
      [
        id,
        owner,
        ai.value,
        cipher.encrypt(trimmed, aad: 'life-followup:$owner:${ai.value}:$id'),
        dueAt.toUtc().toIso8601String(),
        now.toIso8601String(),
      ],
    );
    return Ok(
      LifeFollowup(id: id, what: trimmed, dueAt: dueAt.toUtc(), createdAt: now),
    );
  }

  /// Follow-ups that are due (or all pending when [dueOnly] is false).
  Future<List<LifeFollowup>> followups(
    String owner,
    AiId ai, {
    bool dueOnly = true,
  }) async => _followups(owner, ai, day: null, dueOnly: dueOnly);

  /// Marks a follow-up as asked; used by the proactive sender after delivery.
  Future<void> markFollowupAsked(String owner, AiId ai, String id) async {
    await database.execute(
      'UPDATE life_followups SET asked_at=? WHERE id=? AND owner_id=? AND ai_profile_id=?',
      [clock.now().toUtc().toIso8601String(), id, owner, ai.value],
    );
  }

  /// R3/W4：当前时刻命中的日程项（无计划/无命中返回 null），供心跳向动作服务
  /// 传递稳定窗口与晚入相位依据。
  LifePlanItem? currentPlanItem(LifePlan? plan) {
    if (plan == null) return null;
    final wall = timeZone.toLocalWall(clock.now().toUtc());
    return plan.itemAt(wall.hour * 60 + wall.minute);
  }

  /// R3/W4：日程项本地窗口 → UTC 绝对时刻。
  ({DateTime start, DateTime end}) windowForItem(LifePlanItem item) =>
      activityWindowForItem(
        item: item,
        now: clock.now().toUtc(),
        utcOffset: timeZone.offset,
      );

  /// Plan-driven selector for the synchronous 60s heartbeat. It never calls a
  /// model: it only reads the already-decoded plan item for the current minute.
  LifeRuleSelector selectorFor(
    LifePlan? plan, {
    required LifeRuleSelector fallback,
  }) {
    return (AiId ai, DateTime now, LifeState? previous) {
      final base = fallback(ai, now, previous);
      if (plan == null) return base;
      final wall = timeZone.toLocalWall(now);
      final item = plan.itemAt(wall.hour * 60 + wall.minute);
      if (item == null) return base;
      return LifeState(
        activity: item.activity,
        location: item.place,
        energy: base.energy,
        mood: base.mood,
        presence: _presenceFor(item.activity),
        focus: _focusFor(item.activity, base.focus),
      );
    };
  }

  Future<LifePlan> _generateAndStore(
    String owner,
    AiId ai,
    DateTime now,
  ) async {
    final wall = timeZone.toLocalWall(now);
    final day = dayKey(wall);
    final minute = wall.hour * 60 + wall.minute;
    final fromMinute = minute < morningMinute ? morningMinute : minute;
    final remaining = minute >= remainingThresholdMinute;
    final persona = await _personaConfig(owner, ai);
    final modelItems = await _modelPlan(
      owner: owner,
      ai: ai,
      wall: wall,
      day: day,
      fromMinute: remaining ? minute : morningMinute,
      persona: persona,
      remaining: remaining,
    );
    final items = modelItems == null || modelItems.isEmpty
        ? _rulePlan(day, fromMinute)
        : _trimPast(modelItems, minute, day);
    final generatedBy = modelItems == null || modelItems.isEmpty
        ? 'rule'
        : 'model';
    final smallThings = _pickSmallThings(owner, ai, day, persona.smallThings);

    return database.transaction((tx) async {
      final existing = await _readPlanInTx(tx, owner, ai, day);
      if (existing != null) return existing;
      final hobbies = await _advanceHobbies(
        tx,
        owner,
        ai,
        day,
        persona.hobbies,
        now,
      );
      final plan = LifePlan(
        day: day,
        generatedAt: now,
        revision: 1,
        generatedBy: generatedBy,
        items: items,
        smallThings: smallThings,
        hobbies: hobbies,
      );
      await tx.execute(
        '''INSERT INTO scheduler_state
(owner_id,ai_profile_id,day,plan_json,generated_at,revision)
VALUES(?,?,?,?,?,?)''',
        [
          owner,
          ai.value,
          day,
          cipher.encrypt(
            jsonEncode(plan.toStorageJson()),
            aad: 'life-plan:$owner:${ai.value}:$day',
          ),
          now.toIso8601String(),
          1,
        ],
      );
      for (var index = 0; index < smallThings.length; index++) {
        final text = smallThings[index];
        final id = _smallThingId(owner, ai, day, index, text);
        await tx.execute(
          '''INSERT OR IGNORE INTO life_small_things
(id,owner_id,ai_profile_id,day,encrypted_text,created_at)
VALUES(?,?,?,?,?,?)''',
          [
            id,
            owner,
            ai.value,
            day,
            cipher.encrypt(text, aad: 'life-small:$owner:${ai.value}:$day:$id'),
            now.toIso8601String(),
          ],
        );
      }
      return plan;
    });
  }

  Future<List<LifePlanItem>?> _modelPlan({
    required String owner,
    required AiId ai,
    required DateTime wall,
    required String day,
    required int fromMinute,
    required LifePersonaConfig persona,
    required bool remaining,
  }) async {
    final worldContext = await worldContextFor(owner, ai);
    final completion = await chat(
      ownerId: owner,
      ai: ai,
      turns: <ChatTurn>[
        ChatTurn(
          role: 'system',
          content: _planPrompt(
            wall,
            fromMinute,
            persona,
            remaining,
            worldContext: worldContext,
          ),
        ),
      ],
      requestId: 'lp_${owner}_${ai.value}_$day',
      layer: BudgetLayer.b0Life,
      context: TrustedChatContext(
        initiator: AccountId.parse(owner),
        conversationKind: ChatConversationKind.private,
      ),
      maxTokens: maxPlanTokens,
    );
    if (completion.isErr) return null;
    // 截断/过滤/未知终止的规划不是完整输出，不能成为当天生活计划。
    if (completionVerdict(completion.value.finishReason) !=
        CompletionVerdict.publishable) {
      return null;
    }
    final decoded = lifeDecodeModelJson(completion.value.text);
    if (decoded == null) return null;
    final items = lifeParsePlanItems(
      decoded['items'],
      day: day,
      fromMinute: fromMinute,
    );
    return items;
  }

  String _planPrompt(
    DateTime wall,
    int fromMinute,
    LifePersonaConfig persona,
    bool remaining, {
    String? worldContext,
  }) {
    final activities = LifeActivity.values.map((value) => value.name).join('、');
    final places = LifeLocation.values.map((value) => value.name).join('、');
    final buffer = StringBuffer()
      ..writeln('你是她的生活规划器。只输出 JSON，不要解释。')
      ..writeln(
        '现在是 ${wall.year}-${wall.month.toString().padLeft(2, '0')}-${wall.day.toString().padLeft(2, '0')} '
        '${lifeMinuteLabel(fromMinute)}（她所在地的本地时间）。',
      )
      ..writeln('请安排她从 ${lifeMinuteLabel(fromMinute)} 到 24:00 的几个时段。');
    if (remaining) {
      buffer.writeln('已经过了大半天：只安排现在之后的剩余时间，不要写过去发生的时段，也不要补写更早的活动。');
    }
    buffer
      ..writeln('活动 activity 只能从这份清单选英文名：$activities。')
      ..writeln('地点 place 只能从这份清单选英文名：$places。')
      ..writeln('每个时段 start<end，都是 HH:mm，且不早于 ${lifeMinuteLabel(fromMinute)}。')
      ..writeln('备注 note 是一句不超过 60 字的具体小事，不要编造与主人有关的记忆。')
      ..writeln(
        '输出格式：{"items":[{"start":"09:00","end":"10:15","activity":"reading","place":"home","note":"读一本旧小说"}]}',
      );
    if (persona.routine.trim().isNotEmpty) {
      buffer.writeln('她的作息：${persona.routine.trim()}');
    }
    if (persona.places.isNotEmpty) {
      buffer.writeln('她常去：${persona.places.join('、')}');
    }
    if (worldContext != null) {
      // 世界快照（事实/派生/意向/未知四级，自带措辞纪律）作为接地参考；
      // 房间/家具/在场者只能引用快照列出的内容，未知项不得补全。
      buffer
        ..writeln()
        ..writeln(worldContext);
    }
    return buffer.toString();
  }

  String _detailPrompt(
    LifePlanItem item,
    LifePersonaConfig persona,
    DateTime wall, {
    String? worldContext,
  }) {
    final buffer = StringBuffer()
      ..writeln('你在补充她此刻的生活细节。只写一两句中文，不要解释，不要出现“作为AI”。')
      ..writeln(
        '此刻是 ${lifeMinuteLabel(wall.hour * 60 + wall.minute)}，她在${lifeActivityLabels[item.activity]}，地点是${lifeLocationLabels[item.place]}。',
      );
    if (item.note.isNotEmpty) buffer.writeln('日程备注：${item.note}');
    if (persona.voiceSamples.isNotEmpty) {
      buffer.writeln('她说话的样子参考：${persona.voiceSamples.take(3).join(' / ')}');
    }
    if (worldContext != null) {
      buffer
        ..writeln()
        ..writeln(worldContext);
    }
    // 禁止编造：只引用世界快照列出的事实；未知细节（书名/菜名/窗外景物/没看见
    // 的物品或人）不要想象补全，可以写得笼统。无快照看板时同样不许编造。
    buffer.writeln('只写一两句。只使用上面世界快照（若有）列出的房间、家具与人物；'
        '快照没有的具体细节（书名、菜名、窗外景物、没看见的物品或人）不要编造，'
        '可以写得笼统一些。');
    return buffer.toString();
  }

  /// Deterministic pure-rule plan using only values from the existing
  /// `life_rules` enum library. Used on model failure/budget exhaustion.
  List<LifePlanItem> _rulePlan(String day, int fromMinute) {
    const slots =
        <
          ({
            int start,
            int end,
            LifeActivity activity,
            LifeLocation place,
            String note,
          })
        >[
          (
            start: 7 * 60,
            end: 8 * 60,
            activity: LifeActivity.waking,
            place: LifeLocation.home,
            note: '醒来，慢慢收拾',
          ),
          (
            start: 8 * 60,
            end: 9 * 60,
            activity: LifeActivity.washing,
            place: LifeLocation.home,
            note: '洗漱，准备早饭',
          ),
          (
            start: 9 * 60,
            end: 10 * 60,
            activity: LifeActivity.cooking,
            place: LifeLocation.home,
            note: '做一顿简单的早饭',
          ),
          (
            start: 10 * 60,
            end: 12 * 60,
            activity: LifeActivity.reading,
            place: LifeLocation.home,
            note: '翻几页手边的书',
          ),
          (
            start: 12 * 60,
            end: 13 * 60,
            activity: LifeActivity.eating,
            place: LifeLocation.home,
            note: '吃午饭',
          ),
          (
            start: 13 * 60,
            end: 14 * 60,
            activity: LifeActivity.daydreaming,
            place: LifeLocation.home,
            note: '在窗边发一会儿呆',
          ),
          (
            start: 14 * 60,
            end: 17 * 60,
            activity: LifeActivity.reading,
            place: LifeLocation.home,
            note: '安静地看点东西',
          ),
          (
            start: 17 * 60,
            end: 18 * 60,
            activity: LifeActivity.listeningToMusic,
            place: LifeLocation.home,
            note: '听一会儿歌',
          ),
          (
            start: 18 * 60,
            end: 19 * 60,
            activity: LifeActivity.cooking,
            place: LifeLocation.home,
            note: '准备晚饭',
          ),
          (
            start: 19 * 60,
            end: 22 * 60,
            activity: LifeActivity.writing,
            place: LifeLocation.home,
            note: '写下今天想记的东西',
          ),
          (
            start: 22 * 60,
            end: 23 * 60,
            activity: LifeActivity.bathing,
            place: LifeLocation.home,
            note: '洗漱，准备休息',
          ),
          (
            start: 23 * 60,
            end: 24 * 60,
            activity: LifeActivity.writingDiary,
            place: LifeLocation.home,
            note: '写完日记再睡',
          ),
        ];
    final result = <LifePlanItem>[];
    var index = 0;
    for (final slot in slots) {
      if (slot.end <= fromMinute) continue;
      final start = slot.start < fromMinute ? fromMinute : slot.start;
      result.add(
        LifePlanItem(
          id: lifeActivityId(day, index++, slot.activity),
          start: start,
          end: slot.end,
          activity: slot.activity,
          place: slot.place,
          note: slot.note,
        ),
      );
    }
    if (result.isEmpty) {
      result.add(
        LifePlanItem(
          id: lifeActivityId(day, 0, LifeActivity.reading),
          start: fromMinute.clamp(0, 1439),
          end: 1440,
          activity: LifeActivity.reading,
          place: LifeLocation.home,
          note: '安静地待到这一天结束',
        ),
      );
    }
    return result;
  }

  List<LifePlanItem> _trimPast(
    List<LifePlanItem> items,
    int minute,
    String day,
  ) {
    final result = <LifePlanItem>[];
    var index = 0;
    for (final item in items) {
      if (item.end <= minute) continue;
      final start = item.start < minute ? minute : item.start;
      result.add(
        LifePlanItem(
          id: lifeActivityId(day, index++, item.activity),
          start: start,
          end: item.end,
          activity: item.activity,
          place: item.place,
          note: item.note,
        ),
      );
    }
    return result;
  }

  List<String> _pickSmallThings(
    String owner,
    AiId ai,
    String day,
    List<String> pool,
  ) {
    if (pool.isEmpty) return const [];
    final random = Random(_seed('$owner|${ai.value}|$day'));
    final count = random.nextInt(3); // 0..2
    if (count == 0) return const [];
    final copy = List<String>.of(pool)..shuffle(random);
    return copy.take(min(count, pool.length)).toList();
  }

  Future<List<LifePlanHobby>> _advanceHobbies(
    Tx tx,
    String owner,
    AiId ai,
    String day,
    List<({String name, String unit})> hobbies,
    DateTime now,
  ) async {
    final result = <LifePlanHobby>[];
    final random = Random(_seed('hobby|$owner|${ai.value}|$day'));
    for (final hobby in hobbies) {
      final rows = await tx.query(
        'SELECT progress FROM life_hobbies WHERE owner_id=? AND ai_profile_id=? AND name=?',
        [owner, ai.value, hobby.name],
      );
      final current = rows.isEmpty ? 0 : rows.single['progress'] as int;
      final todayProgress = random.nextInt(3); // 0..2 per planned day
      final progress = current + todayProgress;
      await tx.execute(
        '''INSERT INTO life_hobbies
(owner_id,ai_profile_id,name,unit,progress,updated_at) VALUES(?,?,?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id,name) DO UPDATE SET
unit=excluded.unit,progress=excluded.progress,updated_at=excluded.updated_at''',
        [
          owner,
          ai.value,
          hobby.name,
          hobby.unit,
          progress,
          now.toIso8601String(),
        ],
      );
      result.add(
        LifePlanHobby(
          name: hobby.name,
          unit: hobby.unit,
          progress: progress,
          todayProgress: todayProgress,
        ),
      );
    }
    return result;
  }

  Future<bool> _owned(String owner, AiId ai) async =>
      (await database.query(
        '''SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
        [owner, ai.value],
      )).length ==
      1;

  Future<LifePlan?> _readPlan(String owner, AiId ai, String day) async {
    final rows = await database.query(
      'SELECT plan_json FROM scheduler_state WHERE owner_id=? AND ai_profile_id=? AND day=?',
      [owner, ai.value, day],
    );
    if (rows.isEmpty) return null;
    return _openPlan(owner, ai, day, rows.single['plan_json']);
  }

  Future<LifePlan?> _readPlanInTx(
    Tx tx,
    String owner,
    AiId ai,
    String day,
  ) async {
    final rows = await tx.query(
      'SELECT plan_json FROM scheduler_state WHERE owner_id=? AND ai_profile_id=? AND day=?',
      [owner, ai.value, day],
    );
    if (rows.isEmpty) return null;
    return _openPlan(owner, ai, day, rows.single['plan_json']);
  }

  LifePlan? _openPlan(String owner, AiId ai, String day, Object? sealed) {
    if (sealed is! String) return null;
    final opened = cipher.decrypt(
      sealed,
      aad: 'life-plan:$owner:${ai.value}:$day',
    );
    if (opened.isErr) return null;
    try {
      return LifePlan.fromStorageJson(jsonDecode(opened.value));
    } catch (_) {
      return null;
    }
  }

  Future<String?> _readDetail(String owner, AiId ai, String activityId) async {
    final rows = await database.query(
      '''SELECT encrypted_detail FROM life_activity_details
WHERE activity_id=? AND owner_id=? AND ai_profile_id=?''',
      [activityId, owner, ai.value],
    );
    if (rows.isEmpty) return null;
    final sealed = rows.single['encrypted_detail'];
    if (sealed is! String) return null;
    final opened = cipher.decrypt(
      sealed,
      aad: 'life-detail:$owner:${ai.value}:$activityId',
    );
    return opened.isErr ? null : opened.value;
  }

  Future<String> _saveDetail(
    String owner,
    AiId ai,
    String activityId,
    String text,
    DateTime now,
  ) async {
    final sealed = cipher.encrypt(
      text,
      aad: 'life-detail:$owner:${ai.value}:$activityId',
    );
    await database.execute(
      '''INSERT OR IGNORE INTO life_activity_details
(activity_id,owner_id,ai_profile_id,encrypted_detail,at) VALUES(?,?,?,?,?)''',
      [activityId, owner, ai.value, sealed, now.toIso8601String()],
    );
    return await _readDetail(owner, ai, activityId) ?? text;
  }

  Future<List<LifeFollowup>> _followups(
    String owner,
    AiId ai, {
    required String? day,
    bool dueOnly = true,
  }) async {
    final now = clock.now().toUtc();
    final rows = await database.query(
      '''SELECT * FROM life_followups
WHERE owner_id=? AND ai_profile_id=? ORDER BY due_at,id''',
      [owner, ai.value],
    );
    final result = <LifeFollowup>[];
    for (final row in rows) {
      final sealed = row['encrypted_what'];
      if (sealed is! String) continue;
      final opened = cipher.decrypt(
        sealed,
        aad: 'life-followup:$owner:${ai.value}:${row['id']}',
      );
      if (opened.isErr) continue;
      final dueAt = DateTime.tryParse(row['due_at'] as String? ?? '');
      final createdAt = DateTime.tryParse(row['created_at'] as String? ?? '');
      if (dueAt == null || createdAt == null) continue;
      final askedRaw = row['asked_at'];
      final askedAt = askedRaw is String ? DateTime.tryParse(askedRaw) : null;
      if (dueOnly && askedAt != null) continue;
      if (dueOnly &&
          day != null &&
          dayKey(timeZone.toLocalWall(dueAt)) != day) {
        continue;
      }
      result.add(
        LifeFollowup(
          id: row['id'] as String,
          what: opened.value,
          dueAt: dueAt.toUtc(),
          createdAt: createdAt.toUtc(),
          askedAt: askedAt?.toUtc(),
        ),
      );
    }
    // Due-only reads are for display; overdue items remain visible until asked.
    if (dueOnly) {
      result.removeWhere(
        (item) => item.dueAt.isAfter(now.add(const Duration(days: 1))),
      );
    }
    return result;
  }

  Future<LifePersonaConfig> _personaConfig(String owner, AiId ai) async {
    final rows = await database.query(
      'SELECT version,encrypted_card FROM persona_cards WHERE owner_id=? AND ai_profile_id=?',
      [owner, ai.value],
    );
    if (rows.isEmpty) return const LifePersonaConfig();
    final row = rows.single;
    final version = row['version'];
    final sealed = row['encrypted_card'];
    if (version is! int || sealed is! String) return const LifePersonaConfig();
    final opened = cipher.decrypt(
      sealed,
      aad: jsonEncode([owner, ai.value, version, 'card']),
    );
    if (opened.isErr) return const LifePersonaConfig();
    try {
      final decoded = jsonDecode(opened.value);
      if (decoded is! Map<String, dynamic>) return const LifePersonaConfig();
      final v2 = decoded['v2'];
      if (v2 is! Map<String, dynamic>) return const LifePersonaConfig();
      final life = v2['life'];
      if (life is! Map<String, dynamic>) return const LifePersonaConfig();
      final routine = life['routine'] is String
          ? life['routine'] as String
          : '';
      final smallThings = <String>[
        for (final value in (life['small_things'] as List? ?? const []))
          if (value is String && value.trim().isNotEmpty) value.trim(),
      ];
      final hobbies = <({String name, String unit})>[];
      for (final entry in (life['hobbies'] as List? ?? const [])) {
        if (entry is! Map) continue;
        final name = entry['name'];
        final unit = entry['unit'];
        if (name is String &&
            unit is String &&
            name.trim().isNotEmpty &&
            unit.trim().isNotEmpty) {
          hobbies.add((name: name.trim(), unit: unit.trim()));
        }
      }
      final places = <String>[
        for (final value in (life['places'] as List? ?? const []))
          if (value is String && value.trim().isNotEmpty) value.trim(),
      ];
      final voice = <String>[];
      final voiceRaw = v2['voice'];
      if (voiceRaw is Map<String, dynamic>) {
        for (final sample in (voiceRaw['samples'] as List? ?? const [])) {
          if (sample is Map && sample['ai'] is String) {
            voice.add(sample['ai'] as String);
          }
        }
        if (voiceRaw['habits'] is List) {
          for (final habit in voiceRaw['habits'] as List) {
            if (habit is String) voice.add(habit);
          }
        }
      }
      return LifePersonaConfig(
        routine: routine,
        smallThings: smallThings,
        hobbies: hobbies,
        places: places,
        voiceSamples: voice,
      );
    } catch (_) {
      return const LifePersonaConfig();
    }
  }

  int _seed(String value) => sha256
      .convert(utf8.encode(value))
      .bytes
      .fold<int>(0, (a, b) => (a * 31 + b) & 0x7fffffff);

  String _smallThingId(
    String owner,
    AiId ai,
    String day,
    int index,
    String text,
  ) =>
      'st_${sha256.convert(utf8.encode('$owner|${ai.value}|$day|$index|$text')).toString().substring(0, 24)}';

  LifePresence _presenceFor(LifeActivity activity) => switch (activity) {
    LifeActivity.sleeping => LifePresence.away,
    LifeActivity.writing ||
    LifeActivity.reading ||
    LifeActivity.writingDiary ||
    LifeActivity.washing => LifePresence.busy,
    _ => LifePresence.available,
  };

  int _focusFor(LifeActivity activity, int fallback) => switch (activity) {
    LifeActivity.sleeping => 0,
    LifeActivity.waking => 20,
    LifeActivity.washing || LifeActivity.cooking || LifeActivity.eating => 35,
    LifeActivity.daydreaming ||
    LifeActivity.lookingOutside ||
    LifeActivity.listeningToMusic => 55,
    LifeActivity.waitingForYou => 45,
    _ => fallback.clamp(0, 100),
  };
}
