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
/// * 主人按 AI 显式开启的两个开关可以再加两段素材：她当天的行程、当天私聊的
///   有界正文。默认都关；未开启、缺表或读取失败时这两段一律不出现。
/// * 凭据解析、URL 防护、用量计量与本机模型窄例外全部沿用 [ModelRuntime] /
///   [ModelGateway] 既有管线，本文件不新增出站面，也不读取或记录明文 key。
/// * 未装配模型工作进程（runtime 为 null）时不注入 writer，日记服务保持
///   既有 modelUnavailable 诚实路径。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/companion_support.dart';
import '../ai/companion/diary.dart';
import '../ai/companion/owner_diary_material_settings.dart';
import '../ai/life/life_engine.dart';
import '../ai/life/life_plan.dart';
import '../ai/life/life_rules.dart';
import '../models/budget_configuration.dart';
import '../models/model_gateway.dart';
import '../models/model_runtime.dart';
import '../models/openai_chat_adapter.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

/// 日记正文硬上限 800 字（DiaryService.maxContentLength）；200–400 字的
/// 中文日记按最坏一字两 token 预留，避免正文被截断成 invalid_generation。
const int _diaryMaxTokens = 800;

/// 素材窗口最多取 24 条生活事件，提示词有界。
const int _maxMaterialEvents = 24;

