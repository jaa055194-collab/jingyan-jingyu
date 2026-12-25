/// PR-3B：承诺候选、边界与意愿账的纯模型、确定性提取与纯重放。
///
/// 本文件不持有任何 IO 依赖：重放/决策/提取全部是确定性函数，零模型调用、
/// 零消息、零配额。事件写入与持久化在 `organism_initiative_ledger.dart`。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'organism_events.dart';
import 'organism_memory_models.dart';

// ---------------------------------------------------------------------------
// 值对象
// ---------------------------------------------------------------------------

/// 承诺候选状态（未确认不计失约；superseded/withdrawn/expired 的旧版本确认失效）。
final class InitiativeCandidate {
  const InitiativeCandidate({
    required this.id,
    required this.contentVersion,
    required this.topicKey,
    required this.actionKey,
    required this.objectKey,
    required this.sourceMessageId,
    required this.sourceMessageRevision,
    required this.occurredAt,
    required this.dedupeKey,
    required this.state,
  });

  final String id;
  final String contentVersion;
  final String topicKey;
  final String actionKey;
  final String objectKey;
  final String sourceMessageId;
  final int sourceMessageRevision;
  final DateTime occurredAt;
  final String dedupeKey;
  final String state;

  bool get isPending => state == 'proposed';

  InitiativeCandidate copyWith({String? state}) => InitiativeCandidate(
    id: id,
    contentVersion: contentVersion,
    topicKey: topicKey,
    actionKey: actionKey,
    objectKey: objectKey,
    sourceMessageId: sourceMessageId,
    sourceMessageRevision: sourceMessageRevision,
    occurredAt: occurredAt,
    dedupeKey: dedupeKey,
    state: state ?? this.state,
  );
}

/// 边界 / 意愿条目（同一 key 只认最新版本；revoked/reinstated 即失效）。
final class BoundaryEntry {
  const BoundaryEntry({
    required this.key,
    required this.kind,
    required this.actionKey,
    required this.objectKey,
    required this.scopeKey,
    required this.mode,
    required this.reasonCode,
    required this.validFrom,
    required this.version,
    required this.seq,
    required this.sourceMessageId,
    required this.sourceMessageRevision,
    this.validUntil,
  });

  final String key;
  final String kind;
  final String actionKey;
  final String objectKey;
  final String scopeKey;
  final String mode;
  final String reasonCode;
  final DateTime validFrom;
  final DateTime? validUntil;
  final int version;

  /// 登记事件的实例内提交序（撤销/恢复按时间序判定，不按版本号）。
  final int seq;
  final String sourceMessageId;
  final int sourceMessageRevision;

  bool isDeferAt(DateTime now) =>
      mode == 'defer' && validUntil != null && now.isBefore(validUntil!);

  bool isExpiredAt(DateTime now) =>
      validUntil != null && !now.isBefore(validUntil!);
}

/// 她自己的承诺（待办）；到期无回执 → pending_review，不直接判失约。
final class PromiseEntry {
  const PromiseEntry({
    required this.id,
    required this.actionKey,
    required this.objectKey,
    required this.scopeKey,
    required this.sourceMessageId,
    required this.sourceMessageRevision,
    required this.evidenceLevel,
    required this.occurredAt,
    required this.state,
    this.dueAt,
  });

  final String id;
  final String actionKey;
  final String objectKey;
  final String scopeKey;
  final String sourceMessageId;
  final int sourceMessageRevision;
  final String evidenceLevel;
  final DateTime occurredAt;
  final DateTime? dueAt;
  final String state;

  PromiseEntry copyWith({String? state}) => PromiseEntry(
    id: id,
    actionKey: actionKey,
    objectKey: objectKey,
    scopeKey: scopeKey,
    sourceMessageId: sourceMessageId,
    sourceMessageRevision: sourceMessageRevision,
    evidenceLevel: evidenceLevel,
    occurredAt: occurredAt,
    dueAt: dueAt,
    state: state ?? this.state,
  );
}

/// 重放结果。
final class InitiativeProjection {
  const InitiativeProjection({
    required this.candidates,
    required this.boundaries,
    required this.wills,
    required this.promises,
  });

  static const InitiativeProjection empty = InitiativeProjection(
    candidates: <InitiativeCandidate>[],
    boundaries: <BoundaryEntry>[],
    wills: <BoundaryEntry>[],
    promises: <PromiseEntry>[],
  );

  final List<InitiativeCandidate> candidates;
  final List<BoundaryEntry> boundaries;
  final List<BoundaryEntry> wills;
  final List<PromiseEntry> promises;
}

/// 决策结果。
final class BoundaryDecision {
  const BoundaryDecision({
    required this.outcome,
    required this.reasonCode,
    this.entry,
    this.deferUntil,
  });

  final String outcome;
  final String reasonCode;
  final BoundaryEntry? entry;
  final DateTime? deferUntil;

