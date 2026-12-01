/// CR-04 情绪天气服务契约测试：真实 SQLite、显式时区日界、双方天气、
/// 推断开关、连续低气压关怀闸门、日限额、静默窗、跨 owner 与重启持久化。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/mood/mood_migrations.dart';
import 'package:jingyu_host/src/creative/mood/mood_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

void main() {
  const secret = 'mood-service-test-secret';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late MoodService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ownerAi;
  late AccountId otherAi;
  var nextId = 0;

  MoodService createService() => MoodService(
    database: db,
    cipher: cipher,
    clock: clock,
    newId: () => 'care-${++nextId}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  Future<Result<Map<String, Object?>>> ownerMood({
    String weather = 'rainy',
    String source = 'manual',
    int offset = 480,
  }) => service.recordOwnerMood(
    ownerAccountId: owner.value,
    aiAccountId: ownerAi.value,
    weather: weather,
    source: source,
    utcOffsetMinutes: offset,
  );

  Future<void> recordThreeLowPressureDays() async {
    for (var day = 0; day < 3; day++) {
      if (day > 0) clock.advance(const Duration(days: 1));
      final written = await ownerMood(weather: day == 1 ? 'stormy' : 'rainy');
      expect(written.isOk, isTrue, reason: '${written.failureOrNull}');
    }
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('mood-service-');
    db = await SqliteDatabase.open(
      '${directory.path}/mood.sqlite',
      migrations: [...allMigrations, ...accountsMigrations, moodMigration],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 3));
    // 2026-11-27 10:00 at UTC+08:00.
    clock = FakeClock(DateTime.utc(2026, 11, 27, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value;
    ownerAi = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    final otherToken = (await accounts.login(
      other,
      secret,
      deviceName: 'other device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: other,
      displayName: '别的 AI',
    )).value;
    nextId = 0;
    service = createService();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'manual and life-engine moods share today and survive SQLite restart',
    () async {
      final manual = await ownerMood(weather: 'sunny');
      expect(manual.isOk, isTrue, reason: '${manual.failureOrNull}');
      expect(manual.value['source'], 'manual');
      expect(manual.value['dayKey'], '2026-11-27');

      final ai = await service.recordAiMood(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        weather: 'cloudy',
        utcOffsetMinutes: 480,
      );
      expect(ai.isOk, isTrue, reason: '${ai.failureOrNull}');
      expect(ai.value['source'], 'life_engine');

      final today = await service.getToday(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
      );
      expect(today.isOk, isTrue);
      expect(today.value['enabled'], isTrue);
      expect((today.value['owner']! as Map)['weather'], 'sunny');
      expect((today.value['ai']! as Map)['weather'], 'cloudy');

      // Same composite key is an update, not a duplicate daily entry.
      expect((await ownerMood(weather: 'rainy')).isOk, isTrue);
      expect(await db.query('SELECT * FROM mood_entries'), hasLength(2));
      final applied = await db.query(
        'SELECT version FROM schema_migrations WHERE version=805',
      );
      expect(applied, hasLength(1));

      await db.close();
      db = await SqliteDatabase.open(
        '${directory.path}/mood.sqlite',
        migrations: [...allMigrations, ...accountsMigrations, moodMigration],
      );
      service = createService();
      final restarted = await service.getToday(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
      );
      expect((restarted.value['owner']! as Map)['weather'], 'rainy');
      expect((restarted.value['ai']! as Map)['weather'], 'cloudy');
    },
  );

  test(
    'settings are conservative by default and inferred writes are opt-in',
    () async {
      final initial = await service.getSettings(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
      );
      expect(initial.value, {
        'enabled': true,
        'allowInferred': false,
        'allowCare': false,
      });
      final rejected = await ownerMood(source: 'inferred');
      expect(rejected.failureOrNull!.code, FailureCode.conflict);

      final updated = await service.updateSettings(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        allowInferred: true,
        allowCare: true,
      );
      expect(updated.value, {
        'enabled': true,
        'allowInferred': true,
        'allowCare': true,
      });
      expect((await ownerMood(source: 'inferred')).value['source'], 'inferred');
    },
  );

  test(
    'disable immediately hides weather and rejects every weather/care write',
    () async {
      expect((await ownerMood(weather: 'stormy')).isOk, isTrue);
      final disabled = await service.updateSettings(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        enabled: false,
      );
      expect(disabled.value['enabled'], isFalse);
      final today = await service.getToday(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
      );
      expect(today.value, {
        'enabled': false,
        'dayKey': '2026-11-27',
        'owner': null,
        'ai': null,
      });
      expect((await ownerMood()).failureOrNull!.code, FailureCode.conflict);
      expect(
        (await service.recordAiMood(
          ownerAccountId: owner.value,
          aiAccountId: ownerAi.value,
          weather: 'sunny',
          utcOffsetMinutes: 480,
        )).failureOrNull!.code,
        FailureCode.conflict,
      );
      final care = await service.evaluateCare(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
        quietStartMinute: 0,
        quietEndMinute: 0,
      );
      expect(care.value['allowed'], isFalse);
      expect(care.value['reason'], 'disabled');
    },
  );

  test(
    'care requires three low-pressure days and is limited to one per day',
    () async {
      // Hand-derived dates: 11/27 rainy, 11/28 stormy, 11/29 rainy.
      await recordThreeLowPressureDays();
      await service.updateSettings(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        allowCare: true,
      );
      final allowed = await service.evaluateCare(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
        quietStartMinute: 0,
        quietEndMinute: 0,
      );
      expect(allowed.value['allowed'], isTrue);
      expect(allowed.value['lowPressureDays'], 3);

      final recorded = await service.recordCare(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
        quietStartMinute: 0,
        quietEndMinute: 0,
      );
      expect(recorded.isOk, isTrue, reason: '${recorded.failureOrNull}');
      expect(recorded.value['id'], 'care-1');
      expect(recorded.value['status'], 'intent_recorded');

      final limited = await service.evaluateCare(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
        quietStartMinute: 0,
        quietEndMinute: 0,
      );
      expect(limited.value['allowed'], isFalse);
      expect(limited.value['reason'], 'dailyLimit');
      expect(
        (await service.recordCare(
          ownerAccountId: owner.value,
          aiAccountId: ownerAi.value,
          utcOffsetMinutes: 480,
          quietStartMinute: 0,
          quietEndMinute: 0,
        )).failureOrNull!.code,
        FailureCode.rateLimited,
      );
      expect(await db.query('SELECT * FROM mood_care_events'), hasLength(1));
      final audit = (await db.query(
        "SELECT * FROM audit_log WHERE action='mood.care.record'",
      )).single;
      expect(audit['target_id'], 'care-1');
      expect(jsonDecode(audit['meta']! as String), isEmpty);
    },
  );

  test('a non-low-pressure day breaks the care streak', () async {
    for (final weather in const ['rainy', 'stormy', 'sunny']) {
      expect((await ownerMood(weather: weather)).isOk, isTrue);
      if (weather != 'sunny') clock.advance(const Duration(days: 1));
    }
    await service.updateSettings(
      ownerAccountId: owner.value,
      aiAccountId: ownerAi.value,
      allowCare: true,
    );
    final decision = await service.evaluateCare(
      ownerAccountId: owner.value,
      aiAccountId: ownerAi.value,
      utcOffsetMinutes: 480,
      quietStartMinute: 0,
      quietEndMinute: 0,
    );
    expect(decision.value['allowed'], isFalse);
    expect(decision.value['reason'], 'insufficientStreak');
    expect(await db.query('SELECT * FROM mood_care_events'), isEmpty);
  });

  test(
    'overnight quiet window rejects care and reports its UTC deferral',
    () async {
      await recordThreeLowPressureDays();
      await service.updateSettings(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        allowCare: true,
      );
      // Local 2026-11-29 23:30, inside 23:00-08:00.
      clock.set(DateTime.utc(2026, 11, 29, 15, 30));
      final decision = await service.evaluateCare(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        utcOffsetMinutes: 480,
        quietStartMinute: 23 * 60,
        quietEndMinute: 8 * 60,
      );
      expect(decision.value['allowed'], isFalse);
      expect(decision.value['reason'], 'quietWindow');
      expect(
        DateTime.parse(decision.value['notBefore']! as String).toUtc(),
        DateTime.utc(2026, 11, 30),
      );
      expect(
        (await service.recordCare(
          ownerAccountId: owner.value,
          aiAccountId: ownerAi.value,
          utcOffsetMinutes: 480,
          quietStartMinute: 23 * 60,
          quietEndMinute: 8 * 60,
        )).failureOrNull!.code,
        FailureCode.conflict,
      );
      expect(await db.query('SELECT * FROM mood_care_events'), isEmpty);
    },
  );

  test(
    'day keys use only clock plus explicit offset; ownership and input fail closed',
    () async {
      clock.set(DateTime.utc(2026, 11, 29, 22, 30));
      expect((await ownerMood(offset: 840)).value['dayKey'], '2026-11-30');
      expect((await ownerMood(offset: -720)).value['dayKey'], '2026-11-29');
      for (final result in [
        await ownerMood(weather: 'unknown'),
        await ownerMood(offset: 841),
        await ownerMood(source: 'life_engine'),
      ]) {
        expect(result.failureOrNull!.code, FailureCode.invalidArgument);
      }
      final foreign = await service.getToday(
        ownerAccountId: owner.value,
        aiAccountId: otherAi.value,
        utcOffsetMinutes: 480,
      );
      expect(foreign.failureOrNull!.code, FailureCode.notFound);
      final reverse = await service.getSettings(
        ownerAccountId: other.value,
        aiAccountId: ownerAi.value,
      );
      expect(reverse.failureOrNull!.code, FailureCode.notFound);
    },
  );
}
