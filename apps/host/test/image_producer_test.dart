/// AC-12 生产者服务契约：真实 SQLite、附件/消息/授权链与受保护出站替身。
///
/// 本文件固定场景顺序、每场景每日一次、静默窗/全局停止、主人私聊投递、
/// 日记与朋友圈审批创建；prompt 与密钥不进入返回值或审批载荷。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive_migration.dart';
import 'package:jingyu_host/src/ai/social_level/social_level_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_incoming.dart';
import 'package:jingyu_host/src/composition/generated_image_delivery.dart';
import 'package:jingyu_host/src/composition/image_producer_module.dart';
import 'package:jingyu_host/src/composition/image_producers.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/image_generation.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_image_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

const _owner = 'owner-1';
const _aiAccount = 'ai-account-1';
final _png = <int>[
  0x89,
  0x50,
  0x4e,
  0x47,
  0x0d,
  0x0a,
  0x1a,
  0x0a,
  ...List<int>.filled(28, 0x33),
];
const _forbiddenWords = ['真人', '真实人物', '儿童', '未成年人', '明星', '公众人物', '冒充', '假冒'];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AttachmentService attachments;
  late PrivateConversations direct;
  late AiId ai;
  late SqliteMessageStore store;
  late MessagesModule messagesModule;
  late ImageGenerationService generation;
  late GeneratedImageDeliveryService delivery;
  late ImageProducerService producer;
  final providerPrompts = <String>[];
  final approvalCalls = <Map<String, Object?>>[];
  var providerCalls = 0;
  var nextAttachmentId = 0;

  Future<Result<String>> approve({
    required String ownerAccountId,
    required String aiAccountId,
    required String generationId,
    required String scene,
    required String targetKind,
    String? targetId,
    required String title,
    String? detail,
    Map<String, Object?> payload = const {},
  }) async {
    approvalCalls.add({
      'ownerAccountId': ownerAccountId,
      'aiAccountId': aiAccountId,
      'generationId': generationId,
      'scene': scene,
      'targetKind': targetKind,
      'targetId': targetId,
      'title': title,
      'detail': detail,
      'payload': payload,
    });
    return Ok('approval-${approvalCalls.length}');
  }

  setUp(() async {
    providerCalls = 0;
    providerPrompts.clear();
    approvalCalls.clear();
    nextAttachmentId = 0;
    directory = await Directory.systemTemp.createTemp('image-producer-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
        ...lifeMigrations,
        socialLevelMigration,
        ownerModelProactiveMigration,
        companionMigration,
      ],
    );
    // 生产者防御式读取 M06 既有表；这里直接给出最小列，避免与同伴迁移耦合。
    await db.execute(
      'ALTER TABLE companion_diary_entries ADD COLUMN attachment_id TEXT',
    );
    await db.execute(
      'ALTER TABLE companion_diary_entries ADD COLUMN generation_id TEXT',
    );
    await db.execute('''
CREATE TABLE companion_image_approvals (
  id TEXT PRIMARY KEY NOT NULL,
  owner_account_id TEXT NOT NULL,
  ai_account_id TEXT NOT NULL,
  generation_id TEXT NOT NULL,
  scene TEXT NOT NULL,
  target_kind TEXT NOT NULL,
  target_id TEXT,
  status TEXT NOT NULL,
  expires_at TEXT NOT NULL
)''');
    cipher = AesGcmColumnCipher(List.generate(32, (index) => index + 1));
    clock = FakeClock(DateTime.utc(2026, 12, 7, 0, 30));
    attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
      newId: () {
        nextAttachmentId += 1;
        return 'producer-attachment-$nextAttachmentId';
      },
    );
    direct = PrivateConversations(db: db, clock: clock);
    await db.execute(
      "INSERT INTO account VALUES (?, '小鲸', 'human', 0, 0, 'h', 0, 0)",
      [_owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, '小鲸', 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    ai = (await AiIdentityResolver.forOwner(
      ownerId: _owner,
      db: db,
    ).register(AccountId.parse(_aiAccount))).value.profileId;
    await db.execute(
      'INSERT INTO life_state VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        _owner,
        ai.value,
        clock.now().toUtc().toIso8601String(),
        clock.now().toUtc().toIso8601String(),
        'reading',
        'home',
        80,
        'happy',
        'available',
        70,
      ],
    );

    final guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
    final providers = ProviderRegistry.forOwner(
      ownerId: _owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
    );
    final provider = (await providers.create(
      name: 'images',
      baseUrl: 'https://images.example/v1',
      apiKey: 'fixture-key-1234',
      capabilities: {ProviderCapability.imageGen},
    )).value.id;
    await BindingMatrix.forOwner(_owner, db).set(
      ai,
      ProviderCapability.imageGen,
      providerId: provider,
      model: 'image-model',
    );
    final adapter = OpenAiCompatibleImageAdapter.withRequest((
      method,
      uri, {
      headers = const {},
      body,
    }) async {
      providerCalls++;
      final payload = jsonDecode(utf8.decode(body!)) as Map<String, dynamic>;
      providerPrompts.add(payload['prompt']! as String);
      return Ok(
        GuardedResponse(
          statusCode: 200,
          headers: const {},
          body: utf8.encode(
            jsonEncode({
              'data': [
                {'b64_json': base64Encode(_png), 'mime_type': 'image/png'},
              ],
            }),
          ),
        ),
      );
    });
    generation = ImageGenerationService.forOwner(
      ownerId: _owner,
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      attachments: (
        initiateUpload: attachments.initiateUpload,
        uploadChunk: attachments.uploadChunk,
        completeUpload: attachments.completeUpload,
        abortUpload: attachments.abortUpload,
        deleteAttachment: attachments.deleteAttachment,
        readImageBytes:
            ({
              required String ownerAccountId,
              required String attachmentId,
            }) async => (await attachments.readOwnImageContent(
              ownerAccountId: ownerAccountId,
              attachmentId: attachmentId,
            )).map((content) => (mime: content.mime, bytes: content.bytes)),
      ),
      adapter: adapter,
    );

    final messageGuard = GeneratedImageDeliveryService.guard(
      database: db,
      direct: direct,
      attachments: attachments,
      clock: clock,
    );
    store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
      generatedImageGuard: messageGuard,
    );
    final incoming = OwnerAiDirectIncoming(database: db, messages: store);
    messagesModule = MessagesModule(
      store: store,
      appendIncoming: incoming.append,
      attachments: attachments,
      clock: clock,
    );
    final services = HostServices();
    services.provide<MembershipCheck>(direct, owner: 'social');
    await messagesModule.configure(services);
    delivery = GeneratedImageDeliveryService(
      database: db,
      attachments: attachments,
      direct: direct,
      messages: messagesModule,
      clock: clock,
    );
    producer = ImageProducerService(
      database: db,
      clock: clock,
      generationForOwner: (ownerId) {
        if (ownerId != _owner) {
          throw StateError('test fixture owns only $_owner');
        }
        return generation;
      },
      delivery: delivery,
      approvals: approve,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> enable({
    bool onUserRequest = false,
    bool chatUnprompted = false,
    bool proactiveToOwner = false,
    bool selfieShare = false,
    bool stickerGeneration = false,
    bool diaryIllustration = false,
    bool momentIllustration = false,
    int dailyCap = 20,
  }) async {
    final result = await generation.updateSettings(
      ai,
      imageEnabled: true,
      onUserRequest: onUserRequest,
      chatUnprompted: chatUnprompted,
      proactiveToOwner: proactiveToOwner,
      selfieShare: selfieShare,
      stickerGeneration: stickerGeneration,
      diaryIllustration: diaryIllustration,
      momentIllustration: momentIllustration,
      dailyCap: dailyCap,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<String> openOwnerChat() async {
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final opened = await consent.open(
      ownerId: _owner,
      aiProfileId: ai.value,
      expectedRevision: 0,
    );
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    return opened.value['conversationId']! as String;
  }

  Future<String> writeDiary({
    String id = 'diary-1',
    String day = '2026-12-07',
    String status = 'written',
    String? attachmentId,
  }) async {
    await db.execute(
      '''INSERT INTO companion_diary_entries
(id,ai_account_id,owner_account_id,diary_day,status,content,visibility,created_at,attachment_id)
VALUES(?,?,?,?,?,?,?,?,?)''',
      [
        id,
        _aiAccount,
        _owner,
        day,
        status,
        'encrypted-diary',
        'private',
        clock.now().toUtc().toIso8601String(),
        attachmentId,
      ],
    );
    return id;
  }

  test('disabled image generation produces no provider work', () async {
    await generation.updateSettings(ai, imageEnabled: false, selfieShare: true);
    final result = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value, isEmpty);
    expect(providerCalls, 0);
    expect(await db.query('SELECT * FROM image_generations'), isEmpty);
    expect(approvalCalls, isEmpty);
  });

  test('scenes run once in order and chat scenes deliver to owner', () async {
    await enable(
      chatUnprompted: true,
      proactiveToOwner: true,
      selfieShare: true,
      stickerGeneration: true,
      diaryIllustration: true,
      momentIllustration: true,
    );
    final conversationId = await openOwnerChat();
    await writeDiary();

    final scenes = <String>[];
    for (var i = 0; i < 5; i++) {
      final result = await producer.runForAi(
        ownerId: _owner,
        aiProfileId: ai.value,
      );
      expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      expect(result.value, hasLength(1), reason: '第 ${i + 1} 次 tick');
      scenes.add(result.value.single['scene']! as String);
    }
    expect(scenes, [
      'selfie_share',
      'sticker_generation',
      'chat_unprompted',
      'proactive_to_owner',
      'diary_illustration',
    ]);

    final next = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(next.isOk, isTrue);
    expect(next.value.single['scene'], 'moment_illustration');
    final exhausted = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(exhausted.value, isEmpty);
    expect(providerCalls, 6);
    expect((await db.query('SELECT * FROM messages')), hasLength(4));
    expect(approvalCalls, hasLength(2));

    final rows = await db.query(
      'SELECT request_id,scene,usage_day FROM image_generations ORDER BY created_at',
    );
    expect(rows.map((row) => row['scene']).toList(), [
      'selfie_share',
      'sticker_generation',
      'chat_unprompted',
      'proactive_to_owner',
      'diary_illustration',
      'moment_illustration',
    ]);
    expect(
      rows.map((row) => row['request_id']),
      everyElement(startsWith('producer-')),
    );
    for (final row in rows) {
      expect(row['request_id'], contains('-${row['usage_day']}'));
    }

    for (final prompt in providerPrompts) {
      expect(prompt, contains('小鲸'));
      expect(prompt, contains('插画风格'));
      expect(prompt, contains('非写实摄影'));
      for (final forbidden in _forbiddenWords) {
        expect(prompt, isNot(contains(forbidden)));
      }
    }
    expect(providerPrompts.first, contains('阅读'));
    final conversations = await db.query(
      'SELECT DISTINCT conversation_id FROM messages',
    );
    expect(conversations.single['conversation_id'], conversationId);
    final approvals = approvalCalls.where(
      (call) => call['targetKind'] == 'diary',
    );
    expect(approvals.single['scene'], 'diary_illustration');
    expect(approvals.single['targetId'], 'diary-1');
    expect(approvals.single['title'], '她想给今天的日记配一张图');
    expect(approvals.single['detail'], isNull);
  });

  test('tick emits one scene per AI per round and skips disabled AI', () async {
    await enable(selfieShare: true, stickerGeneration: true);
    await openOwnerChat();

    await producer.tick();
    expect(providerCalls, 1);
    expect(await db.query('SELECT * FROM messages'), hasLength(1));
    await producer.tick();
    expect(providerCalls, 2);
    expect(await db.query('SELECT * FROM messages'), hasLength(2));
    expect(
      (await db.query(
        'SELECT scene FROM image_generations ORDER BY rowid',
      )).map((row) => row['scene']),
      ['selfie_share', 'sticker_generation'],
    );

    await db.execute('UPDATE account SET disabled=1 WHERE id=?', [_aiAccount]);
    await producer.tick();
    expect(providerCalls, 2);
    expect(await db.query('SELECT * FROM image_generations'), hasLength(2));
  });

  test(
    'custom quiet window and owner offset suppress the first tick',
    () async {
      await enable(selfieShare: true);
      await openOwnerChat();
      await db.execute(
        '''INSERT INTO owner_model_proactive
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,quiet_start,
 quiet_end,interval_minutes,observed_through)
VALUES(?,?,?,?,?,?,?,?,?)''',
        [_owner, ai.value, 1, 720, 480, 480, 540, 60, 0],
      );
      clock.set(DateTime.utc(2026, 12, 6, 0, 30)); // 本地 08:30，在自定义窗内

      final result = await producer.runForAi(
        ownerId: _owner,
        aiProfileId: ai.value,
      );
      expect(result.isOk, isTrue);
      expect(result.value, isEmpty);
      expect(providerCalls, 0);

      clock.advance(const Duration(hours: 2)); // 本地 10:30，窗外
      final outside = await producer.runForAi(
        ownerId: _owner,
        aiProfileId: ai.value,
      );
      expect(outside.isOk, isTrue, reason: '${outside.failureOrNull}');
      expect(outside.value.single['scene'], 'selfie_share');
      expect(providerCalls, 1);
    },
  );

  test('owner global stop skips generation until cleared', () async {
    await enable(selfieShare: true);
    await openOwnerChat();
    await db.execute(
      'INSERT INTO owner_model_proactive_stops(owner_id,revision,blocked) '
      'VALUES(?,?,?)',
      [_owner, 1, 1],
    );
    final blocked = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(blocked.isOk, isTrue);
    expect(blocked.value, isEmpty);
    expect(providerCalls, 0);

    await db.execute(
      'UPDATE owner_model_proactive_stops SET revision=revision+1, blocked=0 '
      'WHERE owner_id=?',
      [_owner],
    );
    final cleared = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(cleared.isOk, isTrue, reason: '${cleared.failureOrNull}');
    expect(cleared.value.single['scene'], 'selfie_share');
    expect(providerCalls, 1);
  });

  test('diary scene requires a written unillustrated entry', () async {
    await enable(diaryIllustration: true);
    final skipped = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(skipped.isOk, isTrue);
    expect(skipped.value, isEmpty);
    expect(providerCalls, 0);

    final alreadySet = await writeDiary(
      id: 'diary-illustrated',
      attachmentId: 'existing-attachment',
    );
    final illustrated = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(illustrated.isOk, isTrue);
    expect(illustrated.value, isEmpty);
    expect(providerCalls, 0);

    await db.execute('DELETE FROM companion_diary_entries WHERE id=?', [
      alreadySet,
    ]);
    final entryId = await writeDiary();
    final result = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.single['scene'], 'diary_illustration');
    expect(providerCalls, 1);
    expect(approvalCalls, hasLength(1));
    final call = approvalCalls.single;
    expect(call['targetKind'], 'diary');
    expect(call['targetId'], entryId);
    expect(call['generationId'], isNotEmpty);
    final payload = call['payload']! as Map<String, Object?>;
    expect(payload.keys, ['attachmentId']);
    expect(payload['attachmentId'], isNot('existing-attachment'));

    final repeated = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(repeated.isOk, isTrue);
    expect(repeated.value, isEmpty);
    expect(providerCalls, 1);
    expect(approvalCalls, hasLength(1));
  });

  test('pending diary approval blocks another illustration', () async {
    await enable(diaryIllustration: true);
    final entryId = await writeDiary();
    await db.execute(
      '''INSERT INTO companion_image_approvals
(id,owner_account_id,ai_account_id,generation_id,scene,target_kind,target_id,
 status,expires_at)
VALUES(?,?,?,?,?,?,?,?,?)''',
      [
        'pending-1',
        _owner,
        _aiAccount,
        'existing-generation',
        'diary_illustration',
        'diary',
        entryId,
        'pending',
        '2026-12-14T00:00:00.000Z',
      ],
    );
    final result = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(result.isOk, isTrue);
    expect(result.value, isEmpty);
    expect(providerCalls, 0);
    expect(approvalCalls, isEmpty);
  });

  test('moment scene creates exactly one deterministic approval', () async {
    await enable(momentIllustration: true);
    final result = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.single['scene'], 'moment_illustration');
    expect(result.value.single['status'], 'approval_pending');
    expect(providerCalls, 1);
    expect(approvalCalls, hasLength(1));
    final call = approvalCalls.single;
    expect(call['scene'], 'moment_illustration');
    expect(call['targetKind'], 'moment');
    expect(call['targetId'], isNull);
    expect(call['title'], '她想发一条带配图的朋友圈');
    expect(call['detail'], isNotNull);
    final payload = call['payload']! as Map<String, Object?>;
    expect(payload['text'], call['detail']);
    expect(payload['visibility'], 'friends');
    expect(payload['topics'], <String>[]);
    expect(payload['attachmentId'], isNotEmpty);
    expect((payload['text']! as String).length, lessThanOrEqualTo(500));
    expect(await db.query('SELECT * FROM messages'), isEmpty);

    final repeated = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(repeated.isOk, isTrue);
    expect(repeated.value, isEmpty);
    expect(providerCalls, 1);
    expect(approvalCalls, hasLength(1));
  });

  test('module registers the service and starts its 60s lifecycle', () async {
    final module = ImageProducerModule(producer, enableTimer: false);
    expect(module.name, 'image_producers');
    expect(module.dependsOn, [
      'storage',
      'accounts',
      'models',
      'messages',
      'social',
      'companion',
      'moments',
    ]);
    final services = HostServices();
    await module.configure(services);
    expect(services.get<ImageProducerService>(), same(producer));
    final router = Router();
    module.mount(router);
    await module.start();
    await module.stop();
    expect(providerCalls, 0, reason: 'enableTimer=false 不应立即产生生成');
  });

  test('L0 social level stops proactive image generation', () async {
    await enable(selfieShare: true);
    await openOwnerChat();
    await db.execute(
      'INSERT INTO ai_social_levels(owner_id,ai_profile_id,level,updated_at) '
      'VALUES(?,?,?,?)',
      [_owner, ai.value, 'L0', clock.now().toUtc().toIso8601String()],
    );
    final blocked = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(blocked.isOk, isTrue);
    expect(blocked.value, isEmpty);
    expect(providerCalls, 0);

    await db.execute('UPDATE ai_social_levels SET level=?', ['L1']);
    final allowed = await producer.runForAi(
      ownerId: _owner,
      aiProfileId: ai.value,
    );
    expect(allowed.isOk, isTrue);
    expect(allowed.value.single['scene'], 'selfie_share');
    expect(providerCalls, 1);
  });
}
