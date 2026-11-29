/// 阶段二「记忆与陪伴」模块内部共用的小工具。
///
/// 只放四个子域（关于我、日记、约定、提议收件箱）共享的纯函数与事务辅助：
/// 标识生成、时区/日界换算、静默窗顺延、AI 归属校验、审计写入。业务状态机
/// 保留在各自 service 中，避免把四个域揉成一团。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/database.dart';

/// 审计写入器（宿主默认接 SqliteAuditLog.recordInTransaction）。
typedef CompanionAuditWriter = Future<void> Function(Tx tx, AuditEntry entry);

/// 加密 AAD 前缀，按行绑定 `表名:列名:owner:ai:id`，防止密文被挪行。
String companionAad(String table, String column, List<String> ids) =>
    '$table:$column:${ids.join(':')}';

/// 生成 URL 安全随机标识（24 字节 base64url ≈ 32 字符，符合 validateId）。
String newCompanionId(String kind) {
  final random = Random.secure();
  final raw = base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  return validateId(raw, kind: kind);
}

bool isValidId(String raw, {String kind = 'id'}) {
  try {
    validateId(raw, kind: kind);
    return true;
  } on FormatException {
    return false;
  }
}

/// 人类可读文本的常规清洗：去首尾空白；空串视为 null。
String? cleanText(String? raw) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// 控制字符检查（正文类字段拒绝 NUL 等不可见字符，避免日志/渲染事故）。
bool hasControlCharacters(String value) =>
    RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]').hasMatch(value);

const int minUtcOffsetMinutes = -720;
const int maxUtcOffsetMinutes = 840;

/// 自定义静默窗（本地墙钟分钟）：默认 23:00–08:00。
const int quietStartMinute = 23 * 60;
const int quietEndMinute = 8 * 60;

int localMinutesOf(DateTime utc, int offsetMinutes) {
  final local = utc.toUtc().add(Duration(minutes: offsetMinutes));
  return local.hour * 60 + local.minute;
}

bool inQuietWindow(DateTime utc, int offsetMinutes) {
  final minute = localMinutesOf(utc, offsetMinutes);
  return minute >= quietStartMinute || minute < quietEndMinute;
}

/// 静默窗内的时刻顺延到当天 08:00；窗外原样返回。
DateTime shiftOutOfQuietWindow(DateTime utc, int offsetMinutes) {
  if (!inQuietWindow(utc, offsetMinutes)) return utc.toUtc();
  final local = utc.toUtc().add(Duration(minutes: offsetMinutes));
  final end = DateTime.utc(
    local.year,
    local.month,
    local.day,
    quietEndMinute ~/ 60,
  );
  return end.subtract(Duration(minutes: offsetMinutes));
}

/// 把「本地墙钟」表示的日期时间换算成 UTC 时刻。
DateTime utcFromLocalWall(
  DateTime localWall, {
  required int offsetMinutes,
}) => localWall.subtract(Duration(minutes: offsetMinutes)).toUtc();

/// 某个 UTC 时刻在指定偏移下的本地墙钟。
DateTime localWallOf(DateTime utc, int offsetMinutes) =>
    utc.toUtc().add(Duration(minutes: offsetMinutes));

/// 指定本地偏移下的日界键（YYYY-MM-DD）。
String dayKeyFor(DateTime utc, int offsetMinutes) =>
    dayKey(localWallOf(utc, offsetMinutes));

/// 由 `YYYY-MM-DD` 与本地偏移构造当天 00:00 的 UTC 时刻。
DateTime? dayStartUtc(String day, int offsetMinutes) {
  final match = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(day);
  if (match == null) return null;
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final dayOfMonth = int.parse(match.group(3)!);
  if (month < 1 || month > 12 || dayOfMonth < 1 || dayOfMonth > 31) {
    return null;
  }
  final wall = DateTime.utc(year, month, dayOfMonth);
  if (wall.month != month || wall.day != dayOfMonth) return null;
  return utcFromLocalWall(wall, offsetMinutes: offsetMinutes);
}

/// 前一天/后一天的日界键运算（只做 UTC 日历日平移）。
String shiftDayKey(String day, int delta) {
  final base = DateTime.utc(
    int.parse(day.substring(0, 4)),
    int.parse(day.substring(5, 7)),
    int.parse(day.substring(8, 10)),
  );
  return dayKey(base.add(Duration(days: delta)));
}

/// 判断 [aiAccountId] 是否是 [ownerAccountId] 名下未停用的 AI。
Future<bool> isOwnedAiInTx(
  Tx tx, {
  required String ownerAccountId,
  required String aiAccountId,
}) async {
  final rows = await tx.query(
    '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id = a.id
WHERE a.id = ? AND a.kind = 'ai' AND a.disabled = 0 AND o.operator_id = ?
''',
    [aiAccountId, ownerAccountId],
  );
  return rows.length == 1;
}

/// AI 账号展示名（不存在返回 null）。
Future<String?> aiDisplayNameInTx(Tx tx, String aiAccountId) async {
  final rows = await tx.query(
    "SELECT display_name FROM account WHERE id = ? AND kind = 'ai'",
    [aiAccountId],
  );
  if (rows.isEmpty) return null;
  final name = rows.single['display_name'];
  return name is String && name.trim().isNotEmpty ? name.trim() : null;
}

/// 写入一条审计；未注入审计器时静默跳过（测试/内存装配）。
Future<void> writeCompanionAudit(
  CompanionAuditWriter? writer,
  Tx tx, {
  required DateTime at,
  required String actorId,
  required String action,
  required String targetKind,
  required String targetId,
  Map<String, Object?> meta = const <String, Object?>{},
}) async {
  final write = writer;
  if (write == null) return;
  await write(
    tx,
    AuditEntry(
      at: at,
      actorId: actorId,
      action: action,
      targetKind: targetKind,
      targetId: targetId,
      meta: meta,
    ),
  );
}

/// 把 JSON 对象编码为字符串（用于加密列的明文）。
String encodeJson(Object? value) => jsonEncode(value);

/// 解码加密列中的 JSON 对象；失败返回 null（调用方统一按存储损坏处理）。
Map<String, Object?>? decodeJsonObject(String plaintext) {
  try {
    final value = jsonDecode(plaintext);
    if (value is Map) return value.cast<String, Object?>();
  } on FormatException {
    return null;
  }
  return null;
}

/// 解码加密列中的 JSON 列表；失败返回 null。
List<Object?>? decodeJsonList(String plaintext) {
  try {
    final value = jsonDecode(plaintext);
    if (value is List) return value;
  } on FormatException {
    return null;
  }
  return null;
}