  bool get allowed => outcome == 'allow';
}

/// 宿主执行决定（由宿主承担后果：真不做、真变短、真不打扰）。
final class ExecutionDecision {
  const ExecutionDecision({
    required this.execute,
    required this.suppressProactive,
    required this.shortenReply,
    required this.noDisturb,
    required this.reasonCode,
    this.deferUntil,
  });

  final bool execute;
  final bool suppressProactive;
  final bool shortenReply;
  final bool noDisturb;
  final String reasonCode;
  final DateTime? deferUntil;
}

// ---------------------------------------------------------------------------
// 提取
// ---------------------------------------------------------------------------

/// 候选提取结果。
final class CandidateExtraction {
  const CandidateExtraction({
    required this.kind,
    this.title,
    this.startsAt,
    this.endsAt,
    this.utcOffsetMinutes = 480,
    this.actionKey,
    this.topicKey,
    this.contentVersion,
    this.reason,
  });

  final String kind;
  final String? title;
  final DateTime? startsAt;
  final DateTime? endsAt;
  final int utcOffsetMinutes;
  final String? actionKey;
  final String? topicKey;
  final String? contentVersion;
  final String? reason;
}

/// 边界/意愿草稿。
final class BoundaryDraft {
  const BoundaryDraft({
    required this.actionKey,
    required this.mode,
    required this.reasonCode,
    this.objectKey = 'owner',
    this.scopeKey = 'owner_private',
    this.validUntil,
  });

  final String actionKey;
  final String objectKey;
  final String scopeKey;
  final String mode;
  final String reasonCode;
  final DateTime? validUntil;
}

/// 承诺草稿。
final class PromiseDraft {
  const PromiseDraft({required this.actionKey, this.dueAt});

  final String actionKey;
  final DateTime? dueAt;
}

final class _ParsedDateTime {
  const _ParsedDateTime(this.startsAt, this.endsAt);

  final DateTime startsAt;
  final DateTime? endsAt;
}

const List<String> _hypotheticalMarkers = <String>[
  '如果',
  '要是',
  '假如',
  '假设',
  '万一',
  '倘若',
];
const List<String> _tentativeMarkers = <String>[
  '可能',
  '也许',
  '大概',
  '考虑',
  '想想',
  '看情况',
  '再说',
  '有空',
  '找时间',
  '改天',
  '回头',
  '到时候',
  '有空再说',
  '有空再约',
  '有空再',
];
const List<String> _negationMarkers = <String>[
  '不去',
  '不想',
  '不要',
  '不用',
  '不必',
  '不再',
  '取消',
  '拒绝',
  '停止',
  '别安排',
  '别提醒',
  '别约',
];
const List<String> _thirdPartyMarkers = <String>[
  '他说',
  '她说',
  '他们说',
  '别人说',
  '小王说',
  '小周说',
  '小李说',
];
const List<String> _ambiguousQuestionMarkers = <String>[
  '该不该',
  '要不要',
  '可不可以',
  '能不能',
  '好不好',
];
const List<String> _pastMarkers = <String>['昨天', '上周', '前年', '昨晚'];

final RegExp _quoted = RegExp(r'["“”]');

final List<(String, String)> _commitmentActions = <(String, String)>[
  ('面试', 'interview'),
  ('复诊', 'medical'),
  ('看病', 'medical'),
  ('体检', 'medical'),
  ('开会', 'meeting'),
  ('会议', 'meeting'),
  ('见面', 'meetup'),
  ('聚餐', 'meetup'),
  ('吃饭', 'meetup'),
  ('生日', 'birthday'),
  ('出差', 'travel'),
  ('旅行', 'travel'),
  ('考试', 'exam'),
  ('上课', 'class'),
  ('报名', 'registration'),
  ('理发', 'errand'),
  ('取快递', 'errand'),
  ('取药', 'errand'),
  ('还书', 'errand'),
  ('交稿', 'deadline'),
  ('截止', 'deadline'),
  ('提醒', 'timed_reminder'),
];

final List<(String, String)> _boundaryActions = <(String, String)>[
  ('主动', 'proactive_contact'),
  ('打扰', 'proactive_contact'),
  ('提醒', 'timed_reminder'),
  ('读诗', 'read_poem'),
  ('朗读', 'read_poem'),
  ('朋友', 'third_party'),
  ('别人', 'third_party'),
  ('第三人', 'third_party'),
  ('花钱', 'cost'),
  ('扣费', 'cost'),
  ('付费', 'cost'),
  ('执行', 'external_action'),
  ('操作', 'external_action'),
  ('动作', 'external_action'),
  ('工具', 'external_action'),
  ('话太多', 'reply_length'),
  ('太长', 'reply_length'),
  ('回复', 'reply_length'),
  ('面试', 'interview'),
  ('开会', 'meeting'),
  ('会议', 'meeting'),
  ('聚餐', 'meetup'),
  ('见面', 'meetup'),
  ('复诊', 'medical'),
  ('看病', 'medical'),
  ('体检', 'medical'),
];

