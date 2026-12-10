/// 陪伴域生产装配端口测试（日记 writer，FR-52 / B0）。
///
/// 照 composition/media_ports_test.dart 与 model_runtime_test.dart 的黄金
/// 模板：真实 SQLite（provider 注册表 + 绑定矩阵 + 预算 + 用量账本 + 日记表
/// + 生活事件 + 私聊消息）与假 HTTP transport，验证日记 writer 真的把 B0
/// chat 绑定接到厂商请求，素材只含标签/计数不含聊天正文，且未绑定/未配置
/// 预算/超支/无素材都诚实跳过，绝不伪造日记。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/composition/companion_ports.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/model_runtime.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/guarded_http.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'alice';
const _aiAccount = 'ai-account';
final _ai = AiId.parse('profile');
const _day = '2026-11-29';
const _diaryText = '今天我给窗台的桂花浇了水，叶子亮亮的。我心里很安静，想把这份安静记下来。';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late UrlGuard guard;
  late String providerId;
  late int calls;
  late List<Map<String, Object?>> sentMessages;
  late ModelRuntime runtime;

  final adapter = OpenAiCompatibleChatAdapter.withRequest((
    method,
    uri, {
    headers = const {},
    body,
  }) async {
    calls++;
    final payload = jsonDecode(utf8.decode(body!)) as Map<String, Object?>;
    sentMessages = (payload['messages'] as List).cast<Map<String, Object?>>();
    return Ok(
      GuardedResponse(
        statusCode: 200,
        headers: const {},
        body: utf8.encode(
          jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': _diaryText},
              },
            ],
            'usage': {
              'prompt_tokens': 30,
              'completion_tokens': 40,
              'total_tokens': 70,
            },
          }),
        ),
      ),
    );
  });

  setUp(() async {
    calls = 0;
    sentMessages = [];
    directory = await Directory.systemTemp.createTemp('companion-ports-');
    db = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
        ...usageMigrations,
        budgetTimezoneMigration,
        companionMigration,
        companionDiaryIllustrationMigration,
        ...lifeMigrations,
        ...messagesMigrations,
        privateConversationMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2)); // 10:00 +08
    guard = UrlGuard(resolver: (_) async => [InternetAddress('8.8.8.8')]);
    await db.execute(
      "INSERT INTO account VALUES ('$_owner', 'Alice', 'human', 0, 0, 'hash', 0, 0)",
    );
    await db.execute(
      "INSERT INTO account VALUES ('$_aiAccount', '小鲸', 'ai', 0, 0, NULL, 0, 0)",
    );
    await db.execute(
      "INSERT INTO ai_operator VALUES ('$_aiAccount', '$_owner')",
    );
    await db.execute(
      "INSERT INTO ai_profile VALUES ('profile', '$_aiAccount')",
    );
    providerId =
        (await ProviderRegistry.forOwner(
              ownerId: _owner,
              db: db,
              cipher: cipher,
              urlGuard: guard,
              clock: clock,
            ).create(
              name: 'Chat',
              baseUrl: 'https://models.example/v1',
              apiKey: 'diary-test-key',
              capabilities: {ProviderCapability.chat},
            ))
            .value
            .id;
    expect(
      (await BindingMatrix.forOwner(_owner, db).set(
        _ai,
        ProviderCapability.chat,
        providerId: providerId,
        model: 'chat-model',
      )).isOk,
      isTrue,
    );
    runtime = ModelRuntime(
      db: db,
      cipher: cipher,
      urlGuard: guard,
      clock: clock,
      adapter: adapter,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  Future<void> configureBudget({int b0 = 500}) async {
    final result =
        await BudgetConfiguration.forOwner(
          ownerId: _owner,
          db: db,
          clock: clock,
        ).configure(
          _ai,
          UsageBudget(
            dailyTokens: 1000,
            layerLimits: {
              for (final layer in BudgetLayer.values)
                layer: layer == BudgetLayer.b0Life ? b0 : 0,
            },
            capabilityLimits: {
              for (final cap in ProviderCapability.values)
                cap: cap == ProviderCapability.chat ? 1000 : 0,
            },
          ),
          offsetMinutes: 480,
        );
    expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
  }

  Future<void> seedActivity() async {
    await db.execute(
      '''
INSERT INTO activity_log
(id, owner_id, ai_profile_id, kind, at, activity, location, energy, mood,
 presence, focus)
VALUES ('act-1', ?, 'profile', 'activity', '2026-11-29T01:00:00.000Z',
        'wateringPlants', 'home', 80, 'happy', 'available', 60)
''',
      [_owner],
    );
  }

  Future<void> seedMessage() async {
    await db.execute(
      "INSERT INTO direct_conversations VALUES ('direct-1', '$_aiAccount', '$_owner', 0)",
    );
    await db.execute(
      '''
INSERT INTO messages
(message_id, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at)
VALUES ('msg-1', 'direct-1', 1, ?, 'c1', 'text',
        'SECRET-CHAT-BODY-DO-NOT-LEAK', '2026-11-29T01:30:00.000Z')
''',
      [_owner],
    );
  }

  DiaryService newDiary() => DiaryService(
    database: db,
    cipher: cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    writer: diaryWriterFor(runtime: runtime, database: db, clock: clock),
  );

  Future<Result<Map<String, Object?>>> generate() => newDiary().generateForDay(
    ownerAccountId: _owner,
    aiAccountId: _aiAccount,
    diaryDay: _day,
    utcOffsetMinutes: 480,
  );

  group('diary writer production port', () {
    test(
      'B0 chat binding generates the diary with bounded life material',
      () async {
        await configureBudget();
        await seedActivity();
        final result = await generate();
        expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
        expect(result.value['duplicate'], false);
        expect(result.value['skipped'], isNot(true));
        expect(calls, 1);
        expect(sentMessages, hasLength(2));
        expect(sentMessages.first['role'], 'system');
        expect(sentMessages.last['role'], 'user');
        final material = sentMessages.last['content'] as String;
        expect(material, contains('浇花'));
        expect(material, contains('开心'));
        expect(material, isNot(contains('SECRET-CHAT-BODY')));
        // 用量记在 B0 / chat，requestId 按 owner/AI/日 固定。
        final ledger = await db.query(
          'SELECT layer, capability, request_id FROM usage_ledger',
        );
        expect(ledger, hasLength(1));
        expect(ledger.single['layer'], 'b0Life');
        expect(ledger.single['capability'], 'chat');
        expect(ledger.single['request_id'], 'diary_${_owner}_profile_$_day');
      },
    );

    test('no material skips without any model call', () async {
      await configureBudget();
      final result = await generate();
      expect(result.isOk, isTrue);
      expect(result.value['skipped'], true);
      expect((result.value['entry'] as Map)['skippedReason'], 'no_material');
      expect(calls, 0);
    });

    test('private-chat count is material but never the chat body', () async {
      await configureBudget();
      await seedMessage();
      final result = await generate();
      expect(result.isOk, isTrue, reason: result.failureOrNull?.message);
      expect(result.value['skipped'], isNot(true));
      expect(calls, 1);
      final material = sentMessages.last['content'] as String;
      expect(material, contains('1 条消息'));
      expect(material, isNot(contains('SECRET-CHAT-BODY')));
    });

    test(
      'unbound chat is model_unavailable, never a fabricated diary',
      () async {
        await configureBudget();
        await seedActivity();
        expect(
          (await BindingMatrix.forOwner(
            _owner,
            db,
          ).clear(_ai, ProviderCapability.chat)).isOk,
          isTrue,
        );
        final result = await generate();
        expect(result.isOk, isTrue);
        expect(result.value['skipped'], true);
        expect(
          (result.value['entry'] as Map)['skippedReason'],
          'model_unavailable',
        );
        expect(calls, 0);
      },
    );

    test('unconfigured budget is budget_exhausted', () async {
      await seedActivity();
      final result = await generate();
      expect(result.isOk, isTrue);
      expect(result.value['skipped'], true);
      expect(
        (result.value['entry'] as Map)['skippedReason'],
        'budget_exhausted',
      );
      expect(calls, 0);
    });

    test('degraded B0 falls back to a skip, not another layer', () async {
      await configureBudget(b0: 0);
      await seedActivity();
      final result = await generate();
      expect(result.isOk, isTrue);
      expect(result.value['skipped'], true);
      expect(
        (result.value['entry'] as Map)['skippedReason'],
        'budget_exhausted',
      );
      expect(calls, 0);
    });

    test('disabled provider is model_unavailable and never rebound', () async {
      await configureBudget();
      await seedActivity();
      expect(
        (await ProviderRegistry.forOwner(
          ownerId: _owner,
          db: db,
          cipher: cipher,
          urlGuard: guard,
          clock: clock,
        ).update(providerId, enabled: false)).isOk,
        isTrue,
      );
      final result = await generate();
      expect(result.isOk, isTrue);
      expect(result.value['skipped'], true);
      expect(
        (result.value['entry'] as Map)['skippedReason'],
        'model_unavailable',
      );
      expect(calls, 0);
    });

    test('same day is idempotent and does not call the model twice', () async {
      await configureBudget();
      await seedActivity();
      expect((await generate()).isOk, isTrue);
      final again = await generate();
      expect(again.isOk, isTrue);
      expect(again.value['duplicate'], true);
      expect(calls, 1);
    });
  });

  group('default assembly wires the diary writer', () {
    test('writer present when the model worker is configured', () async {
      final dir = await Directory.systemTemp.createTemp('diary-wire-on-');
      final host = await buildHost(
        config: HostConfig(
          dataDir: dir.path,
          modelWorkerExecutable: Platform.resolvedExecutable,
          modelWorkerPath: File('bin/http_worker.dart').absolute.path,
        ),
      );
      addTearDown(() async {
        await host.shutdown();
        await dir.delete(recursive: true);
      });
      expect(host.registry.services.get<DiaryService>().writer, isNotNull);
    });

    test(
      'writer absent without a model worker (honest unavailability)',
      () async {
        final dir = await Directory.systemTemp.createTemp('diary-wire-off-');
        final host = await buildHost(config: HostConfig(dataDir: dir.path));
        addTearDown(() async {
          await host.shutdown();
          await dir.delete(recursive: true);
        });
        expect(host.registry.services.get<DiaryService>().writer, isNull);
      },
    );
  });
}
