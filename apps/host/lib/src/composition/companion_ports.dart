/// 陪伴域（日记）的生产装配端口。
///
/// composition 是唯一允许同时 import 各模块的装配层。本文件把「模型接入」页
/// 写入的 Provider / 账号默认 / 每 AI 绑定经 [ModelRuntime] 解析成真实厂商
/// 调用，注入给 `DiaryService.writer`（FR-52，B0 预算层）：
///
/// * B0 生活调用映射到 chat 能力（见 [ModelGateway]）：晨间规划、生活细节与
///   日记共用同一绑定与预算闸门；超支/降级时网关如实失败，日记记录跳过原因，
///   绝不回退到模板伪造。
/// * 素材由宿主确定性汇总：当天 `activity_log` 的生活事件标签与 owner↔AI
///   私聊消息条数。只注入标签/计数，不注入聊天正文或过去日记（FR-52 隐私
///   边界）；两者皆空时直接 `Ok('SKIP')`，不发起模型调用。
/// * 凭据解析、URL 防护、用量计量与本机模型窄例外全部沿用 [ModelRuntime] /
///   [ModelGateway] 既有管线，本文件不新增出站面，也不读取或记录明文 key。
/// * 未装配模型工作进程（runtime 为 null）时不注入 writer，日记服务保持
///   既有 modelUnavailable 诚实路径。
library;

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/companion_support.dart';
import '../ai/companion/diary.dart';
import '../ai/life/life_engine.dart';
import '../ai/life/life_rules.dart';
import '../models/budget_configuration.dart';
import '../models/model_gateway.dart';
import '../models/model_runtime.dart';
import '../models/openai_chat_adapter.dart';
import '../storage/database.dart';

/// 日记正文硬上限 800 字（DiaryService.maxContentLength）；200–400 字的
/// 中文日记按最坏一字两 token 预留，避免正文被截断成 invalid_generation。
const int _diaryMaxTokens = 800;

/// 素材窗口最多取 24 条生活事件，提示词有界。
const int _maxMaterialEvents = 24;

/// 与 DiaryService._offsetFor 相同的默认偏移（关于我未配置时）。
const int _defaultOffsetMinutes = 480;

/// 生产日记 writer：AI 账号 → 档案 id → 素材汇总 → B0 chat 调用。
///
/// requestId 按 owner/AI/日 固定，与日记「每天最多生成一次」的服务端去重
/// 对齐；网关的用量回放保护保证同一天不会重复计费。失败原样返回网关的
/// FailureCode（budgetExhausted / modelUnavailable / …），由 DiaryService
/// 记录对应跳过原因。
DiaryWriter diaryWriterFor({
  required ModelRuntime runtime,
  required Database database,
  required Clock clock,
}) =>
    ({
      required String ownerAccountId,
      required String aiAccountId,
      required String diaryDay,
      required String prompt,
    }) async {
      final rows = await database.query(
        'SELECT id FROM ai_profile WHERE account_id = ?',
        [aiAccountId],
      );
      if (rows.isEmpty) {
        return err(FailureCode.modelUnavailable, 'Diary model unavailable');
      }
      final AiId ai;
      try {
        ai = AiId.parse(rows.single['id'] as String);
      } on FormatException {
        return err(FailureCode.modelUnavailable, 'Diary model unavailable');
      }
      final material = await _materialFor(
        database: database,
        clock: clock,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        ai: ai,
        diaryDay: diaryDay,
      );
      if (material == null) return const Ok('SKIP');
      final result = await runtime.chat(
        ownerId: ownerAccountId,
        ai: ai,
        turns: <ChatTurn>[
          ChatTurn(role: 'system', content: prompt),
          ChatTurn(
            role: 'user',
            content:
                '以下是宿主汇总的今日素材，只能基于这些事实写日记，'
                '不要虚构未列出的活动，也不要复述聊天原文：\n$material',
          ),
        ],
        requestId: 'diary_${ownerAccountId}_${ai.value}_$diaryDay',
        layer: BudgetLayer.b0Life,
        context: TrustedChatContext(
          initiator: AccountId.parse(ownerAccountId),
          conversationKind: ChatConversationKind.private,
        ),
        maxTokens: _diaryMaxTokens,
      );
      if (result.isErr) {
        final failure = result.failureOrNull!;
        // 绑定/Provider 缺失在网关是 notFound；对日记而言就是「模型不可用」，
        // 与 media_ports 的未绑定语义一致，避免落成 generation_error。
        if (failure.code == FailureCode.notFound) {
          return err(FailureCode.modelUnavailable, 'Diary model unavailable');
        }
        return Err(failure);
      }
      return Ok(result.value.text);
    };

