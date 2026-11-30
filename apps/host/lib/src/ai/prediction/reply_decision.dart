import 'package:jingyu_core/jingyu_core.dart';

import '../../models/model_runtime.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../persona/persona_service.dart';
import '../persona/reply_policy.dart';
import '../persona/skipped_messages.dart';
import 'reply_merge.dart';
import 'reply_prediction.dart';

/// 回不回的决定：reply（直接回）或 skip（略过并留记录）。
enum ReplyDisposition { reply, skip }

/// 决策结果。skip 时 [reason] 必填（写进可见的略过记录）；[forced] 表示因
/// `force_after_skips` 连续略过上限而强制回。
final class ReplyDecision {
  const ReplyDecision({
    required this.disposition,
    required this.policy,
    required this.reason,
    this.forced = false,
    this.prediction,
  });

  final ReplyDisposition disposition;
  final ReplyPolicy policy;
  final String reason;
  final bool forced;
  final ReplyPrediction? prediction;

  bool get shouldReply => disposition == ReplyDisposition.reply;
}

/// 纯规则决策（无 IO）。judge 模式下没有条子一律直接回（fail-open）。
final class ReplyDecisionRules {
  const ReplyDecisionRules();

  /// 连续略过达到该数量后，下一条强制回（可被 `force_after_skips` 关闭）。
  static const int forceAfterSkipCount = 3;

  ReplyDecision decide({
    required ReplyPolicy policy,
    required bool forceAfterSkips,
    required int skippedSinceReply,
    ReplyPrediction? prediction,
  }) {
    if (policy == ReplyPolicy.always) {
      return ReplyDecision(
        disposition: ReplyDisposition.reply,
        policy: policy,
        reason: '',
        prediction: prediction,
      );
    }
    // judge: 条子缺失（超时/失败/空/坏 JSON）时 fail-open 直接回。
    if (prediction == null || prediction.shouldReply) {
      return ReplyDecision(
        disposition: ReplyDisposition.reply,
        policy: policy,
        reason: '',
        prediction: prediction,
      );
    }
    if (forceAfterSkips &&
        skippedSinceReply >= ReplyDecisionRules.forceAfterSkipCount) {
      return ReplyDecision(
        disposition: ReplyDisposition.reply,
        policy: policy,
        reason: '',
        forced: true,
        prediction: prediction,
      );
    }
    final whyNot = prediction.whyNot?.trim();
    return ReplyDecision(
      disposition: ReplyDisposition.skip,
      policy: policy,
      reason: whyNot == null || whyNot.isEmpty ? 'judge policy' : whyNot,
      prediction: prediction,
    );
  }
}