final RegExp _dateTimeNumber = RegExp(r'(\d{1,2})[:：](\d{2})');
final RegExp _dateTimePoint = RegExp(
  r'([零一二两三四五六七八九十\d]{1,3})点(?:([零一二两三四五六七八九十\d]{1,3})分|半)?',
);
final RegExp _explicitDate = RegExp(r'(\d{4})年(\d{1,2})月(\d{1,2})[日号]');
final RegExp _monthDay = RegExp(r'(\d{1,2})月(\d{1,2})[日号]');
final RegExp _endPoint = RegExp(
  r'到([零一二两三四五六七八九十\d]{1,3})点(?:([零一二两三四五六七八九十\d]{1,3})分|半)?',
);
final RegExp _weekday = RegExp(r'(?:下周|周)([一二三四五六日天])');

const Map<String, int> _chineseDigits = <String, int>{
  '零': 0,
  '一': 1,
  '二': 2,
  '两': 2,
  '三': 3,
  '四': 4,
  '五': 5,
  '六': 6,
  '七': 7,
  '八': 8,
  '九': 9,
};

/// 中文数字/阿拉伯数字小时与分钟（十、十五、二十、二十三、三十等）。
int? _parseHourMinute(String text) {
  if (RegExp(r'^\d+$').hasMatch(text)) return int.parse(text);
  if (text.isEmpty) return null;
  final ten = text.indexOf('十');
  if (ten >= 0) {
    final left = text.substring(0, ten);
    final right = text.substring(ten + 1);
    final tens = left.isEmpty ? 1 : (_chineseDigits[left] ?? -1);
    final ones = right.isEmpty ? 0 : (_chineseDigits[right] ?? -1);
    if (tens < 0 || ones < 0) return null;
    return tens * 10 + ones;
  }
  if (text.length == 1) return _chineseDigits[text];
  return null;
}

int? _weekdayOf(String char) => switch (char) {
  '一' => 1,
  '二' => 2,
  '三' => 3,
  '四' => 4,
  '五' => 5,
  '六' => 6,
  '日' || '天' => 7,
  _ => null,
};

_ParsedDateTime? _parseDateTime(String text, DateTime now, int offset) {
  final localNow = now.toUtc().add(Duration(minutes: offset));
  var dayOffset = 0;
  var hasExplicitDay = false;
  var explicitYear = localNow.year;
  var explicitMonth = localNow.month;
  var explicitDay = localNow.day;
  if (text.contains('大后天')) {
    dayOffset = 3;
    hasExplicitDay = true;
  } else if (text.contains('后天')) {
    dayOffset = 2;
    hasExplicitDay = true;
  } else if (text.contains('明晚') || text.contains('明天')) {
    dayOffset = 1;
    hasExplicitDay = true;
  } else if (text.contains('下周')) {
    final match = _weekday.firstMatch(text);
    final target = match == null ? null : _weekdayOf(match.group(1)!);
    if (match != null && target != null) {
      var ahead = (target - localNow.weekday) % 7;
      if (ahead <= 0) ahead += 7;
      dayOffset = ahead + 7;
    } else {
      dayOffset = 7;
    }
    hasExplicitDay = true;
  } else if (_weekday.hasMatch(text)) {
    final match = _weekday.firstMatch(text)!;
    final target = _weekdayOf(match.group(1)!)!;
    var ahead = (target - localNow.weekday) % 7;
    if (ahead <= 0) ahead += 7;
    dayOffset = ahead;
    hasExplicitDay = true;
  } else if (_explicitDate.hasMatch(text)) {
    final match = _explicitDate.firstMatch(text)!;
    explicitYear = int.parse(match.group(1)!);
    explicitMonth = int.parse(match.group(2)!);
    explicitDay = int.parse(match.group(3)!);
    hasExplicitDay = true;
  } else if (_monthDay.hasMatch(text)) {
    final match = _monthDay.firstMatch(text)!;
    explicitMonth = int.parse(match.group(1)!);
    explicitDay = int.parse(match.group(2)!);
    hasExplicitDay = true;
  } else if (text.contains('今天') || text.contains('今晚')) {
    dayOffset = 0;
    hasExplicitDay = true;
  }

  var hour = 9;
  var minute = 0;
  var hasTimeOfDay = false;
  final numberMatch = _dateTimeNumber.firstMatch(text);
  final pointMatch = _dateTimePoint.firstMatch(text);
  if (numberMatch != null) {
    hour = int.parse(numberMatch.group(1)!);
    minute = int.parse(numberMatch.group(2)!);
    hasTimeOfDay = true;
  } else if (pointMatch != null) {
    hour = _parseHourMinute(pointMatch.group(1)!) ?? 9;
    final minuteText = pointMatch.group(2);
    minute = minuteText != null
        ? (_parseHourMinute(minuteText) ?? 0)
        : (text.contains('点半') ? 30 : 0);
    hasTimeOfDay = true;
  }
  final meridiem = text.contains('上午')
      ? 'am'
      : text.contains('下午')
      ? 'pm'
      : text.contains('晚上') || text.contains('今晚') || text.contains('明晚')
      ? 'night'
      : text.contains('中午')
      ? 'noon'
      : text.contains('早上')
      ? 'morning'
      : text.contains('凌晨')
      ? 'dawn'
      : null;
  if (hasTimeOfDay) {
    if ((meridiem == 'pm' || meridiem == 'night') && hour < 12) hour += 12;
    if (meridiem == 'am' && hour == 12) hour = 0;
  } else if (meridiem != null) {
    hour = switch (meridiem) {
      'am' => 10,
      'pm' => 15,
      'night' => 19,
      'noon' => 12,
      'morning' => 8,
      'dawn' => 5,
      _ => 9,
    };
    hasTimeOfDay = true;
  }
  if (!hasTimeOfDay && !hasExplicitDay) return null;

  final local = DateTime.utc(
    explicitYear,
    explicitMonth,
    explicitDay + dayOffset,
    hour,
    minute,
  );
  var startsAt = local.subtract(Duration(minutes: offset));
  if (!hasExplicitDay && !startsAt.isAfter(now)) {
    startsAt = startsAt.add(const Duration(days: 1));
  }
  if (hasExplicitDay &&
      startsAt.isBefore(now.subtract(const Duration(minutes: 1)))) {
    return null;
  }

  DateTime? endsAt;
  final endMatch = _endPoint.firstMatch(text);
  if (endMatch != null) {
    var endHour = _parseHourMinute(endMatch.group(1)!) ?? 19;
    final endMinuteText = endMatch.group(2);
    final endMinute = endMinuteText != null
        ? (_parseHourMinute(endMinuteText) ?? 0)
        : (text.contains('点半') ? 30 : 0);
    if ((meridiem == 'pm' || meridiem == 'night') && endHour < 12) {
      endHour += 12;
    }
    final endLocal = DateTime.utc(
      local.year,
      local.month,
      local.day,
      endHour,
      endMinute,
    );
    endsAt = endLocal.subtract(Duration(minutes: offset));
    if (!endsAt.isAfter(startsAt)) {
      endsAt = endsAt.add(const Duration(days: 1));
    }
  }
  return _ParsedDateTime(startsAt, endsAt);
}

