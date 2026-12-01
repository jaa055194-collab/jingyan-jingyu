/// CR-11 语音信箱认证 HTTP 路由测试：真实 AccountsDomain + DbAuthenticator +
/// Router/Pipeline + SQLite/AES；独立挂载模块，不依赖默认宿主装配。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/voicemail/voicemail_migrations.dart';
import 'package:jingyu_host/src/creative/voicemail/voicemail_module.dart';
import 'package:jingyu_host/src/creative/voicemail/voicemail_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

class _FakeTranscriber implements VoicemailTranscriber {
  const _FakeTranscriber();

  @override
  Future<VoicemailTranscription> transcribe({required String audioRef}) async =>
      const VoicemailTranscription(transcript: '路由转写正文', summary: '路由要点摘要');
}

void main() {
  const password = 'voicemail-routes-test-password';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late VoicemailService service;
  late VoicemailModule module;
  late HostServices services;
  late Pipeline pipeline;
  late String ownerToken;
  late String otherToken;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String>? query,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query ?? const {},
    ),
  );

  String aiPath(String aiId) =>
      Routes.voicemails.replaceFirst('{aiId}', Uri.encodeComponent(aiId));
  String messagePath(String messageId) => Routes.voicemail.replaceFirst(
    '{messageId}',
    Uri.encodeComponent(messageId),
  );

  Map<String, Object?> validBody({String? audioRef}) => {
    'audioRef': audioRef ?? 'voice-ok',
    'durationMs': 4200,
    'utcOffsetMinutes': 480,
  };

  Future<Map<String, Object?>> create({
    String? token,
    String? aiId,
    Map<String, Object?>? body,
  }) async {
    final response = await call(
      'POST',
      aiPath(aiId ?? ownerAiId),
      token: token ?? ownerToken,
      body: body ?? validBody(),
    );
    expect(response.status, 200, reason: response.encodeBody());
    return ((response.json! as Map)['voicemail']! as Map)
        .cast<String, Object?>();
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('voicemail-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/voicemail.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        voicemailMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;

    var nextId = 0;
    await db.execute(
      '''
INSERT INTO attachments(
  id,owner_account_id,kind,mime,size,sha256,rel_path,extraction_status,created_at
) VALUES('voice-ok',?,'voice','audio/wav',128,?,?,?,?)
''',
      <Object?>[
        ownerId,
        'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'media/voice-ok.wav',
        'unsupported',
        '2026-11-29T00:00:00.000Z',
      ],
    );
    service = VoicemailService(
      database: db,
      cipher: cipher,
      clock: clock,
      transcriber: const _FakeTranscriber(),
      attachmentExists:
          (tx, {required ownerAccountId, required attachmentId}) async =>
              attachmentId == 'voice-ok',
      newId: () => 'voicemail-${++nextId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
    final authenticate = DbAuthenticator(accounts).call;
    module = VoicemailModule(service: service, authenticate: authenticate);
    services = HostServices();
    await module.configure(services);
    final router = Router();
    module.mount(router);
    pipeline = Pipeline(router: router, authenticate: authenticate);
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner POST, detail GET and list GET expose the real transcription',
    () async {
      expect(module.name, 'voicemail');
      expect(module.dependsOn, ['storage', 'accounts', 'attachments']);
      expect(services.get<VoicemailService>(), same(service));
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=813',
        ),
        hasLength(1),
      );

      final created = await create();
      final id = created['id']! as String;
      expect(id, 'voicemail-1');
      expect(created['direction'], 'ownerToAi');
      expect(created['transcriptStatus'], 'ok');
      expect(created['transcript'], '路由转写正文');
      expect(created['summary'], '路由要点摘要');
      expect(created['audioRef'], 'voice-ok');
      expect(created['playable'], isTrue);

      final detail = await call('GET', messagePath(id), token: ownerToken);
      expect(detail.status, 200, reason: detail.encodeBody());
      expect(detail.headers['Cache-Control'], 'no-store');
      final voicemail = (detail.json! as Map)['voicemail']! as Map;
      expect(voicemail['id'], id);
      expect(voicemail['audioRef'], 'voice-ok');
      expect(voicemail['playable'], isTrue);
      expect(voicemail['transcript'], '路由转写正文');
      expect(voicemail['summary'], '路由要点摘要');

      final listed = await call('GET', aiPath(ownerAiId), token: ownerToken);
      expect(listed.status, 200, reason: listed.encodeBody());
      expect(listed.headers['Cache-Control'], 'no-store');
      expect(listed.json! as List, hasLength(1));
      expect(((listed.json! as List).single as Map)['id'], id);

      final raw = (await db.query('SELECT * FROM voicemail_messages')).single;
      final serialized = jsonEncode(raw);
      expect(serialized, isNot(contains('路由转写正文')));
      expect(serialized, isNot(contains('路由要点摘要')));
    },
  );

  test('anonymous, bad token and mismatched authenticator are 401', () async {
    final created = await create();
    final id = created['id']! as String;
    for (final (method, path, body) in <(String, String, Object?)>[
      ('GET', aiPath(ownerAiId), null),
      ('POST', aiPath(ownerAiId), validBody()),
      ('GET', messagePath(id), null),
    ]) {
      expect((await call(method, path, body: body)).status, 401);
      expect(
        (await call(method, path, token: 'forged', body: body)).status,
        401,
      );
    }

    final forgedRouter = Router();
    VoicemailModule(
      service: service,
      authenticate: (_) async =>
          const Principal(accountId: 'forged', deviceId: 'forged'),
    ).mount(forgedRouter);
    final forgedPipeline = Pipeline(
      router: forgedRouter,
      authenticate: DbAuthenticator(accounts).call,
    );
    final mismatched = await forgedPipeline.handle(
      HostRequest(
        method: 'GET',
        path: aiPath(ownerAiId),
        headers: {'authorization': 'Bearer $ownerToken'},
      ),
    );
    expect(mismatched.status, 401);
  });

  test('cross-owner AI and voicemail detail are invisible as 404', () async {
    final created = await create();
    final id = created['id']! as String;
    expect(
      (await call('GET', aiPath(ownerAiId), token: otherToken)).status,
      404,
    );
    expect((await call('GET', messagePath(id), token: otherToken)).status, 404);
    expect(
      (await call(
        'POST',
        aiPath(otherAiId),
        token: ownerToken,
        body: validBody(),
      )).status,
      404,
    );
    expect(
      (await call(
        'POST',
        aiPath(otherId),
        token: ownerToken,
        body: validBody(),
      )).status,
      404,
    );
    expect(
      (await call('GET', messagePath('missing'), token: ownerToken)).status,
      404,
    );
    expect(await db.query('SELECT * FROM voicemail_messages'), hasLength(1));
  });

  test('strict body whitelist and invalid route inputs return 400', () async {
    final valid = validBody();
    final badBodies = <Object?>[
      null,
      [],
      {},
      {'audioRef': 'voice-ok', 'durationMs': 4200},
      {...valid, 'unknown': 1},
      {...valid, 'direction': 'aiToOwner'},
      {...valid, 'transcript': '伪造正文'},
      {...valid, 'summary': '伪造摘要'},
      {...valid, 'transcriptStatus': 'ok'},
      {...valid, 'createdAt': '2020-01-01T00:00:00Z'},
      {...valid, 'listenedAt': '2020-01-01T00:00:00Z'},
      {...valid, 'dayKey': '2020-01-01'},
      {...valid, 'ownerAccountId': otherId},
      {...valid, 'aiAccountId': otherAiId},
      {...valid, 'audioRef': ''},
      {...valid, 'audioRef': 'bad/id'},
      {...valid, 'audioRef': 7},
      {...valid, 'durationMs': 0},
      {...valid, 'durationMs': -1},
      {...valid, 'durationMs': '4200'},
      {...valid, 'utcOffsetMinutes': -721},
      {...valid, 'utcOffsetMinutes': 841},
      {...valid, 'utcOffsetMinutes': '480'},
    ];
    for (final body in badBodies) {
      final response = await call(
        'POST',
        aiPath(ownerAiId),
        token: ownerToken,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(
      (await call(
        'POST',
        aiPath(ownerAiId),
        token: ownerToken,
        body: validBody(audioRef: 'voice-missing'),
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        aiPath(ownerAiId),
        token: ownerToken,
        body: valid,
        query: const {'debug': '1'},
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        aiPath(ownerAiId),
        token: ownerToken,
        query: const {'owner': 'any'},
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        aiPath(ownerAiId),
        token: ownerToken,
        body: const {},
      )).status,
      400,
    );
    expect(
      (await call('GET', aiPath('bad/id'), token: ownerToken)).status,
      400,
    );
    expect(
      (await call('GET', messagePath('bad/id'), token: ownerToken)).status,
      400,
    );
    expect(
      (await call(
        'GET',
        messagePath('missing'),
        token: ownerToken,
        body: const {},
      )).status,
      400,
    );
    expect(
      (await call(
        'GET',
        messagePath('missing'),
        token: ownerToken,
        query: const {'debug': '1'},
      )).status,
      400,
    );
    expect(await db.query('SELECT * FROM voicemail_messages'), isEmpty);
  });
}
