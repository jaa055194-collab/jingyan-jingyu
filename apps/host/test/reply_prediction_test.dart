import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/prediction/reply_decision.dart';
import 'package:jingyu_host/src/ai/prediction/reply_merge.dart';
import 'package:jingyu_host/src/ai/prediction/reply_prediction.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

/// W1：预判条子严格解析/1.5s 超时 fail-open、always/judge 决策规则、连发合并等待。
void main() {
  const parser = ReplyPredictionParser();

  group('预判条子严格解析', () {
    test('完整 JSON 解析为全部字段', () {
      final slip = parser.parse(jsonEncode({
        'should_reply': false,
        'why_not': '只是纯表情',
        'wait_more': true,
        'reply_len': 'short',
        'mood': '开心',
        'joke': true,
        'meme_terms': ['典', '绷不住了'],
        'need_recall': true,
        'recall_query': '上次考试',
        'about_her': true,
        'topic': '考试',
      }));
      expect(slip, isNotNull);
      expect(slip!.shouldReply, isFalse);
      expect(slip.whyNot, '只是纯表情');
      expect(slip.waitMore, isTrue);
      expect(slip.replyLength, ReplyLength.short);
      expect(slip.mood, '开心');
      expect(slip.joke, isTrue);
      expect(slip.memeTerms, ['典', '绷不住了']);
      expect(slip.needRecall, isTrue);
      expect(slip.recallQuery, '上次考试');
      expect(slip.aboutHer, isTrue);
      expect(slip.topic, '考试');
      expect(slip.toJson()['kind'], isNull);
      final segment = jsonDecode(slip.toSlipJson()) as Map<String, dynamic>;
      expect(segment['kind'], 'untrusted_prediction_slip');
      expect((segment['slip'] as Map)['should_reply'], false);
    });

    test('缺省字段给默认值（wait=false/medium/joke=false，...）', () {
      final slip = parser.parse('{"should_reply":true,"reply_len":"long"}');
      expect(slip!.shouldReply, isTrue);
      expect(slip.waitMore, isFalse);
      expect(slip.replyLength, ReplyLength.long);
      expect(slip.joke, isFalse);
      expect(slip.memeTerms, isEmpty);
      expect(slip.needRecall, isFalse);
      expect(slip.aboutHer, isFalse);
      expect(slip.whyNot, isNull);
      expect(slip.mood, isNull);
    });

    test('非 JSON、未知字段、缺 should_reply、类型错误、超长一律无条子', () {
      for (final output in <String?>[
        null,
        '',
        '   ',
        '没有 json',
        '```json\n{"should_reply":true}\n```',
        '[{"should_reply":true}]',
        '{"should_reply":true,}',
        '{"should_reply":true,"unknown":1}',
        '{"why_not":"x"}',
        '{"should_reply":"yes"}',
        '{"should_reply":true,"wait_more":"yes"}',
        '{"should_reply":true,"reply_len":"tiny"}',
        '{"should_reply":true,"meme_terms":"典"}',
        '{"should_reply":true,"meme_terms":["${'a' * 101}"]}',
        '{"should_reply":true,"mood":123}',
        '{"should_reply":true,"why_not":"${'啊' * 2001}"}',
        '{"should_reply":true,"topic":"${'a' * 5000}"}',
      ]) {
        expect(parser.parse(output), isNull, reason: '$output');
      }
      // 空白字符串字段按缺省处理，而不是整条作废。
      final slip = parser.parse('{"should_reply":false,"why_not":"  "}');
      expect(slip!.whyNot, isNull);
    });

    test('预判提示包含 json 字样与样例，并含最近对话+当前消息', () {
      const prompt = ReplyPredictionPrompt();
      final turns = prompt.turns(
        text: '在吗',
        recentLines: ['你：晚上好', '她：晚上好呀'],
      );
      expect(turns, hasLength(2));
      expect(turns.first.role, 'system');
      final system = turns.first.content;
      expect(system.toLowerCase(), contains('json'));
      expect(system, contains('"should_reply"'));
      expect(system, contains('"why_not"'));
      expect(system, contains('"wait_more"'));
      expect(system, contains('"reply_len"'));
      expect(turns.last.role, 'user');
      expect(turns.last.content, contains('最近对话'));
      expect(turns.last.content, contains('你：晚上好'));
      expect(turns.last.content, contains('当前消息'));
      expect(turns.last.content, contains('在吗'));
    });
  });

  group('chatFast 预判：超时/失败/空输出 fail-open', () {
    ReplyPredictionSource source(
      PredictionChatInvoker invoker, {
      Duration timeout = const Duration(seconds: 2),
    }) => ChatFastReplyPrediction(
      runtime: null,
      invoker: invoker,
      timeout: timeout,
    );

    Future<ReplyPrediction?> run(ReplyPredictionSource source) =>
        source.predict(
          ownerId: 'owner',
          ai: AiId.parse('profile'),
          conversationId: 'direct_1',
          requestId: 'pd_test',
          text: '在吗',
        );

    test('runtime=null 且无 invoker：无条子', () async {
      final fallback = ChatFastReplyPrediction(runtime: null);
      expect(await run(fallback), isNull);
    });

    test('超时返回 null（不阻塞主回复）', () async {
      final hang = Completer<Result<ChatCompletion>>();
      final slow = source(({required requestId, required turns, required maxTokens}) {
        expect(maxTokens, greaterThanOrEqualTo(150));
        expect(turns, hasLength(2));
        return hang.future;
      });
      expect(await run(slow), isNull);
      expect(hang.isCompleted, isFalse);
    });

    test('显式超时后即使随后完成也不产生条子', () async {
      final hang = Completer<Result<ChatCompletion>>();
      final slow = source(
        ({required requestId, required turns, required maxTokens}) => hang.future,
        timeout: const Duration(milliseconds: 20),
      );
      expect(await run(slow), isNull);
      hang.complete(
        const Ok(
          ChatCompletion(
            text: '{"should_reply":true}',
            inputTokens: 1,
            outputTokens: 1,
            totalTokens: 2,
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 5));
    });

    test('错误结果/非 JSON/异常都返回 null；合法 JSON 返回条子', () async {
      expect(
        await run(source(({required requestId, required turns, required maxTokens}) async =>
            err(FailureCode.modelUnavailable, 'no binding'))),
        isNull,
      );
      expect(
        await run(source(({required requestId, required turns, required maxTokens}) async =>
            const Ok(
              ChatCompletion(
                text: 'I think yes',
                inputTokens: 1,
                outputTokens: 1,
                totalTokens: 2,
              ),
            ))),
        isNull,
      );
      expect(
        await run(source(({required requestId, required turns, required maxTokens}) {
          throw StateError('provider failed');
        })),
        isNull,
      );
      final slip = await run(
        source(({required requestId, required turns, required maxTokens}) async =>
            const Ok(
              ChatCompletion(
                text: '{"should_reply":false,"why_not":"刷屏"}',
                inputTokens: 1,
                outputTokens: 1,
                totalTokens: 2,
              ),
            )),
      );
      expect(slip!.shouldReply, isFalse);
      expect(slip.whyNot, '刷屏');
    });
  });

  group('always/judge 决策与连续 3 条强制回', () {
    const rules = ReplyDecisionRules();
    ReplyPrediction skip() => const ReplyPrediction(
      shouldReply: false,
      whyNot: '纯表情',
    );

    test('always 每句都回，条子不改变回不回', () {
      final decision = rules.decide(
        policy: ReplyPolicy.always,
        forceAfterSkips: true,
        skippedSinceReply: 0,
        prediction: skip(),
      );
      expect(decision.shouldReply, isTrue);
      expect(decision.forced, isFalse);
      expect(decision.prediction, isNotNull);
      expect(
        rules.decide(
          policy: ReplyPolicy.always,
          forceAfterSkips: false,
          skippedSinceReply: 0,
        ).shouldReply,
        isTrue,
      );
    });

    test('judge：无条子/条子允许都直接回（fail-open）', () {
      expect(
        rules.decide(
          policy: ReplyPolicy.judge,
          forceAfterSkips: true,
          skippedSinceReply: 0,
        ).shouldReply,
        isTrue,
      );
      expect(
        rules.decide(
          policy: ReplyPolicy.judge,
          forceAfterSkips: true,
          skippedSinceReply: 2,
          prediction: const ReplyPrediction(shouldReply: true),
        ).shouldReply,
        isTrue,
      );
    });

    test('judge：条子 say no 且未到连续上限 → 略过并给理由', () {
      final decision = rules.decide(
        policy: ReplyPolicy.judge,
        forceAfterSkips: true,
        skippedSinceReply: 2,
        prediction: skip(),
      );
      expect(decision.disposition, ReplyDisposition.skip);
      expect(decision.reason, '纯表情');
      expect(decision.forced, isFalse);
      // 缺 why_not 时给固定理由，绝不空白。
      final noReason = rules.decide(
        policy: ReplyPolicy.judge,
        forceAfterSkips: true,
        skippedSinceReply: 0,
        prediction: const ReplyPrediction(shouldReply: false),
      );
      expect(noReason.disposition, ReplyDisposition.skip);
      expect(noReason.reason, isNotEmpty);
    });

    test('judge：连续 3 条被略过后第 4 条强制回；可关闭', () {
      final forced = rules.decide(
        policy: ReplyPolicy.judge,
        forceAfterSkips: true,
        skippedSinceReply: 3,
        prediction: skip(),
      );
      expect(forced.shouldReply, isTrue);
      expect(forced.forced, isTrue);
      final disabled = rules.decide(
        policy: ReplyPolicy.judge,
        forceAfterSkips: false,
        skippedSinceReply: 3,
        prediction: skip(),
      );
      expect(disabled.disposition, ReplyDisposition.skip);
    });
  });

  group('连发合并等待 1.5s / 最长 3s（可注入时钟与等待）', () {
    StoredMessage message(String id, int seq) => StoredMessage(
      conversationId: 'direct_1',
      seq: seq,
      messageId: id,
      senderId: 'owner',
      clientMsgId: id,
      kind: MessageKind.text,
      body: {'text': id},
      sentAt: DateTime.utc(2026, 11, 30),
    );

    ReplyMergeWaiter waiter(
      FakeClock clock, {
      Duration quiet = const Duration(milliseconds: 1500),
      Duration maxTotal = const Duration(seconds: 3),
    }) => ReplyMergeWaiter(
      clock: clock,
      quiet: quiet,
      maxTotal: maxTotal,
      delay: (duration) async {
        clock.advance(duration);
        // 让真实的异步登记有机会插入：每个等待窗口至少让出一次事件循环。
        await Future<void>.delayed(const Duration(milliseconds: 2));
      },
    );

    test('静默窗内没有新消息：等 1.5s 后只处理一条', () async {
      final clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
      final merge = waiter(clock);
      final batch = await merge.collect(
        conversationId: 'direct_1',
        message: message('m1', 1),
      );
      expect(batch!.map((m) => m.messageId), ['m1']);
      expect(clock.now().difference(DateTime.utc(2026, 11, 30, 9)),
          const Duration(milliseconds: 1500));
    });

    test('窗口内连发合成一批：跟随者返回 null，不重复回复也不丢内容', () async {
      final clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
      final merge = waiter(clock);
      final leader = merge.collect(
        conversationId: 'direct_1',
        message: message('m1', 1),
      );
      // leader 已在等待窗口内登记；随后同步登记的两条都会并入同一批。
      final follower1 = await merge.collect(
        conversationId: 'direct_1',
        message: message('m2', 2),
      );
      final follower2 = await merge.collect(
        conversationId: 'direct_1',
        message: message('m3', 3),
      );
      expect(follower1, isNull);
      expect(follower2, isNull);
      final batch = await leader;
      expect(batch!.map((m) => m.messageId), ['m1', 'm2', 'm3']);
      // 有连发时顺延到总上限 3s 才收口。
      expect(clock.now().difference(DateTime.utc(2026, 11, 30, 9)),
          const Duration(seconds: 3));
    });

    test('不同会话互不影响；空闲后同会话重新成为 leader', () async {
      final clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
      final merge = waiter(clock, quiet: const Duration(milliseconds: 100));
      final first = merge.collect(
        conversationId: 'direct_1',
        message: message('m1', 1),
      );
      final other = merge.collect(
        conversationId: 'direct_2',
        message: message('m2', 2),
      );
      final batches = await Future.wait([first, other]);
      expect(batches.first!.single.messageId, 'm1');
      expect(batches.last!.single.messageId, 'm2');
      final again = await merge.collect(
        conversationId: 'direct_1',
        message: message('m3', 3),
      );
      expect(again!.single.messageId, 'm3');
    });
  });
}