String _extractTitle(String text, String actionKeyword) {
  var title = text;
  const prefixes = <String>[
    '请帮我',
    '请',
    '麻烦',
    '帮我',
    '记得提醒我',
    '提醒我',
    '记得',
    '别忘记',
    '千万别忘记',
    '你记得',
    '帮我把',
    '帮忙',
  ];
  var changed = true;
  while (changed) {
    changed = false;
    for (final prefix in prefixes) {
      if (title.startsWith(prefix)) {
        title = title.substring(prefix.length);
        changed = true;
      }
    }
  }
  final patterns = <RegExp>[
    RegExp(r'大后天|后天|明晚|明天|今天|今晚|下周[一二三四五六日天]|下周|周[一二三四五六日天]'),
    RegExp(r'\d{4}年\d{1,2}月\d{1,2}[日号]'),
    RegExp(r'\d{1,2}月\d{1,2}[日号]'),
    RegExp(r'上午|下午|晚上|中午|早上|凌晨|今晚|明晚'),
    RegExp(r'\d{1,2}[:：]\d{2}'),
    RegExp(r'[零一二两三四五六七八九十\d]{1,3}点(?:半|[零一二两三四五六七八九十\d]{1,3}分)?'),
    RegExp(r'到[零一二两三四五六七八九十\d]{1,3}点(?:半|[零一二两三四五六七八九十\d]{1,3}分)?'),
  ];
  for (final pattern in patterns) {
    title = title.replaceAll(pattern, ' ');
  }
  const fillers = <String>[
    '的',
    '吧',
    '呢',
    '啊',
    '呀',
    '嘛',
    '哦',
    '一下',
    '给我',
    '帮',
    '要',
    '让',
    '请',
  ];
  for (final filler in fillers) {
    title = title.replaceAll(filler, ' ');
  }
  title = title.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (title.isEmpty) return actionKeyword;
  final clauses = title.split(RegExp(r'[，。；,.!?！？;；]'));
  final first = clauses.firstWhere(
    (clause) => clause.trim().isNotEmpty,
    orElse: () => title,
  );
  final cleaned = first.trim();
  if (cleaned.isEmpty) return actionKeyword;
  final runes = cleaned.runes.toList();
  return runes.length <= 32
      ? cleaned
      : String.fromCharCodes(runes.sublist(0, 32));
}