/// 当天素材汇总；无生活事件且无私聊消息时返回 null（调用方记 no_material）。
///
/// 日界偏移优先用该 AI 已保存的预算时区（与用量同一 civil day），未配置时
/// 回退 [_defaultOffsetMinutes]。表不存在（最小装配/旧库）按空素材处理，
/// 不抛异常出模块。
Future<String?> _materialFor({
  required Database database,
  required Clock clock,
  required String ownerAccountId,
  required String aiAccountId,
  required AiId ai,
  required String diaryDay,
}) async {
  var offset = _defaultOffsetMinutes;
  final config = await BudgetConfiguration.forOwner(
    ownerId: ownerAccountId,
    db: database,
    clock: clock,
  ).get(ai);
  if (config.isOk) offset = config.value.offsetMinutes;
  final start = dayStartUtc(diaryDay, offset);
  if (start == null) return null;
  final end = start.add(const Duration(days: 1));
  final startIso = start.toIso8601String();
  final endIso = end.toIso8601String();
  final lines = <String>[];
  if (await _tableExists(database, 'activity_log')) {
    final events = await database.query(
      '''
SELECT activity, mood, at FROM activity_log
WHERE owner_id = ? AND ai_profile_id = ? AND kind = 'activity'
  AND at >= ? AND at < ?
ORDER BY at LIMIT ?
''',
      [ownerAccountId, ai.value, startIso, endIso, _maxMaterialEvents],
    );
    for (final row in events) {
      final activity = _enumName(LifeActivity.values, row['activity']);
      if (activity == null) continue;
      final label = lifeActivityLabels[activity];
      if (label == null) continue;
      final at = DateTime.tryParse(row['at'] as String? ?? '');
      final wall = at == null ? null : localWallOf(at.toUtc(), offset);
      final time = wall == null
          ? ''
          : '${wall.hour.toString().padLeft(2, '0')}:'
                '${wall.minute.toString().padLeft(2, '0')} ';
      final mood = _enumName(LifeMood.values, row['mood']);
      final moodLabel = mood == null ? null : lifeMoodLabels[mood];
      lines.add('- $time$label${moodLabel == null ? '' : '（$moodLabel）'}');
    }
  }
  if (await _tableExists(database, 'messages') &&
      await _tableExists(database, 'direct_conversations')) {
    final low = ownerAccountId.compareTo(aiAccountId) < 0
        ? ownerAccountId
        : aiAccountId;
    final high = low == ownerAccountId ? aiAccountId : ownerAccountId;
    final count = await database.query(
      '''
SELECT COUNT(*) AS n FROM messages m
JOIN direct_conversations d ON d.id = m.conversation_id
WHERE d.account_low = ? AND d.account_high = ?
  AND m.sent_at >= ? AND m.sent_at < ? AND m.recalled_at IS NULL
''',
      [low, high, startIso, endIso],
    );
    final n = count.isEmpty ? 0 : (count.single['n'] as int? ?? 0);
    if (n > 0) {
      lines.add('- 与主人的私聊：当天 $n 条消息（只作背景，不要复述原文）。');
    }
  }
  if (lines.isEmpty) return null;
  return lines.join('\n');
}

T? _enumName<T extends Enum>(List<T> values, Object? raw) {
  if (raw is! String) return null;
  for (final value in values) {
    if (value.name == raw) return value;
  }
  return null;
}

Future<bool> _tableExists(Database database, String name) async =>
    (await database.query(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [name],
    )).isNotEmpty;