/// 观察者使用的回链组合服务：每个 owner/AI 在调用时按当前身份重新构造人格、
/// 回不回配置与略过记录服务（不缓存跨请求身份）。生产接线只需
/// [OwnerReplyDecisionService.forHost] 一次构造：
///
/// ```dart
/// replyDecision: OwnerReplyDecisionService.forHost(
///   database: storage.database,
///   cipher: storage.cipher,
///   clock: clock,
///   runtime: runtime,
/// ),
/// ```
///
/// [runtime] 为 null 时预判恒为“无条子”（fail-open：judge 直回、always 照旧），
/// chatFast 的 JSON/非思考/超时参数由模型插座（W2）负责，本服务只拼提示与严格
/// 解析。所有写入都使用调用方事务，便于与 source/grant 复核同事务完成；本服务
/// 不发送消息、不调用主回复模型。
final class OwnerReplyDecisionService {
  OwnerReplyDecisionService({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required this.predictions,
    this.rules = const ReplyDecisionRules(),
    this.mergeWaiter,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock;

  /// 生产/测试统一入口：runtime 可空；mergeWait 默认开启（v2.1 行为要求）。
  factory OwnerReplyDecisionService.forHost({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    ModelRuntime? runtime,
    bool mergeWait = true,
    ReplyPredictionSource? predictions,
    ReplyDecisionRules rules = const ReplyDecisionRules(),
    Duration quiet = const Duration(milliseconds: 1500),
    Duration maxTotal = const Duration(seconds: 3),
  }) => OwnerReplyDecisionService(
    database: database,
    cipher: cipher,
    clock: clock,
    predictions: predictions ?? ChatFastReplyPrediction(runtime: runtime),
    rules: rules,
    mergeWaiter: mergeWait
        ? ReplyMergeWaiter(clock: clock, quiet: quiet, maxTotal: maxTotal)
        : null,
  );

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;

  /// Null disables prediction entirely (always replies / fail-open).
  final ReplyPredictionSource? predictions;
  final ReplyDecisionRules rules;

  /// 1.5s 静默窗 / 最长 3s 的连发合并；null 表示逐条立即处理。
  final ReplyMergeWaiter? mergeWaiter;

  ({
    PersonaService persona,
    PersonaReplyPolicyService policy,
    SkippedMessagesStore skips,
  })
  _scope(String ownerId) {
    validateId(ownerId, kind: 'owner');
    final persona = SqlitePersonaService.forOwner(
      ownerId: ownerId,
      actorAccountId: ownerId,
      database: _database,
      cipher: _cipher,
      clock: _clock,
    );
    return (
      persona: persona,
      policy: PersonaReplyPolicyService(persona: persona),
      skips: SkippedMessagesStore.forOwner(
        ownerId: ownerId,
        database: _database,
        cipher: _cipher,
        clock: _clock,
      ),
    );
  }

  /// 当前 AI 的人格卡（含 v2；用于提示拼装）。
  Future<Result<PersonaCard>> card({
    required String ownerId,
    required AiId ai,
  }) => _scope(ownerId).persona.current(ai);

  /// 读取回不回配置 + 连续略过数（HTTP GET 复用）。
  Future<Result<ReplyPolicyView>> policyView({
    required String ownerId,
    required AiId ai,
  }) async {
    final scope = _scope(ownerId);
    final view = await scope.policy.read(ai);
    if (view case Err<ReplyPolicyView>(:final failure)) return Err(failure);
    final streak = await scope.skips.currentStreak(ai);
    if (streak case Err<int>(:final failure)) return Err(failure);
    return Ok(view.value.withStreak(streak.value));
  }

  /// 跑一次预判并决策。预判异常/超时→无条子→fail-open 直回。
  Future<Result<ReplyDecision>> evaluate({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async {
    final view = await policyView(ownerId: ownerId, ai: ai);
    if (view case Err<ReplyPolicyView>(:final failure)) return Err(failure);
    ReplyPrediction? prediction;
    final source = predictions;
    if (source != null) {
      try {
        prediction = await source.predict(
          ownerId: ownerId,
          ai: ai,
          conversationId: conversationId,
          requestId: requestId,
          text: text,
          recentLines: recentLines,
        );
      } catch (_) {
        prediction = null;
      }
    }
    return Ok(
      rules.decide(
        policy: view.value.policy,
        forceAfterSkips: view.value.forceAfterSkips,
        skippedSinceReply: view.value.skippedSinceReply,
        prediction: prediction,
      ),
    );
  }

  Future<void> recordSkipInTx(
    Tx tx, {
    required String ownerId,
    required AiId ai,
    required ReplyDecision decision,
    required String conversationId,
    required String senderAccountId,
    required String excerpt,
  }) => _scope(ownerId).skips.recordInTx(
    tx,
    ai: ai,
    conversationId: conversationId,
    senderAccountId: senderAccountId,
    policy: decision.policy,
    reason: decision.reason,
    excerpt: excerpt,
  );

  Future<void> recordReplyInTx(
    Tx tx, {
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String senderAccountId,
  }) => _scope(ownerId).skips.noteReplyInTx(
    tx,
    ai: ai,
    conversationId: conversationId,
    senderAccountId: senderAccountId,
  );
}