/// 主人私聊文本 → 承诺候选（或短期/不形成候选）。
CandidateExtraction extractCommitmentCandidate(
  String text, {
  required DateTime now,
  int utcOffsetMinutes = 480,
}) {
  final trimmed = text.trim();
  if (trimmed.isEmpty) {
    return const CandidateExtraction(kind: 'none', reason: 'empty');
  }
  String? reject(String reason) => reason;
  if (_quoted.hasMatch(trimmed) || _thirdPartyMarkers.any(trimmed.contains)) {
    return CandidateExtraction(
      kind: 'none',
      reason: reject('third_party_or_quoted'),
    );
  }
  if (_hypotheticalMarkers.any(trimmed.contains)) {
    return const CandidateExtraction(kind: 'none', reason: 'hypothetical');
  }
  if (_ambiguousQuestionMarkers.any(trimmed.contains)) {
    return const CandidateExtraction(
      kind: 'none',
      reason: 'ambiguous_question',
    );
  }
  if (_tentativeMarkers.any(trimmed.contains)) {
    return const CandidateExtraction(kind: 'none', reason: 'tentative');
  }
  if (_negationMarkers.any(trimmed.contains)) {
    return const CandidateExtraction(kind: 'none', reason: 'negated');
  }
  if (_pastMarkers.any(trimmed.contains)) {
    return const CandidateExtraction(kind: 'none', reason: 'past_time');
  }
  final action = _commitmentActions.firstWhere(
    (entry) => trimmed.contains(entry.$1),
    orElse: () => ('', ''),
  );
  if (action.$1.isEmpty) {
    return const CandidateExtraction(kind: 'short_term', reason: 'no_action');
  }
  final parsed = _parseDateTime(trimmed, now, utcOffsetMinutes);
  if (parsed == null) {
    return const CandidateExtraction(
      kind: 'short_term',
      reason: 'no_valid_time',
    );
  }
  final title = _extractTitle(trimmed, action.$1);
  final topicKey = '${parsed.startsAt.toIso8601String()}|$title';
  final contentVersion = sha256
      .convert(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'title': title,
            'startsAt': parsed.startsAt.toIso8601String(),
            'endsAt': parsed.endsAt?.toIso8601String(),
            'quote': trimmed,
          }),
        ),
      )
      .toString()
      .substring(0, 16);
  return CandidateExtraction(
    kind: 'candidate',
    title: title,
    startsAt: parsed.startsAt,
    endsAt: parsed.endsAt,
    utcOffsetMinutes: utcOffsetMinutes,
    actionKey: action.$2,
    topicKey: topicKey,
    contentVersion: contentVersion,
  );
}

/// 主人禁止/限制 → 边界草稿。
BoundaryDraft? extractBoundaryDraft(
  String text, {
  DateTime? validUntil,
  DateTime? now,
  String objectKey = 'owner',
  String scopeKey = 'owner_private',
}) {
  const markers = <String>[
    '别',
    '不要',
    '不准',
    '不许',
    '禁止',
    '别再',
    '不要再',
    '停止',
    '取消',
    '以后别',
    '以后不要',
    '以后不准',
  ];
  if (!markers.any(text.contains)) return null;
  final action = _boundaryActions.firstWhere(
    (entry) => text.contains(entry.$1),
    orElse: () => ('', ''),
  );
  if (action.$1.isEmpty) return null;
  const deferMarkers = <String>['先', '暂时', '今天', '这周', '这几天', '目前', '现在'];
  final mode = deferMarkers.any(text.contains) ? 'defer' : 'refuse';
  return BoundaryDraft(
    actionKey: action.$2,
    objectKey: objectKey,
    scopeKey: scopeKey,
    mode: mode,
    reasonCode: 'owner_boundary',
    validUntil: mode == 'defer'
        ? (validUntil ??
              (now ?? DateTime.now().toUtc()).add(const Duration(hours: 24)))
        : validUntil,
  );
}

/// AI 明确说不 → 意愿草稿。
BoundaryDraft? extractWillRefusal(
  String text, {
  DateTime? validUntil,
  DateTime? now,
  String objectKey = 'owner',
  String scopeKey = 'owner_private',
}) {
  const refusal = <String>[
    '我不',
    '我不想',
    '我不愿',
    '我不愿意',
    '我不肯',
    '我拒绝',
    '我不能',
    '我做不到',
    '我没法',
    '我没办法',
    '我先不',
    '我暂时不',
    '我现在不',
    '我暂时不能',
    '我目前不',
    '我以后都不',
    '我再也不',
  ];
  if (!refusal.any(text.contains)) return null;
  final action = _boundaryActions.firstWhere(
    (entry) => text.contains(entry.$1),
    orElse: () => ('', ''),
  );
  if (action.$1.isEmpty) return null;
  const deferMarkers = <String>['先不', '暂时不', '现在不', '暂时不能', '目前不'];
  final mode = deferMarkers.any(text.contains) ? 'defer' : 'refuse';
  return BoundaryDraft(
    actionKey: action.$2,
    objectKey: objectKey,
    scopeKey: scopeKey,
    mode: mode,
    reasonCode: 'ai_refusal',
    validUntil: mode == 'defer'
        ? (validUntil ??
              (now ?? DateTime.now().toUtc()).add(const Duration(hours: 24)))
        : validUntil,
  );
}

