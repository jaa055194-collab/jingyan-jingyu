/// CR-11 语音信箱 service 契约测试：真实 SQLite + AES-GCM，覆盖本人留言、
/// 转写成功/失败/未配置、AI 静默窗与自然日限额、归属、审计、密文与重启。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/creative_time.dart';
import 'package:jingyu_host/src/creative/voicemail/voicemail_migrations.dart';
import 'package:jingyu_host/src/creative/voicemail/voicemail_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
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

class _FakeTranscriber implements VoicemailTranscriber {
  _FakeTranscriber(this.handler);

  final Future<VoicemailTranscription> Function(String audioRef) handler;

  @override
  Future<VoicemailTranscription> transcribe({required String audioRef}) =>
      handler(audioRef);
}

void main() {
  const password = 'voicemail-service-test-password';
  const transcriptText = '今晚记得带上雨伞，我十点后在车站等你。';
  const summaryText = '带雨伞；十点后车站见';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late VoicemailService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ownerAi;
  late AccountId otherAi;
  var nextId = 0;

  List<Migration> migrations() => [
    ...allMigrations,
    ...accountsMigrations,
    ...messagesMigrations,
    voicemailMigration,
  ];

  VoicemailService makeService({
    VoicemailTranscriber? transcriber,
    bool attachmentValid = true,
    int aiDailyLimit = 1,
  }) => VoicemailService(
    database: db,
    cipher: cipher,
    clock: clock,
    transcriber: transcriber,
    aiDailyLimit: aiDailyLimit,
    attachmentExists:
        (tx, {required ownerAccountId, required attachmentId}) async =>
            attachmentValid,
    newId: () => 'voicemail-${++nextId}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  Future<Map<String, Object?>> leaveOwner({
    String? audioRef,
    int durationMs = 4200,
    int utcOffsetMinutes = 480,
    AccountId? ai,
  }) async {
    final result = await service.leaveFromOwner(
      ownerAccountId: owner.value,
      aiAccountId: (ai ?? ownerAi).value,
      audioRef: audioRef ?? 'voice-ok',
      durationMs: durationMs,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<Result<Map<String, Object?>>> leaveAi({
    AccountId? ai,
    int utcOffsetMinutes = 480,
    SilentWindow quietWindow = const SilentWindow(
      start: LocalTime(22, 0),
      end: LocalTime(8, 0),
    ),
  }) => service.leaveFromAi(
    ownerAccountId: owner.value,
    aiAccountId: (ai ?? ownerAi).value,
    audioRef: 'voice-ok',
    durationMs: 4200,
    utcOffsetMinutes: utcOffsetMinutes,
    quietWindow: quietWindow,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('voicemail-service-');
    db = await SqliteDatabase.open(
      '${directory.path}/voicemail.sqlite',
      migrations: migrations(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    ownerAi = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    final otherToken = (await accounts.login(
      other,
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: other,
      displayName: '别的AI',
    )).value;
    await db.execute(
      '''
INSERT INTO attachments(
  id,owner_account_id,kind,mime,size,sha256,rel_path,extraction_status,created_at
) VALUES('voice-ok',?,'voice','audio/wav',128,?,?,?,?)
''',
      <Object?>[
        owner.value,
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'media/voice-ok.wav',
        'unsupported',
        '2026-11-29T00:00:00.000Z',
      ],
    );
    nextId = 0;
    service = makeService(
      transcriber: _FakeTranscriber(
        (audioRef) async => const VoicemailTranscription(
          transcript: transcriptText,
          summary: summaryText,
        ),
      ),
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner voicemail transcribes, encrypts body fields, lists and opens once',
    () async {
      final created = await leaveOwner();
      expect(created['id'], 'voicemail-1');
      expect(created['direction'], 'ownerToAi');
      expect(created['audioRef'], 'voice-ok');
      expect(created['durationMs'], 4200);
      expect(created['transcriptStatus'], 'ok');
      expect(created['transcript'], transcriptText);
      expect(created['summary'], summaryText);
      expect(created['transcriptError'], isNull);
      expect(created['createdAt'], '2026-11-29T02:00:00.000Z');
      expect(created['listenedAt'], isNull);
      expect(created['playable'], isTrue);

      final raw = (await db.query('SELECT * FROM voicemail_messages')).single;
      expect(raw['transcript'] as String, startsWith('v1:'));
      expect(raw['summary'] as String, startsWith('v1:'));
      expect(raw['transcript'] as String, isNot(contains(transcriptText)));
      expect(raw['summary'] as String, isNot(contains(summaryText)));
      expect(raw['day_key'], '2026-11-29');
      expect(
        cipher
            .decrypt(
              raw['transcript']! as String,
              aad: 'voicemail:transcript:${owner.value}:voicemail-1',
            )
            .value,
        transcriptText,
      );
      expect(
        cipher
            .decrypt(
              raw['transcript']! as String,
              aad: 'voicemail:transcript:${other.value}:voicemail-1',
            )
            .isErr,
        isTrue,
      );

      final detail = await service.get(
        ownerAccountId: owner.value,
        messageId: 'voicemail-1',
      );
      expect(detail.isOk, isTrue, reason: '${detail.failureOrNull}');
      expect(detail.value['transcript'], transcriptText);
      expect(detail.value['summary'], summaryText);
      // owner 是这条 ownerToAi 留言的发送方，读取不记 listenedAt。
      expect(detail.value['listenedAt'], isNull);
      final aiRead = await service.readForAi(
        aiAccountId: ownerAi.value,
        messageId: 'voicemail-1',
      );
      expect(aiRead.isOk, isTrue, reason: '${aiRead.failureOrNull}');
      expect(aiRead.value['listenedAt'], '2026-11-29T02:00:00.000Z');
      clock.advance(const Duration(minutes: 1));
      final reopened = await service.readForAi(
        aiAccountId: ownerAi.value,
        messageId: 'voicemail-1',
      );
      expect(reopened.value['listenedAt'], aiRead.value['listenedAt']);

      final listed = await service.list(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
      );
      expect(listed.isOk, isTrue, reason: '${listed.failureOrNull}');
      expect(listed.value, hasLength(1));
      expect(listed.value.single['id'], 'voicemail-1');
      expect(listed.value.single['transcriptStatus'], 'ok');

      final audit = await db.query('SELECT * FROM audit_log');
      expect(audit, hasLength(1));
      expect(audit.single['action'], 'voicemail.leaveFromOwner');
      expect(audit.single['actor_id'], owner.value);
      expect(audit.single['target_id'], 'voicemail-1');
      expect(audit.single['meta'], '{}');
      final serializedAudit = jsonEncode(audit);
      expect(serializedAudit, isNot(contains(transcriptText)));
      expect(serializedAudit, isNot(contains(summaryText)));
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=813',
        ),
        hasLength(1),
      );
    },
  );

  test(
    'transcriber failure keeps audio playable and body fields null',
    () async {
      service = makeService(
        transcriber: _FakeTranscriber(
          (audioRef) async => throw StateError('fake vendor unavailable'),
        ),
      );
      final created = await leaveOwner();
      expect(created['transcriptStatus'], 'failed');
      expect(created['transcript'], isNull);
      expect(created['summary'], isNull);
      expect(created['transcriptError'], 'Transcriber failed');

      final detail = await service.get(
        ownerAccountId: owner.value,
        messageId: 'voicemail-1',
      );
      expect(detail.isOk, isTrue, reason: '${detail.failureOrNull}');
      expect(detail.value['audioRef'], 'voice-ok');
      expect(detail.value['playable'], isTrue);
      expect(detail.value['transcriptStatus'], 'failed');
      expect(detail.value['transcript'], isNull);
      expect(detail.value['summary'], isNull);
      expect(detail.value['transcriptError'], 'Transcriber failed');
      final raw = (await db.query('SELECT * FROM voicemail_messages')).single;
      expect(raw['transcript'], isNull);
      expect(raw['summary'], isNull);
    },
  );

  test('missing transcriber stays pending without fabricated text', () async {
    service = makeService();
    final created = await leaveOwner();
    expect(created['transcriptStatus'], 'pending');
    expect(created['transcript'], isNull);
    expect(created['summary'], isNull);
    expect(created['transcriptError'], 'Transcriber not configured');
    expect(created['audioRef'], 'voice-ok');
    expect(created['playable'], isTrue);
  });

  test(
    'AI leave is rejected inside quiet window and persists outside',
    () async {
      // 15:00Z +08:00 = 23:00, inside the explicit 22:00-08:00 window.
      clock.set(DateTime.utc(2026, 11, 29, 15));
      final blocked = await leaveAi();
      expect(blocked.isErr, isTrue);
      expect(blocked.failureOrNull!.code, FailureCode.conflict);
      expect(await db.query('SELECT * FROM voicemail_messages'), isEmpty);

      // 02:00Z +08:00 = 10:00, outside the same explicit window.
      clock.set(DateTime.utc(2026, 11, 29, 2));
      final allowed = await leaveAi();
      expect(allowed.isOk, isTrue, reason: '${allowed.failureOrNull}');
      expect(allowed.value['direction'], 'aiToOwner');
      expect(allowed.value['id'], 'voicemail-1');
      expect(allowed.value['playable'], isTrue);
      expect(await db.query('SELECT * FROM voicemail_messages'), hasLength(1));
      final audit = (await db.query('SELECT * FROM audit_log')).single;
      expect(audit['action'], 'voicemail.leaveFromAi');
      expect(audit['actor_id'], ownerAi.value);
      expect(audit['target_id'], 'voicemail-1');
      expect(audit['meta'], '{}');
    },
  );

  test('AI daily cap uses server clock plus explicit local offset', () async {
    // 16:30Z +08:00 is already 2026-11-30 00:30 local time.
    clock.set(DateTime.utc(2026, 11, 29, 16, 30));
    const quietWindow = SilentWindow(
      start: LocalTime(2, 0),
      end: LocalTime(3, 0),
    );
    await leaveOwner();
    final first = await leaveAi(quietWindow: quietWindow);
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    final overLimit = await leaveAi(quietWindow: quietWindow);
    expect(overLimit.isErr, isTrue);
    expect(overLimit.failureOrNull!.code, FailureCode.conflict);
    expect(await db.query('SELECT * FROM voicemail_messages'), hasLength(2));

    clock.advance(const Duration(days: 1));
    final nextDay = await leaveAi(quietWindow: quietWindow);
    expect(nextDay.isOk, isTrue, reason: '${nextDay.failureOrNull}');
    final rows = await db.query(
      'SELECT direction,day_key FROM voicemail_messages ORDER BY rowid',
    );
    expect(rows, [
      {'direction': 'ownerToAi', 'day_key': '2026-11-30'},
      {'direction': 'aiToOwner', 'day_key': '2026-11-30'},
      {'direction': 'aiToOwner', 'day_key': '2026-12-01'},
    ]);
  });

  test(
    'AI and owner writes reject foreign, disabled or missing audio',
    () async {
      final foreignAi = await leaveAi(ai: otherAi);
      expect(foreignAi.failureOrNull!.code, FailureCode.notFound);
      final foreignOwnerTarget = await service.leaveFromOwner(
        ownerAccountId: owner.value,
        aiAccountId: otherAi.value,
        audioRef: 'voice-ok',
        durationMs: 4200,
        utcOffsetMinutes: 480,
      );
      expect(foreignOwnerTarget.failureOrNull!.code, FailureCode.notFound);

      service = makeService(
        attachmentValid: false,
        transcriber: _FakeTranscriber(
          (audioRef) async => const VoicemailTranscription(
            transcript: transcriptText,
            summary: summaryText,
          ),
        ),
      );
      final missingAudio = await service.leaveFromOwner(
        ownerAccountId: owner.value,
        aiAccountId: ownerAi.value,
        audioRef: 'voice-missing',
        durationMs: 4200,
        utcOffsetMinutes: 480,
      );
      expect(missingAudio.failureOrNull!.code, FailureCode.invalidArgument);

      final ownerToken = (await accounts.login(
        owner,
        password,
        deviceName: 'owner device 2',
      )).value.accessToken;
      final session = (await accounts.scope(ownerToken)).value;
      expect((await session.accounts.disable(ownerAi)).isOk, isTrue);
      final disabled = await leaveAi();
      expect(disabled.failureOrNull!.code, FailureCode.notFound);
      expect(await db.query('SELECT * FROM voicemail_messages'), isEmpty);
    },
  );

  test('invalid voicemail arguments are rejected before writing', () async {
    final invalid = await service.leaveFromOwner(
      ownerAccountId: owner.value,
      aiAccountId: ownerAi.value,
      audioRef: 'voice-ok',
      durationMs: 0,
      utcOffsetMinutes: 480,
    );
    expect(invalid.failureOrNull!.code, FailureCode.invalidArgument);
    final badOffset = await leaveAi(utcOffsetMinutes: 841);
    expect(badOffset.failureOrNull!.code, FailureCode.invalidArgument);
    final badId = await service.get(
      ownerAccountId: owner.value,
      messageId: 'bad/id',
    );
    expect(badId.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await db.query('SELECT * FROM voicemail_messages'), isEmpty);
  });

  test('real SQLite restart preserves encrypted transcription', () async {
    await leaveOwner();
    await db.close();
    db = await SqliteDatabase.open(
      '${directory.path}/voicemail.sqlite',
      migrations: migrations(),
    );
    service = makeService();
    final detail = await service.get(
      ownerAccountId: owner.value,
      messageId: 'voicemail-1',
    );
    expect(detail.isOk, isTrue, reason: '${detail.failureOrNull}');
    expect(detail.value['transcriptStatus'], 'ok');
    expect(detail.value['transcript'], transcriptText);
    expect(detail.value['summary'], summaryText);
    expect(detail.value['audioRef'], 'voice-ok');
    expect(await db.integrityCheck(), 'ok');
    // Derived from the applied plan so a new migration (e.g. 1309) cannot
    // silently desynchronize this restart assertion.
    expect(
      await db.schemaVersion(),
      migrations().map((m) => m.version).reduce((a, b) => a > b ? a : b),
    );
  });

  test('deleted attachment downgrades playable but keeps audioRef', () async {
    await leaveOwner();
    await db.execute("DELETE FROM attachments WHERE id='voice-ok'");
    final detail = await service.get(
      ownerAccountId: owner.value,
      messageId: 'voicemail-1',
    );
    expect(detail.isOk, isTrue, reason: '${detail.failureOrNull}');
    expect(detail.value['playable'], isFalse);
    expect(detail.value['audioRef'], 'voice-ok');
    final listed = await service.list(
      ownerAccountId: owner.value,
      aiAccountId: ownerAi.value,
    );
    expect(listed.value.single['playable'], isFalse);
    expect(listed.value.single['audioRef'], 'voice-ok');
  });

  test('owner reading an AI voicemail marks listenedAt exactly once', () async {
    final created = await leaveAi(
      quietWindow: const SilentWindow(
        start: LocalTime(3, 0),
        end: LocalTime(4, 0),
      ),
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final detail = await service.get(
      ownerAccountId: owner.value,
      messageId: 'voicemail-1',
    );
    expect(detail.value['direction'], 'aiToOwner');
    expect(detail.value['listenedAt'], '2026-11-29T02:00:00.000Z');
    clock.advance(const Duration(minutes: 1));
    final reopened = await service.get(
      ownerAccountId: owner.value,
      messageId: 'voicemail-1',
    );
    expect(reopened.value['listenedAt'], '2026-11-29T02:00:00.000Z');
    // AI 不能通过接收方入口读取自己发出的留言。
    final aiRead = await service.readForAi(
      aiAccountId: ownerAi.value,
      messageId: 'voicemail-1',
    );
    expect(aiRead.isErr, isTrue);
    expect(aiRead.failureOrNull?.code, FailureCode.notFound);
  });
}
