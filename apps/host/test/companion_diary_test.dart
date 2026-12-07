/// FR-52 AI 日记服务测试（真实 SQLite + FakeClock + 受控 writer）。
///
/// 覆盖：一次/天、幂等、无素材跳过（AC-07）、额度不足跳过、无效生成跳过、
/// 默认私密、分享提议经统一收件箱审批后才可见（口径 C-3）、开机最多补 1 天、
/// 未配置 writer 时定时心跳不写任何假记录。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';
  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

/// 受控 writer：按脚本返回结果并记录调用次数/日期。
class _FakeWriter {
  _FakeWriter(this.responder);

  final Result<String> Function(String day) responder;
  final List<String> calls = <String>[];

  Future<Result<String>> call({
    required String ownerAccountId,
    required String aiAccountId,
    required String diaryDay,
    required String prompt,
  }) async {
    calls.add(diaryDay);
    return responder(diaryDay);
  }
}

String _longDiary([String suffix = '']) =>
    '今天我坐在窗边听雨，心里很安静。${'我把这句话写得很慢，因为想记住这一刻的光。' * 4}$suffix';

void main() {
  const password = 'companion-diary-test-password';
  late Directory directory;
  late Host host;
  late Database db;
  late ColumnCipher cipher;
  late FakeClock clock;
  late String ownerId;
  late String aiId;
  late AboutMeService aboutMe;

  Future<DiaryService> newDiary(_FakeWriter writer) async => DiaryService(
    database: db,
    cipher: cipher,
    clock: clock,
    writer: writer.call,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  ProposalInboxService newInbox(DiaryService diary) => ProposalInboxService(
    database: db,
    aboutMe: aboutMe,
    diary: diary,
    commitments: host.registry.services.get<CommitmentService>(),
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('companion-diary-');
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2)); // 2026-11-29 10:00 +08
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    cipher = host.registry.services.get<ColumnCipher>();
    aboutMe = host.registry.services.get<AboutMeService>();
    final accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    final session = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value;
    final aiResult = await accounts
        .scope(session.accessToken)
        .then(
          (scope) async => (await scope.value.accounts.createAi(
            operator: AccountId.parse(ownerId),
            displayName: '小鲸',
          )).value,
        );
    aiId = aiResult.value;
    final profile = await aboutMe.save(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      changes: const {'timezoneOffsetMinutes': 480},
    );
    expect(profile.isOk, isTrue);
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  test('written diary stays private until the owner approves the share in the '
      'inbox; duplicate generation is idempotent', () async {
    final writer = _FakeWriter((_) => Ok(_longDiary()));
    final diary = await newDiary(writer);
    final today = currentDayKey(clock, utcOffset: const Duration(minutes: 480));
    final generated = await diary.generateForDay(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      diaryDay: today,
      utcOffsetMinutes: 480,
      automatic: true,
    );
    final entry = (generated.value['entry']! as Map<String, Object?>);
    expect(entry['status'], 'written');
    expect(entry['visible'], false);
    expect(entry['content'], isNull, reason: '私密日记不回正文');
    expect(entry['attachmentId'], isNull);
    expect(entry['generationId'], isNull);
    expect(entry['generated'], isFalse);
    expect(entry['generatedLabel'], isNull);
    expect(writer.calls.length, 1);

    final list = (await diary.list(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
    )).value;
    final listed = (list['items']! as List).single as Map;
    expect(listed['content'], isNull);
    expect(listed['sharePending'], true);

    final inbox = newInbox(diary);
    final items = (await inbox.list(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
    )).value;
    final inboxItem = (items['items']! as List).single as Map<String, Object?>;
    expect(inboxItem['type'], 'diary_share');
    final itemId = inboxItem['itemId']! as String;

    final approved = await inbox.decide(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      itemId: itemId,
      decision: 'approve',
    );
    expect(approved.isOk, isTrue);
    final visible = (await diary.read(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      entryId: entry['id']! as String,
    )).value;
    final visibleEntry = visible['entry']! as Map<String, Object?>;
    expect(visibleEntry['visible'], true);
    expect(visibleEntry['content'], _longDiary());
    final again = await inbox.decide(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      itemId: itemId,
      decision: 'reject',
    );
    expect(again.isErr, isTrue);
    expect(again.failureOrNull!.code, FailureCode.conflict);

    // A second generation for the same owner/AI/day must not call the writer.
    clock.advance(const Duration(hours: 1));
    final duplicate = await diary.generateForDay(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      diaryDay: today,
      utcOffsetMinutes: 480,
    );
    expect(duplicate.isOk, isTrue);
    expect(duplicate.value['duplicate'], true);
    expect(writer.calls.length, 1);
  });

  test(
    'diary illustration is attached once with ownership checks and audit',
    () async {
      final writer = _FakeWriter((_) => Ok(_longDiary()));
      final diary = await newDiary(writer);
      final today = currentDayKey(
        clock,
        utcOffset: const Duration(minutes: 480),
      );
      final generated = await diary.generateForDay(
        ownerAccountId: ownerId,
        aiAccountId: aiId,
        diaryDay: today,
        utcOffsetMinutes: 480,
      );
      final entry = generated.value['entry']! as Map<String, Object?>;
      final entryId = entry['id']! as String;
      Future<void> attachment(String id, String owner) => db.execute(
        'INSERT INTO attachments('
        'id,owner_account_id,conversation_id,kind,mime,size,sha256,rel_path,'
        'width,height,duration_ms,extracted_text,extraction_status,created_at'
        ') VALUES(?,?,NULL,?,?,1,?,?,NULL,NULL,NULL,NULL,?,?)',
        [
          id,
          owner,
          'image',
          'image/png',
          'b' * 64,
          '$owner/$id',
          'unsupported',
          clock.now().toUtc().toIso8601String(),
        ],
      );
      await attachment('att-diary', ownerId);
      await db.execute(
        'INSERT INTO account '
        '(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
        "VALUES('other-owner','Other','human',0,0,'hash',0,0)",
      );
      await attachment('att-other', 'other-owner');
      final attached = await db.transaction(
        (tx) => diary.attachIllustrationInTransaction(
          tx,
          ownerAccountId: ownerId,
          aiAccountId: aiId,
          entryId: entryId,
          generationId: 'gen-diary',
          attachmentId: 'att-diary',
        ),
      );
      expect(attached.isOk, isTrue, reason: '${attached.failureOrNull}');
      final read = await diary.read(
        ownerAccountId: ownerId,
        aiAccountId: aiId,
        entryId: entryId,
      );
      final illustrated = read.value['entry']! as Map<String, Object?>;
      expect(illustrated['attachmentId'], 'att-diary');
      expect(illustrated['generationId'], 'gen-diary');
      expect(illustrated['generated'], isTrue);
      expect(illustrated['generatedLabel'], '生成');
      expect(illustrated['visible'], isFalse, reason: '配图不改变日记分享审批');
      final stored = (await db.query(
        'SELECT attachment_id,generation_id FROM companion_diary_entries WHERE id=?',
        [entryId],
      )).single;
      expect(stored, {
        'attachment_id': 'att-diary',
        'generation_id': 'gen-diary',
      });
      expect(
        (await db.transaction(
          (tx) => diary.attachIllustrationInTransaction(
            tx,
            ownerAccountId: ownerId,
            aiAccountId: aiId,
            entryId: entryId,
            generationId: 'gen-diary-2',
            attachmentId: 'att-diary',
          ),
        )).failureOrNull?.code,
        FailureCode.conflict,
      );
      expect(
        (await db.transaction(
          (tx) => diary.attachIllustrationInTransaction(
            tx,
            ownerAccountId: 'other-owner',
            aiAccountId: aiId,
            entryId: entryId,
            generationId: 'gen-other',
            attachmentId: 'att-other',
          ),
        )).failureOrNull?.code,
        FailureCode.notFound,
      );
      final audits = await db.query(
        "SELECT action FROM audit_log WHERE action='diary.illustration'",
      );
      expect(audits, hasLength(1));
    },
  );

  test('no-material day records skipped_reason without inventing a diary '
      '(AC-07)', () async {
    final writer = _FakeWriter((_) => const Ok('SKIP'));
    final diary = await newDiary(writer);
    final today = currentDayKey(clock, utcOffset: const Duration(minutes: 480));
    final generated = await diary.generateForDay(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      diaryDay: today,
      utcOffsetMinutes: 480,
      automatic: true,
    );
    expect(generated.isOk, isTrue);
    final entry = generated.value['entry']! as Map<String, Object?>;
    expect(entry['status'], 'skipped');
    expect(entry['skippedReason'], 'no_material');
    expect(entry['content'], isNull);
    final inbox = newInbox(diary);
    final items = (await inbox.list(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
    )).value;
    expect((items['items']! as List), isEmpty, reason: '跳过没有可分享内容');
  });

  test('budget exhaustion and malformed generations are recorded as skipped '
      'and are not retried the same day', () async {
    final exhausted = _FakeWriter(
      (_) => err(FailureCode.budgetExhausted, 'B0 exhausted'),
    );
    final diary = await newDiary(exhausted);
    final today = currentDayKey(clock, utcOffset: const Duration(minutes: 480));
    final generated = await diary.generateForDay(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      diaryDay: today,
      utcOffsetMinutes: 480,
      automatic: true,
    );
    expect(generated.isOk, isTrue);
    expect(
      (generated.value['entry']! as Map<String, Object?>)['skippedReason'],
      'budget_exhausted',
    );
    expect(exhausted.calls.length, 1);

    final invalidWriter = _FakeWriter((_) => const Ok('太短'));
    final invalid = await newDiary(invalidWriter);
    clock.set(DateTime.utc(2026, 11, 30, 16)); // 次日 00:00 +08
    final tomorrow = currentDayKey(
      clock,
      utcOffset: const Duration(minutes: 480),
    );
    final second = await invalid.generateForDay(
      ownerAccountId: ownerId,
      aiAccountId: aiId,
      diaryDay: tomorrow,
      utcOffsetMinutes: 480,
      automatic: true,
    );
    expect(
      (second.value['entry']! as Map<String, Object?>)['skippedReason'],
      'invalid_generation',
    );
  });

  test(
    'timer writes after 23:30 and backfills at most one missing day',
    () async {
      final writer = _FakeWriter((_) => Ok(_longDiary()));
      final diary = await newDiary(writer);

      // 10:00 开机：只补昨天 1 天，不补更早，也不提前写今天。
      await diary.tick();
      expect(writer.calls, ['2026-11-28']);
      var days = await db.query(
        'SELECT diary_day FROM companion_diary_entries ORDER BY diary_day',
      );
      expect([for (final row in days) row['diary_day']], ['2026-11-28']);

      // 再 tick 不会重复补写。
      await diary.tick();
      expect(writer.calls.length, 1);

      // 当天 23:40：写当天，不补。
      clock.set(DateTime.utc(2026, 11, 29, 15, 40));
      await diary.tick();
      expect(writer.calls.last, '2026-11-29');
      expect(writer.calls.length, 2);

      // 停机 3 天后 10:00 开机：最多补 1 天（12-01），更早的 11-30 不补。
      clock.set(DateTime.utc(2026, 12, 2, 2));
      await diary.tick();
      expect(writer.calls.last, '2026-12-01');
      expect(writer.calls.length, 3);
      days = await db.query(
        'SELECT diary_day FROM companion_diary_entries ORDER BY diary_day',
      );
      final recorded = [for (final row in days) row['diary_day']];
      expect(recorded, contains('2026-12-01'));
      expect(recorded, isNot(contains('2026-11-30')));
      expect(recorded, isNot(contains('2026-12-02')));
    },
  );

  test(
    'timer is inert without a configured writer (no fabricated entries)',
    () async {
      final inert = DiaryService(
        database: db,
        cipher: cipher,
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
      );
      await inert.tick();
      final rows = await db.query('SELECT id FROM companion_diary_entries');
      expect(rows, isEmpty);
    },
  );

  test(
    'one writer result cannot be fetched as plaintext from the disk file',
    () async {
      final marker = '这是只能存在于加密列里的日记正文-4b8e';
      final writer = _FakeWriter((_) => Ok('$marker${_longDiary()}'));
      final diary = await newDiary(writer);
      final today = currentDayKey(
        clock,
        utcOffset: const Duration(minutes: 480),
      );
      await diary.generateForDay(
        ownerAccountId: ownerId,
        aiAccountId: aiId,
        diaryDay: today,
        utcOffsetMinutes: 480,
      );
      final bytes = File('${directory.path}/host.sqlite').readAsBytesSync();
      final needle = utf8.encode(marker);
      var found = false;
      for (var i = 0; i + needle.length <= bytes.length; i++) {
        var match = true;
        for (var j = 0; j < needle.length; j++) {
          if (bytes[i + j] != needle[j]) {
            match = false;
            break;
          }
        }
        if (match) {
          found = true;
          break;
        }
      }
      expect(found, isFalse);
    },
  );
}