/// 主人新明确许可（现在可以/这次可以/以后可以/请帮我…）→ 恢复依据。
String? extractReinstatedAction(String text) {
  if (_negationMarkers.any(text.contains) || text.contains('不可以')) return null;
  const permission = <String>['可以', '允许', '请帮我', '帮我', '现在可以', '这次可以', '以后可以'];
  if (!permission.any(text.contains)) return null;
  final action = _boundaryActions.firstWhere(
    (entry) => text.contains(entry.$1),
    orElse: () => ('', ''),
  );
  return action.$1.isEmpty ? null : action.$2;
}

/// AI 明确承诺 → 承诺草稿。
PromiseDraft? extractPromiseDraft(
  String text, {
  required DateTime now,
  DateTime? dueAt,
  int utcOffsetMinutes = 480,
}) {
  if (_negationMarkers.any(text.contains) ||
      _hypotheticalMarkers.any(text.contains) ||
      _tentativeMarkers.any(text.contains) ||
      _ambiguousQuestionMarkers.any(text.contains)) {
    return null;
  }
  const commitment = <String>[
    '我答应你',
    '我保证',
    '我承诺',
    '我一定',
    '我明天',
    '我后天',
    '我下周',
    '我下次',
    '我这次',
    '我现在',
  ];
  if (!commitment.any(text.contains)) return null;
  const actions = <(String, String)>[
    ('提醒', 'timed_reminder'),
    ('读诗', 'read_poem'),
    ('朗读', 'read_poem'),
    ('陪', 'companionship'),
    ('取', 'errand'),
    ('送', 'errand'),
    ('交', 'deadline'),
    ('还', 'errand'),
    ('约', 'meetup'),
    ('面试', 'interview'),
    ('开会', 'meeting'),
    ('复诊', 'medical'),
    ('安排', 'arrange'),
    ('准备', 'arrange'),
    ('给', 'give'),
    ('做', 'do'),
  ];
  final action = actions.firstWhere(
    (entry) => text.contains(entry.$1),
    orElse: () => ('', ''),
  );
  if (action.$1.isEmpty) return null;
  final parsed = dueAt == null
      ? _parseDateTime(text, now, utcOffsetMinutes)
      : null;
  final resolvedDueAt = dueAt ?? parsed?.startsAt;
  if (resolvedDueAt == null) return null;
  return PromiseDraft(actionKey: action.$2, dueAt: resolvedDueAt);
}

// ---------------------------------------------------------------------------
// 键与版本
// ---------------------------------------------------------------------------

/// 边界/意愿同一逻辑条目的 key（action/object/scope 完全相同才互相覆盖）。
String initiativeKey(String actionKey, String objectKey, String scopeKey) =>
    sha256.convert(utf8.encode('$actionKey|$objectKey|$scopeKey')).toString();

/// 承诺候选去重键（owner/ai/topic/contentVersion 相同 → 同一条有效记录）。
String initiativeDedupeKey(
  String ownerId,
  String aiProfileId,
  String topicKey,
  String contentVersion,
) =>
    'orgcand:${sha256.convert(utf8.encode('$ownerId|$aiProfileId|$topicKey|$contentVersion'))}';

/// 承诺 id（由真实消息 id 派生；重复回执/重放不重复建待办）。
String initiativePromiseId(String messageId) =>
    'p:${sha256.convert(utf8.encode(messageId)).toString().substring(0, 16)}';

// ---------------------------------------------------------------------------
// 纯重放
// ---------------------------------------------------------------------------