/// 开启「读取聊天记录」后最多取当天 24 条私聊消息，逐条截断且总字节有界。
const int _maxChatMessages = 24;
const int _maxChatMessageChars = 160;
const int _maxChatBytes = 3000;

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
  ColumnCipher? cipher,
  OwnerDiaryMaterialSettings? materialSettings,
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
      // 两个开关默认都关：没有 settings 服务、缺表或读取失败时一律按「不加
      // 这两类素材」处理，私聊正文不会因为一次读取异常而外泄给模型。
      final switches = materialSettings == null
          ? (readItinerary: false, readChat: false)
          : await materialSettings.switchesFor(
              owner: ownerAccountId,
              aiProfileId: ai.value,
            );
      final material = await _materialFor(
        database: database,
        cipher: cipher,
        clock: clock,
        ownerAccountId: ownerAccountId,
        aiAccountId: aiAccountId,
        ai: ai,
        diaryDay: diaryDay,
        readItinerary: switches.readItinerary,
        readChat: switches.readChat,
      );
      if (material == null) return const Ok('SKIP');
      final result = await runtime.chat(
        ownerId: ownerAccountId,
        ai: ai,
        turns: <ChatTurn>[
          ChatTurn(role: 'system', content: prompt),
          ChatTurn(
            role: 'user',
            content: switches.readChat
                ? '以下是宿主汇总的今日素材，只能基于这些事实写日记，'
                      '不要虚构未列出的活动；聊天内容只能转述话题与自己的感受，'
                      '不要逐字引用原句：\n$material'
                : '以下是宿主汇总的今日素材，只能基于这些事实写日记，'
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
      // 只接受有终止证明的完整输出：截断、内容过滤、工具/非文本或缺少
      // finish_reason 的日记正文不能作为正式记忆写入。
      if (completionVerdict(result.value.finishReason) !=
          CompletionVerdict.publishable) {
        return err(FailureCode.modelUnavailable, 'Diary model unavailable');
      }
      return Ok(result.value.text);
    };

/// 当天素材汇总；无生活事件且无私聊消息时返回 null（调用方记 no_material）。
///
/// 日界偏移优先用该 AI 已保存的预算时区（与用量同一 civil day），未配置时
/// 回退 [_defaultOffsetMinutes]。表不存在（最小装配/旧库）按空素材处理，
/// 不抛异常出模块。
///
/// [readItinerary] 与 [readChat] 是主人按 AI 显式开启的两个开关，默认都关：
/// 只有开启时才分别追加她当天的行程、当天私聊的有界正文；任一读取失败都
/// 只让该段缺失，不影响其余素材，也绝不把未开启的内容交给模型。
Future<String?> _materialFor({
  required Database database,
  required Clock clock,
  required String ownerAccountId,
  required String aiAccountId,
  required AiId ai,
  required String diaryDay,
  ColumnCipher? cipher,
  bool readItinerary = false,
  bool readChat = false,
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
  if (readItinerary) {
    lines.addAll(
      await _itineraryLines(
        database: database,
        cipher: cipher,
        owner: ownerAccountId,
        ai: ai,
        day: diaryDay,
      ),
    );
  }
  if (readChat) {
    lines.addAll(
      await _chatLines(
        database: database,
        cipher: cipher,
        owner: ownerAccountId,
        aiAccountId: aiAccountId,
        ai: ai,
        startIso: startIso,
        endIso: endIso,
      ),
    );
  }
  if (lines.isEmpty) return null;
  return lines.join('\n');
}

/// 她当天已生成的行程（时间、活动、地点、备注）；未生成或解不开时为空。
Future<List<String>> _itineraryLines({
  required Database database,
  required ColumnCipher? cipher,
  required String owner,
  required AiId ai,
  required String day,
}) async {
  if (cipher == null || !await _tableExists(database, 'scheduler_state')) {
    return const [];
  }
  final rows = await database.query(
    'SELECT plan_json FROM scheduler_state WHERE owner_id=? AND ai_profile_id=? AND day=?',
    [owner, ai.value, day],
  );
  if (rows.length != 1) return const [];
  final sealed = rows.single['plan_json'];
  if (sealed is! String) return const [];
  final plain = cipher.decrypt(sealed, aad: 'life-plan:$owner:${ai.value}:$day');
  if (plain.isErr) return const [];
  final Object? decoded;
  try {
    decoded = jsonDecode(plain.value);
  } on FormatException {
    return const [];
  }
  final plan = LifePlan.fromStorageJson(decoded);
  if (plan == null) return const [];
  final lines = <String>[];
  for (final item in plan.items.take(_maxMaterialEvents)) {
    final activity = lifeActivityLabels[item.activity];
    final place = lifeLocationLabels[item.place];
    if (activity == null || place == null) continue;
    final note = item.note.trim();
    lines.add(
      '- ${lifeMinuteLabel(item.start)}–${lifeMinuteLabel(item.end)} '
      '$activity（$place）${note.isEmpty ? '' : '：$note'}',
    );
  }
  return lines;
}

/// 主人开启「读取聊天记录」后，当天私聊的有界正文（时间正序）。
///
/// 只取该 owner 与该 AI 的 canonical 私聊、且存在生效的 direct grant；撤回、
/// 编辑过、非文本的消息一律排除。正文按条截断并受总字节上限约束；任何一步
/// 失败都只让这一段缺失。
Future<List<String>> _chatLines({
  required Database database,
  required ColumnCipher? cipher,
  required String owner,
  required String aiAccountId,
  required AiId ai,
  required String startIso,
  required String endIso,
}) async {
  if (cipher == null ||
      !await _tableExists(database, 'messages') ||
      !await _tableExists(database, 'direct_conversations') ||
      !await _tableExists(database, 'owner_ai_direct_grants') ||
      !await _tableExists(database, 'message_edits')) {
    return const [];
  }
  final low = owner.compareTo(aiAccountId) < 0 ? owner : aiAccountId;
  final high = low == owner ? aiAccountId : owner;
  final rows = await database.query(
    '''
SELECT m.message_id, m.sender_id, m.body FROM messages m
JOIN direct_conversations d ON d.id = m.conversation_id
JOIN owner_ai_direct_grants g
  ON g.owner_account_id = ? AND g.ai_profile_id = ? AND g.enabled = 1
  AND g.conversation_id = d.id
WHERE d.account_low = ? AND d.account_high = ?
  AND m.sent_at >= ? AND m.sent_at < ? AND m.recalled_at IS NULL AND m.kind = 'text'
  AND NOT EXISTS (SELECT 1 FROM message_edits e WHERE e.message_id = m.message_id)
ORDER BY m.seq DESC LIMIT ?''',
    [owner, ai.value, low, high, startIso, endIso, _maxChatMessages],
  );
  final lines = <String>[];
  var usedBytes = 0;
  for (final row in rows.reversed) {
    final messageId = row['message_id'];
    final body = row['body'];
    if (messageId is! String || body is! String) continue;
    final plain = cipher.decrypt(body, aad: 'messages:body:$messageId');
    if (plain.isErr) continue;
    final Object? decoded;
    try {
      decoded = jsonDecode(plain.value);
    } on FormatException {
      continue;
    }
    if (decoded is! Map || decoded['text'] is! String) continue;
    final text = _truncateChars(decoded['text']! as String, _maxChatMessageChars);
    if (text.trim().isEmpty) continue;
    final line = '- ${row['sender_id'] == owner ? '主人' : '她'}：$text';
    final size = utf8.encode(line).length;
    if (usedBytes + size > _maxChatBytes) break;
    usedBytes += size;
    lines.add(line);
  }
  return lines;
}

String _truncateChars(String text, int maxChars) {
  final runes = text.runes.toList(growable: false);
  if (runes.length <= maxChars) return text;
  return '${String.fromCharCodes(runes.take(maxChars))}…';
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
