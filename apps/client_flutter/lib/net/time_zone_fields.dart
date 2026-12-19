import 'strict_json.dart';

/// R3/T3 时区与本地墙钟字段的共享严格校验。
///
/// 客户端不解析 tzdb、不自行换算 DST：只校验形状并原样展示宿主返回的本地
/// 墙钟、UTC 时刻与偏移（见 R3/T3 口径）。

/// 时区来源：IANA 时区名、仅旧显式偏移、或两者皆缺。
enum TimeZoneSource { iana, legacyOffset, unknown }

TimeZoneSource? readTimeZoneSource(StrictJsonObject fields, String key) =>
    switch (fields.optionalString(key)) {
      null => null,
      'iana' => TimeZoneSource.iana,
      'legacy_offset' => TimeZoneSource.legacyOffset,
      'unknown' => TimeZoneSource.unknown,
      _ => fields.invalid(),
    };

/// 合法 IANA 名的形状校验（宿主仍是权威：未知时区由宿主 400 拒绝）。
bool isValidIanaTimeZoneId(String value) =>
    value.length <= 64 && _ianaPattern.hasMatch(value);

/// 短代码形状（tzdb 版本等）。
bool isValidShortCode(String value) => _shortCodePattern.hasMatch(value);

String? readIanaTimeZoneId(StrictJsonObject fields, String key) {
  final value = fields.optionalString(key);
  if (value == null) return null;
  if (!isValidIanaTimeZoneId(value)) fields.invalid();
  return value;
}

String? readShortCode(StrictJsonObject fields, String key) {
  final value = fields.optionalString(key);
  if (value == null) return null;
  if (!_shortCodePattern.hasMatch(value)) fields.invalid();
  return value;
}

/// `yyyy-MM-dd HH:mm` 本地墙钟（不做时区换算）。
String? readLocalWallClock(StrictJsonObject fields, String key) {
  final value = fields.optionalString(key);
  if (value == null) return null;
  final match = _wallClockPattern.firstMatch(value);
  if (match == null) fields.invalid();
  final hour = int.parse(match.group(4)!);
  final minute = int.parse(match.group(5)!);
  if (hour > 23 || minute > 59 || !_realDay(match)) fields.invalid();
  return value;
}

/// `yyyy-MM-dd` 本地日。
String? readLocalDay(StrictJsonObject fields, String key) {
  final value = fields.optionalString(key);
  if (value == null) return null;
  final match = _localDayPattern.firstMatch(value);
  if (match == null || !_realDay(match)) fields.invalid();
  return value;
}

/// 机器原因码/明细：短、无控制字符。
String? readMachineDetail(StrictJsonObject fields, String key) {
  final value = fields.optionalString(key);
  if (value == null) return null;
  if (value.length > 200 || _controlPattern.hasMatch(value)) fields.invalid();
  return value;
}

final RegExp _ianaPattern = RegExp(
  r'^[A-Za-z][A-Za-z0-9._+-]*(?:/[A-Za-z0-9._+-]+)*$',
);
final RegExp _wallClockPattern = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2})$',
);
final RegExp _localDayPattern = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$');
final RegExp _controlPattern = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');
final RegExp _shortCodePattern = RegExp(r'^[A-Za-z0-9._-]{1,32}$');

bool _realDay(RegExpMatch match) {
  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);
  if (month < 1 || month > 12 || day < 1 || day > 31) return false;
  final probe = DateTime.utc(year, month, day);
  return probe.year == year && probe.month == month && probe.day == day;
}