/// 由 organism 事件重放候选、边界、意愿与承诺（只认最新版本、来源墓碑与授权代次）。
///
/// 撤销/恢复按事件提交序（`seq`）判定：只有发生在条目**之后**的撤销/恢复才失效该
/// 条目；同一 key 后续的新来源版本仍有效，撤回旧来源不误伤新版本。
InitiativeProjection projectInitiative({
  required String ownerId,
  required String aiProfileId,
  required List<OrganismEvent> events,
  required DateTime now,
  required int currentAuthEpoch,
  Set<String> tombstonedSourceKeys = const <String>{},
}) {
  final candidates = <String, InitiativeCandidate>{};
  final candidateStates = <String, String>{};
  final boundaries = <String, BoundaryEntry>{};
  final wills = <String, BoundaryEntry>{};
  final cancelledAtSeq = <String, int>{};
  final supersededCandidates = <String>{};
  final withdrawnCandidates = <String>{};
  final promises = <String, PromiseEntry>{};
  final promiseStates = <String, String>{};

  for (final event in events) {
    if (event.ownerId != ownerId || event.aiProfileId != aiProfileId) continue;
    if (event.audience != 'owner_private') continue;
    if (event.authEpoch != currentAuthEpoch) continue;
    final p = event.payload;
    switch (event.sourceDomain) {
      case 'commitment_candidate':
        final candidateId = p['candidateId'] as String?;
        switch (event.kind) {
          case 'commitment_candidate.proposed':
            if (candidateId == null) continue;
            candidates[candidateId] = InitiativeCandidate(
              id: candidateId,
              contentVersion: p['contentVersion'] as String? ?? '',
              topicKey: p['topicKey'] as String? ?? '',
              actionKey: p['actionKey'] as String? ?? '',
              objectKey: p['objectKey'] as String? ?? 'owner',
              sourceMessageId: p['sourceMessageId'] as String? ?? '',
              sourceMessageRevision: p['sourceMessageRevision'] as int? ?? 1,
              occurredAt:
                  DateTime.tryParse(
                    p['occurredAt'] as String? ?? event.occurredAt,
                  )?.toUtc() ??
                  DateTime.utc(1970),
              dedupeKey: p['dedupeKey'] as String? ?? '',
              state: 'proposed',
            );
            candidateStates[candidateId] = 'proposed';
          case 'commitment_candidate.confirmed':
            if (candidateId == null) continue;
            final current = candidates[candidateId];
            if (current != null &&
                current.contentVersion == p['contentVersion']) {
              candidateStates[candidateId] = 'confirmed';
            }
          case 'commitment_candidate.rejected':
            if (candidateId != null) candidateStates[candidateId] = 'rejected';
          case 'commitment_candidate.superseded':
            final oldId = p['oldCandidateId'] as String? ?? candidateId;
            if (oldId != null) supersededCandidates.add(oldId);
          case 'commitment_candidate.withdrawn':
            final affected =
                (p['affectedCandidates'] as List?)
                    ?.whereType<String>()
                    .toSet() ??
                const <String>{};
            withdrawnCandidates.addAll(affected);
        }
      case 'boundary':
        final key = p['key'] as String?;
        if (key == null) continue;
        if (event.kind == 'boundary.set') {
          boundaries[key] = _entryFromPayload(
            key,
            'boundary',
            p,
            event.sourceRevision,
            event.instanceSeq,
          );
        } else if (event.kind == 'boundary.revoked') {
          cancelledAtSeq[key] = event.instanceSeq;
        }
      case 'will':
        final key = p['key'] as String?;
        if (event.kind == 'will.refused') {
          if (key == null) continue;
          wills[key] = _entryFromPayload(
            key,
            'will',
            p,
            event.sourceRevision,
            event.instanceSeq,
          );
        } else if (event.kind == 'will.reinstated') {
          if (key != null) cancelledAtSeq[key] = event.instanceSeq;
        } else if (event.kind == 'will.promise_made') {
          final promiseId = p['promiseId'] as String?;
          if (promiseId == null) continue;
          promises[promiseId] = PromiseEntry(
            id: promiseId,
            actionKey: p['actionKey'] as String? ?? '',
            objectKey: p['objectKey'] as String? ?? 'owner',
            scopeKey: p['scopeKey'] as String? ?? 'owner_private',
            sourceMessageId: p['sourceMessageId'] as String? ?? '',
            sourceMessageRevision: p['sourceMessageRevision'] as int? ?? 1,
            evidenceLevel: event.evidenceLevel,
            occurredAt:
                DateTime.tryParse(
                  p['occurredAt'] as String? ?? event.occurredAt,
                )?.toUtc() ??
                DateTime.utc(1970),
            dueAt: DateTime.tryParse(p['dueAt'] as String? ?? '')?.toUtc(),
            state: p['initialState'] as String? ?? 'todo',
          );
          promiseStates[promiseId] = p['initialState'] as String? ?? 'todo';
        } else if (event.kind.startsWith('will.promise_')) {
          final promiseId = p['promiseId'] as String?;
          if (promiseId == null) continue;
          promiseStates[promiseId] = event.kind.substring(
            'will.promise_'.length,
          );
        }
    }
  }

  bool sourceTombstoned(String sourceMessageId) =>
      sourceMessageId.isNotEmpty &&
      tombstonedSourceKeys.contains(
        memorySourceTombstoneKey('owner_message', sourceMessageId),
      );

  final candidateList = <InitiativeCandidate>[];
  for (final entry in candidates.entries) {
    final candidate = entry.value;
    var state = candidateStates[candidate.id] ?? 'proposed';
    if (supersededCandidates.contains(candidate.id)) {
      state = 'superseded';
    } else if (withdrawnCandidates.contains(candidate.id) ||
        sourceTombstoned(candidate.sourceMessageId)) {
      state = 'withdrawn';
    } else if (state == 'proposed' &&
        candidate.occurredAt.add(const Duration(days: 7)).isBefore(now)) {
      state = 'expired';
    }
    candidateList.add(candidate.copyWith(state: state));
  }

  List<BoundaryEntry> activeEntries(Map<String, BoundaryEntry> entries) {
    final result = <BoundaryEntry>[];
    for (final entry in entries.entries) {
      final value = entry.value;
      final cancelled = cancelledAtSeq[entry.key];
      if (cancelled != null && cancelled > value.seq) continue;
      if (value.isExpiredAt(now)) continue;
      if (sourceTombstoned(value.sourceMessageId)) continue;
      result.add(value);
    }
    return result;
  }

  final promiseList = <PromiseEntry>[];
  for (final entry in promises.entries) {
    final promise = entry.value;
    if (sourceTombstoned(promise.sourceMessageId)) continue;
    var state = promiseStates[promise.id] ?? promise.state;
    if (state != 'fulfilled' &&
        state != 'failed' &&
        state != 'cancelled' &&
        state != 'unknown') {
      if (promise.dueAt != null && promise.dueAt!.isBefore(now)) {
        state = 'pending_review';
      }
    }
    promiseList.add(promise.copyWith(state: state));
  }

  return InitiativeProjection(
    candidates: candidateList,
    boundaries: activeEntries(boundaries),
    wills: activeEntries(wills),
    promises: promiseList,
  );
}

