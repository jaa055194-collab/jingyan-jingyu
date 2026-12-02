/// CR-04 情绪天气宿主权威服务。
///
/// 只保存双方天气、来源与关怀意图事件，不生成或发送任何消息。AI 天气仅由
/// [recordAiMood] 接收可信生活引擎写入；宿主当前没有生活引擎装配，绝不伪造
/// 自动天气。聊天情绪推断也只提供显式写入口，不实现文本分析。
///
/// 关怀是连续三天 owner 为 rainy/stormy + 每自然日一次 + 静默窗 + 双开关的
/// 纯闸门。[recordCare] 只记录获准意图；生产触发链、文案生成和实际发消息均
/// 尚未装配，是后续模块必须显式接入的缺口。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../creative_time.dart';

/// 情绪天气与关怀意图的持久化服务。
final class MoodService {
  MoodService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
  }) : _database = database,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit {
    // 与其他 creative 服务保持统一的构造装配；本片没有自由正文字段，
    // 天气/来源是可查询枚举，因此不使用 cipher 做无意义的状态加密。
  }

  final Database _database;
  final Clock clock;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  /// 默认开启卡片本身，让手选天气无需先配置；推断与关怀涉及额外数据使用/
  /// 主动行为，默认均关闭，必须由 owner 明确开启。
  static const bool defaultEnabled = true;
  static const bool defaultAllowInferred = false;
  static const bool defaultAllowCare = false;

  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;
  static const int requiredLowPressureDays = 3;
  static const Set<String> weatherKinds = <String>{
    'sunny',
    'cloudy',
    'rainy',
    'stormy',
    'snowy',
    'windy',
  };
  static const Set<String> lowPressureWeather = <String>{'rainy', 'stormy'};

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  static bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  static bool _validOffset(int offset) =>
      offset >= minUtcOffsetMinutes && offset <= maxUtcOffsetMinutes;

  static bool _validQuiet(int start, int end) =>
      start >= 0 && start <= 1439 && end >= 0 && end <= 1439;

  static String _dayKey(DateTime now, int offset) =>
      dayKey(now.toUtc().add(Duration(minutes: offset)));

  static String _shiftDay(String day, int delta) {
    final parts = day.split('-');
    final value = DateTime.utc(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    ).add(Duration(days: delta));
    return dayKey(value);
  }

  Future<bool> _ensureOwned(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    final rows = await tx.query(
      '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE a.id=? AND a.kind='ai' AND a.disabled=0
''',
      [ownerAccountId, aiAccountId],
    );
    return rows.isNotEmpty;
  }

  Map<String, Object?> _settingsFromRow(Map<String, Object?>? row) =>
      <String, Object?>{
        'enabled': row == null ? defaultEnabled : row['enabled'] == 1,
        'allowInferred': row == null
            ? defaultAllowInferred
            : row['allow_inferred'] == 1,
        'allowCare': row == null ? defaultAllowCare : row['allow_care'] == 1,
      };

  Future<Map<String, Object?>> _settingsInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
  ) async {
    final rows = await tx.query(
      'SELECT * FROM mood_settings WHERE owner_account_id=? AND ai_account_id=?',
      [ownerAccountId, aiAccountId],
    );
    return _settingsFromRow(rows.isEmpty ? null : rows.single);
  }

  /// 读取本人与自己 AI 的设置；未配置时返回上述保守默认值。
  Future<Result<Map<String, Object?>>> getSettings({
    required String ownerAccountId,
    required String aiAccountId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(aiAccountId)) {
      return err(FailureCode.invalidArgument, 'Invalid mood settings input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      return Ok(await _settingsInTx(tx, ownerAccountId, aiAccountId));
    });
  }

  /// 部分更新设置；省略字段保持现值。设置路由本身始终可用，因而可重新开启。
  Future<Result<Map<String, Object?>>> updateSettings({
    required String ownerAccountId,
    required String aiAccountId,
    bool? enabled,
    bool? allowInferred,
    bool? allowCare,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        (enabled == null && allowInferred == null && allowCare == null)) {
      return err(FailureCode.invalidArgument, 'Invalid mood settings input');
    }
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      final current = await _settingsInTx(tx, ownerAccountId, aiAccountId);
      final next = <String, Object?>{
        'enabled': enabled ?? current['enabled'],
        'allowInferred': allowInferred ?? current['allowInferred'],
        'allowCare': allowCare ?? current['allowCare'],
      };
      await tx.execute(
        '''
INSERT INTO mood_settings
(owner_account_id,ai_account_id,enabled,allow_inferred,allow_care,updated_at)
VALUES(?,?,?,?,?,?)
ON CONFLICT(owner_account_id,ai_account_id) DO UPDATE SET
 enabled=excluded.enabled,allow_inferred=excluded.allow_inferred,
 allow_care=excluded.allow_care,updated_at=excluded.updated_at
''',
        [
          ownerAccountId,
          aiAccountId,
          next['enabled'] == true ? 1 : 0,
          next['allowInferred'] == true ? 1 : 0,
          next['allowCare'] == true ? 1 : 0,
          clock.now().toUtc().toIso8601String(),
        ],
      );
      return Ok(next);
    });
  }

  /// 双方今日天气。关闭后明确返回 enabled=false，且两个天气位均为 null。
  Future<Result<Map<String, Object?>>> getToday({
    required String ownerAccountId,
    required String aiAccountId,
    required int utcOffsetMinutes,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validOffset(utcOffsetMinutes)) {
      return err(FailureCode.invalidArgument, 'Invalid mood today input');
    }
    final now = clock.now().toUtc();
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      return Ok(
        await _todayInTx(
          tx,
          ownerAccountId,
          aiAccountId,
          now,
          utcOffsetMinutes,
        ),
      );
    });
  }

  Future<Map<String, Object?>> _todayInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    DateTime now,
    int utcOffsetMinutes,
  ) async {
    final settings = await _settingsInTx(tx, ownerAccountId, aiAccountId);
    final day = _dayKey(now, utcOffsetMinutes);
    if (settings['enabled'] != true) {
      return <String, Object?>{
        'enabled': false,
        'dayKey': day,
        'owner': null,
        'ai': null,
      };
    }
    final rows = await tx.query(
      '''
SELECT * FROM mood_entries
WHERE owner_account_id=? AND ai_account_id=? AND day_key=?
''',
      [ownerAccountId, aiAccountId, day],
    );
    final bySubject = <String, Map<String, Object?>>{
      for (final row in rows) row['subject']! as String: _entryView(row),
    };
    return <String, Object?>{
      'enabled': true,
      'dayKey': day,
      'owner': bySubject['owner'],
      'ai': bySubject['ai'],
    };
  }

  /// owner 手选或外部已完成的当日聊天推断。HTTP 路由只传 manual；
  /// inferred 只有 allowInferred=true 时才接受。
  Future<Result<Map<String, Object?>>> recordOwnerMood({
    required String ownerAccountId,
    required String aiAccountId,
    required String weather,
    String source = 'manual',
    required int utcOffsetMinutes,
  }) => _recordMood(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    subject: 'owner',
    weather: weather,
    source: source,
    utcOffsetMinutes: utcOffsetMinutes,
  );

  /// 可信生活引擎写入口。宿主没有生产生活引擎或自动调用方。
  Future<Result<Map<String, Object?>>> recordAiMood({
    required String ownerAccountId,
    required String aiAccountId,
    required String weather,
    required int utcOffsetMinutes,
  }) => _recordMood(
    ownerAccountId: ownerAccountId,
    aiAccountId: aiAccountId,
    subject: 'ai',
    weather: weather,
    source: 'life_engine',
    utcOffsetMinutes: utcOffsetMinutes,
  );

  Future<Result<Map<String, Object?>>> _recordMood({
    required String ownerAccountId,
    required String aiAccountId,
    required String subject,
    required String weather,
    required String source,
    required int utcOffsetMinutes,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !weatherKinds.contains(weather) ||
        !_validOffset(utcOffsetMinutes) ||
        (subject == 'owner' && source != 'manual' && source != 'inferred') ||
        (subject == 'ai' && source != 'life_engine')) {
      return err(FailureCode.invalidArgument, 'Invalid mood input');
    }
    final now = clock.now().toUtc();
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      final settings = await _settingsInTx(tx, ownerAccountId, aiAccountId);
      if (settings['enabled'] != true) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'Mood weather is disabled',
        );
      }
      if (source == 'inferred' && settings['allowInferred'] != true) {
        return err<Map<String, Object?>>(
          FailureCode.conflict,
          'Inferred mood is disabled',
        );
      }
      final day = _dayKey(now, utcOffsetMinutes);
      final at = now.toIso8601String();
      await tx.execute(
        '''
INSERT INTO mood_entries
(owner_account_id,ai_account_id,day_key,subject,weather,source,updated_at)
VALUES(?,?,?,?,?,?,?)
ON CONFLICT(owner_account_id,ai_account_id,day_key,subject) DO UPDATE SET
 weather=excluded.weather,source=excluded.source,updated_at=excluded.updated_at
''',
        [ownerAccountId, aiAccountId, day, subject, weather, source, at],
      );
      final row = (await tx.query(
        '''
SELECT * FROM mood_entries WHERE owner_account_id=? AND ai_account_id=?
AND day_key=? AND subject=?
''',
        [ownerAccountId, aiAccountId, day, subject],
      )).single;
      return Ok(_entryView(row));
    });
  }

  Map<String, Object?> _entryView(Map<String, Object?> row) =>
      <String, Object?>{
        'subject': row['subject'],
        'weather': row['weather'],
        'source': row['source'],
        'dayKey': row['day_key'],
        'updatedAt': row['updated_at'],
      };

  /// 纯关怀闸门，不写事件、不调用消息服务。静默窗起止相同时代表无窗口。
  Future<Result<Map<String, Object?>>> evaluateCare({
    required String ownerAccountId,
    required String aiAccountId,
    required int utcOffsetMinutes,
    required int quietStartMinute,
    required int quietEndMinute,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validOffset(utcOffsetMinutes) ||
        !_validQuiet(quietStartMinute, quietEndMinute)) {
      return err(FailureCode.invalidArgument, 'Invalid mood care input');
    }
    final now = clock.now().toUtc();
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      return Ok(
        await _evaluateCareInTx(
          tx,
          ownerAccountId,
          aiAccountId,
          now,
          utcOffsetMinutes,
          quietStartMinute,
          quietEndMinute,
        ),
      );
    });
  }

  Future<Map<String, Object?>> _evaluateCareInTx(
    Tx tx,
    String ownerAccountId,
    String aiAccountId,
    DateTime now,
    int utcOffsetMinutes,
    int quietStartMinute,
    int quietEndMinute,
  ) async {
    final day = _dayKey(now, utcOffsetMinutes);
    Map<String, Object?> decision(
      bool allowed,
      String? reason, {
      int lowPressureDays = 0,
      String? notBefore,
    }) => <String, Object?>{
      'allowed': allowed,
      'reason': reason,
      'dayKey': day,
      'lowPressureDays': lowPressureDays,
      'notBefore': notBefore,
    };

    final settings = await _settingsInTx(tx, ownerAccountId, aiAccountId);
    if (settings['enabled'] != true) return decision(false, 'disabled');
    if (settings['allowCare'] != true) return decision(false, 'careDisabled');
    final existing = await tx.query(
      'SELECT id FROM mood_care_events WHERE owner_account_id=? '
      'AND ai_account_id=? AND day_key=?',
      [ownerAccountId, aiAccountId, day],
    );
    if (existing.isNotEmpty) return decision(false, 'dailyLimit');

    final days = List<String>.generate(
      requiredLowPressureDays,
      (index) => _shiftDay(day, -index),
    );
    final placeholders = List<String>.filled(days.length, '?').join(',');
    final rows = await tx.query(
      '''
SELECT day_key,weather FROM mood_entries
WHERE owner_account_id=? AND ai_account_id=? AND subject='owner'
AND day_key IN ($placeholders)
''',
      [ownerAccountId, aiAccountId, ...days],
    );
    final weatherByDay = <String, String>{
      for (final row in rows)
        row['day_key']! as String: row['weather']! as String,
    };
    var streak = 0;
    for (final value in days) {
      final weather = weatherByDay[value];
      if (weather == null || !lowPressureWeather.contains(weather)) break;
      streak++;
    }
    if (streak < requiredLowPressureDays) {
      return decision(false, 'insufficientStreak', lowPressureDays: streak);
    }

    final zone = UserTimeZone(Duration(minutes: utcOffsetMinutes));
    final wall = zone.toLocalWall(now);
    final quiet = SilentWindow(
      start: LocalTime(quietStartMinute ~/ 60, quietStartMinute % 60),
      end: LocalTime(quietEndMinute ~/ 60, quietEndMinute % 60),
    );
    if (quiet.containsWall(wall)) {
      return decision(
        false,
        'quietWindow',
        lowPressureDays: streak,
        notBefore: zone.toInstant(quiet.deferToEnd(wall)).toIso8601String(),
      );
    }
    return decision(true, null, lowPressureDays: streak);
  }

  /// 在同一事务重评并记录关怀意图；不发送消息。审计 meta 永远为空。
  Future<Result<Map<String, Object?>>> recordCare({
    required String ownerAccountId,
    required String aiAccountId,
    required int utcOffsetMinutes,
    required int quietStartMinute,
    required int quietEndMinute,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(aiAccountId) ||
        !_validOffset(utcOffsetMinutes) ||
        !_validQuiet(quietStartMinute, quietEndMinute)) {
      return err(FailureCode.invalidArgument, 'Invalid mood care input');
    }
    final now = clock.now().toUtc();
    return _database.transaction((tx) async {
      if (!await _ensureOwned(tx, ownerAccountId, aiAccountId)) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'AI not found');
      }
      final decision = await _evaluateCareInTx(
        tx,
        ownerAccountId,
        aiAccountId,
        now,
        utcOffsetMinutes,
        quietStartMinute,
        quietEndMinute,
      );
      if (decision['allowed'] != true) {
        final code = decision['reason'] == 'dailyLimit'
            ? FailureCode.rateLimited
            : FailureCode.conflict;
        return err<Map<String, Object?>>(code, 'Mood care is not allowed');
      }
      final String id;
      try {
        id = validateId(_newId(), kind: 'mood_care');
      } on FormatException {
        return err(FailureCode.invalidArgument, 'Invalid generated care id');
      }
      await tx.execute(
        '''
INSERT INTO mood_care_events
(id,owner_account_id,ai_account_id,day_key,created_at) VALUES(?,?,?,?,?)
''',
        [
          id,
          ownerAccountId,
          aiAccountId,
          decision['dayKey'],
          now.toIso8601String(),
        ],
      );
      await _audit(tx, actorId: aiAccountId, id: id, now: now);
      return Ok(<String, Object?>{
        'id': id,
        'dayKey': decision['dayKey'],
        'status': 'intent_recorded',
        'recordedAt': now.toIso8601String(),
      });
    });
  }

  Future<void> _audit(
    Tx tx, {
    required String actorId,
    required String id,
    required DateTime now,
  }) async {
    final writer = _writeAudit;
    if (writer == null) return;
    await writer(
      tx,
      AuditEntry(
        at: now,
        actorId: actorId,
        action: 'mood.care.record',
        targetKind: 'mood_care',
        targetId: id,
        meta: const <String, Object?>{},
      ),
    );
  }
}