BoundaryEntry _entryFromPayload(
  String key,
  String kind,
  Map<String, Object?> payload,
  int version,
  int seq,
) => BoundaryEntry(
  key: key,
  kind: kind,
  actionKey: payload['actionKey'] as String? ?? '',
  objectKey: payload['objectKey'] as String? ?? 'owner',
  scopeKey: payload['scopeKey'] as String? ?? 'owner_private',
  mode: payload['mode'] as String? ?? 'refuse',
  reasonCode: payload['reasonCode'] as String? ?? '',
  validFrom:
      DateTime.tryParse(payload['validFrom'] as String? ?? '')?.toUtc() ??
      DateTime.utc(1970),
  validUntil: DateTime.tryParse(
    payload['validUntil'] as String? ?? '',
  )?.toUtc(),
  version: version,
  seq: seq,
  sourceMessageId: payload['sourceMessageId'] as String? ?? '',
  sourceMessageRevision: payload['sourceMessageRevision'] as int? ?? 1,
);

/// 决策：同 action/object/scope 的活跃 refuse > defer > allow；到期只解除该项暂停。
BoundaryDecision decideInitiative({
  required InitiativeProjection projection,
  required String actionKey,
  required String objectKey,
  required String scopeKey,
  required DateTime now,
  bool authorizationActive = true,
}) {
  if (!authorizationActive) {
    return const BoundaryDecision(
      outcome: 'authorization_required',
      reasonCode: 'no_active_grant',
    );
  }
  final matches = <BoundaryEntry>[
    for (final entry in <BoundaryEntry>[
      ...projection.boundaries,
      ...projection.wills,
    ])
      if (entry.actionKey == actionKey &&
          entry.objectKey == objectKey &&
          entry.scopeKey == scopeKey)
        entry,
  ];
  if (matches.isEmpty) {
    return const BoundaryDecision(outcome: 'allow', reasonCode: 'no_boundary');
  }
  for (final entry in matches) {
    if (entry.mode == 'refuse') {
      return BoundaryDecision(
        outcome: 'refuse',
        reasonCode: entry.reasonCode,
        entry: entry,
      );
    }
  }
  for (final entry in matches) {
    if (entry.isDeferAt(now)) {
      return BoundaryDecision(
        outcome: 'defer',
        reasonCode: entry.reasonCode,
        entry: entry,
        deferUntil: entry.validUntil,
      );
    }
  }
  return const BoundaryDecision(
    outcome: 'allow',
    reasonCode: 'boundary_expired_or_cleared',
  );
}

/// 宿主执行决定：拒绝/暂缓真不做、真变短、真不打扰；授权失效同样不执行。
ExecutionDecision enforceInitiative(BoundaryDecision decision) {
  switch (decision.outcome) {
    case 'allow':
      return ExecutionDecision(
        execute: true,
        suppressProactive: false,
        shortenReply: false,
        noDisturb: false,
        reasonCode: decision.reasonCode,
      );
    case 'defer':
      return ExecutionDecision(
        execute: false,
        suppressProactive: false,
        shortenReply: false,
        noDisturb: true,
        reasonCode: decision.reasonCode,
        deferUntil: decision.deferUntil,
      );
    case 'refuse':
      return ExecutionDecision(
        execute: false,
        suppressProactive: true,
        shortenReply: true,
        noDisturb: true,
        reasonCode: decision.reasonCode,
      );
    default:
      return ExecutionDecision(
        execute: false,
        suppressProactive: false,
        shortenReply: false,
        noDisturb: true,
        reasonCode: decision.reasonCode,
      );
  }
}
