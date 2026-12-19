/// R3/T4 owner-scoped usage attempts & reconciliation route tests.
///
/// Exercises the real Host HTTP pipeline (AccountsDomain + ModelsModule +
/// Pipeline/DbAuthenticator) with the strict response shape consumed by the
/// PR2 client parser: exact keys, canonical decimal strings, UTC `Z` instants,
/// closed enums, keyset pagination and owner-only visibility.
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/device_service.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/models_module.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_accounting.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/security/url_guard.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/usage_recorder.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';
  @override
  Future<bool> verifyAsync(String value, String hash) async =>
      hash == 'test:$value';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late Map<String, AccountId> ids;
  late Map<String, DeviceTokens> tokens;
  late AccountId aiAccount;
  late AiId ai;
  late Router router;
  late Pipeline pipeline;
  const password = 'owner-password';
  final today = '2026-11-15';

  Future<void> configureAi(AiId target, String owner) async {
    final result = await BudgetConfiguration.forOwner(
      ownerId: owner,
      db: db,
      clock: clock,
    ).configure(
      target,
      UsageBudget(
        dailyTokens: 100,
        layerLimits: {
          for (final layer in BudgetLayer.values)
            layer: layer == BudgetLayer.b2DeepChat ? 100 : 0,
        },
        capabilityLimits: {
          for (final cap in ProviderCapability.values)
            cap: switch (cap) {
              ProviderCapability.chat => 60,
              ProviderCapability.asr => 20,
              ProviderCapability.tts => 20,
              _ => 0,
            },
        },
      ),
      offsetMinutes: 480,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  UsageAccounting accounting({String? owner, AiId? aiId}) =>
      UsageAccounting.forOwner(
        ownerId: owner ?? ids['owner']!.value,
        ai: aiId ?? ai,
        db: db,
        clock: clock,
      );

  UsageAttemptContext context(
    String requestId, {
    String capability = 'chat',
    String digest = 'digest',
    String origin = 'owner',
  }) => UsageAttemptContext(
    requestId: requestId,
    requestDigest: digest,
    digestVersion: 'digest-v1',
    capability: capability,
    budgetLayer: 'b2DeepChat',
    origin: origin,
    executor: 'host',
    backend: 'cloud',
    startedAtUtc: clock.now().toUtc().toIso8601String(),
  );

  UsageBound tokenBound(int max) => UsageBound(
    itemKey: 'total_tokens',
    metric: 'tokens',
    unit: 'token',
    maxQuantity: BigInt.from(max),
    proofKind: 'provider_cap',
    proofVersion: 'proof-v1',
  );

  UsageEvidence chatEvidence(int input, int output, String eventId) =>
      UsageEvidence(
        items: [
          UsageMeasuredItem(
            itemKey: 'input_tokens',
            metric: 'tokens',
            unit: 'token',
            actual: BigInt.from(input),
            source: 'provider_receipt',
            confidence: 'exact',
            status: 'known',
          ),
          UsageMeasuredItem(
            itemKey: 'output_tokens',
            metric: 'tokens',
            unit: 'token',
            actual: BigInt.from(output),
            source: 'provider_receipt',
            confidence: 'exact',
            status: 'known',
          ),
          UsageMeasuredItem(
            itemKey: 'total_tokens',
            metric: 'tokens',
            unit: 'token',
            actual: BigInt.from(input + output),
            source: 'provider_receipt',
            confidence: 'exact',
            status: 'known',
          ),
        ],
        finality: 'final',
        evidenceSource: 'adapter',
        eventId: eventId,
      );

  Future<void> seedChatSettled(
    String id, {
    required int bound,
    required int input,
    required int output,
  }) async {
    final acct = accounting();
    final reserved = await acct.reserve(context(id), [tokenBound(bound)]);
    expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
    expect(
      (await acct.claimDispatch(id, expectedRevision: reserved.value.revision)).value.acquired,
      true,
    );
    expect(
      (await acct.applyReceipt(id, chatEvidence(input, output, 'final:$id'))).isOk,
      true,
    );
  }

  Future<void> seedChatUncertain(
    String id, {
    required int bound,
    required String reason,
  }) async {
    final acct = accounting();
    final reserved = await acct.reserve(context(id), [tokenBound(bound)]);
    expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
    expect(
      (await acct.claimDispatch(id, expectedRevision: reserved.value.revision)).value.acquired,
      true,
    );
    expect((await acct.markUncertain(id, reason: reason)).isOk, true);
  }

  Future<void> seedTtsReserved(String id, int characters) async {
    final acct = accounting();
    final reserved = await acct.reserve(
      context(id, capability: 'tts'),
      [
        UsageBound(
          itemKey: 'tts_characters',
          metric: 'characters',
          unit: 'character',
          maxQuantity: BigInt.from(characters),
          proofKind: 'text_runes',
          proofVersion: 'tts-text-runes-v1',
        ),
      ],
    );
    expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
  }

  Future<void> seedAsrUncertain(String id, int ms) async {
    final acct = accounting();
    final reserved = await acct.reserve(
      context(id, capability: 'asr'),
      [
        UsageBound(
          itemKey: 'audio_ms',
          metric: 'audio_ms',
          unit: 'audio_ms',
          maxQuantity: BigInt.from(ms),
          proofKind: 'pcm_frames',
          proofVersion: 'asr-pcm-v1',
        ),
      ],
    );
    expect(reserved.isOk, true, reason: '${reserved.failureOrNull}');
    expect(
      (await acct.claimDispatch(id, expectedRevision: reserved.value.revision)).value.acquired,
      true,
    );
    expect((await acct.markUncertain(id, reason: 'timeout')).isOk, true);
  }

  Future<void> legacyRow(
    String id, {
    String layer = 'b1FastBrain',
    String capability = 'chatFast',
    bool unknown = true,
    String? owner,
    String? profile,
    String? total,
  }) => db.execute(
    'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,source_usage_unknown) '
    'VALUES(?,?,?,?,?,?,?,?,?,?,?)',
    [
      owner ?? ids['owner']!.value,
      profile ?? ai.value,
      id,
      today,
      480,
      layer,
      capability,
      unknown ? null : '1',
      unknown ? null : '1',
      unknown ? null : total ?? '2',
      unknown ? 1 : 0,
    ],
  );

  Future<HostResponse> read({
    String actor = 'owner',
    bool anonymous = false,
    String? bearer,
    String? aiId,
    Map<String, String> query = const {},
    Pipeline? through,
    Object? body,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: 'GET',
      path: '/api/v1/ai-profiles/${aiId ?? ai.value}/usage/attempts',
      query: query,
      body: body,
      headers: {
        if (!anonymous)
          'authorization': 'Bearer ${bearer ?? tokens[actor]!.accessToken}',
      },
    ),
  );

  Future<HostResponse> detail(
    String publicId, {
    String actor = 'owner',
    bool anonymous = false,
    String? aiId,
    Map<String, String> query = const {},
    Object? body,
  }) => pipeline.handle(
    HostRequest(
      method: 'GET',
      path: '/api/v1/ai-profiles/${aiId ?? ai.value}/usage/attempts/$publicId',
      query: query,
      body: body,
      headers: {
        if (!anonymous)
          'authorization': 'Bearer ${tokens[actor]!.accessToken}',
      },
    ),
  );

  Map<String, Object?> json(HostResponse response) {
    expect(response.status, 200, reason: response.encodeBody());
    return (response.json as Map).cast<String, Object?>();
  }

  List<Map<String, Object?>> itemsOf(Map<String, Object?> body) =>
      (body['items']! as List).cast<Map<String, Object?>>();

  Map<String, Object?> bucket(
    Map<String, Object?> body,
    String kind,
    String scope,
  ) {
    final buckets = ((body['summary']! as Map)['buckets'] as List)
        .cast<Map<String, Object?>>();
    return buckets.singleWhere(
      (b) => b['bucketKind'] == kind && b['scope'] == scope,
    );
  }

  Future<AiId> createOtherAi() async {
    final other = (await accounts.scope(tokens['other']!.accessToken)).value;
    final account = (await other.accounts.createAi(
      operator: ids['other']!,
      displayName: 'Other AI',
    )).value;
    final profile = (await AiIdentityResolver.forOwner(
      ownerId: ids['other']!.value,
      db: db,
    ).register(account)).value.profileId;
    await configureAi(profile, ids['other']!.value);
    return profile;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('usage-attempts-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...modelsMigrations,
        aiIdentityMigration,
        ...usageMigrations,
        budgetTimezoneMigration,
        usageAccountingMigration,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 14, 16, 1)); // local 2026-11-15 00:01
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    tokens['admin'] = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin',
    )).value;
    final admin = (await accounts.scope(tokens['admin']!.accessToken)).value;
    for (final name in ['owner', 'other']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: name,
      )).value;
    }
    final owner = (await accounts.scope(tokens['owner']!.accessToken)).value;
    aiAccount = (await owner.accounts.createAi(
      operator: ids['owner']!,
      displayName: 'AI',
    )).value;
    ai = (await AiIdentityResolver.forOwner(
      ownerId: ids['owner']!.value,
      db: db,
    ).register(aiAccount)).value.profileId;
    await configureAi(ai, ids['owner']!.value);
    final services = HostServices()
      ..provide<AccountsDomain>(accounts, owner: 'accounts')
      ..provide<AuditLog>(InMemoryAuditLog(), owner: 'system');
    final module = ModelsModule(
      db: db,
      cipher: cipher,
      urlGuard: UrlGuard(),
      clock: clock,
    );
    await module.configure(services);
    router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('response shape: exact keys, summary buckets, outstanding holds and item projections', () async {
    // 1) chat settled 20; 2) TTS reserved 10 chars; 3) ASR pendingReview 60001ms;
    // 4) chat pendingReview hold 30; plus a legacy unknown chatFast row.
    await seedChatSettled('chat-settled', bound: 20, input: 12, output: 8);
    clock.advance(const Duration(seconds: 1));
    await seedTtsReserved('tts-reserved', 10);
    clock.advance(const Duration(seconds: 1));
    await seedAsrUncertain('asr-pending', 60001);
    clock.advance(const Duration(seconds: 1));
    await seedChatUncertain('chat-pending', bound: 30, reason: 'providerFailure');
    await legacyRow('legacy-pending');

    final response = await read();
    final body = json(response);
    expect(body.keys.toSet(), {
      'schemaVersion',
      'asOfUtc',
      'budgetDay',
      'zoneRevision',
      'summary',
      'outstanding',
      'items',
      'nextCursor',
    });
    expect(body['schemaVersion'], 'usageAttempts/1');
    expect(body['budgetDay'], today);
    expect(body['zoneRevision'], isNull);
    expect((body['asOfUtc']! as String).endsWith('Z'), true);
    expect(body['nextCursor'], isNull);

    final summary = body['summary']! as Map;
    expect(summary.keys.toSet(), {'startDay', 'endDay', 'buckets'});
    expect(summary['startDay'], '2026-11-09');
    expect(summary['endDay'], today);
    final buckets = (summary['buckets']! as List).cast<Map<String, Object?>>();
    for (final b in buckets) {
      expect(b.keys.toSet(), {
        'bucketKind',
        'scope',
        'unit',
        'currency',
        'limit',
        'settled',
        'held',
        'available',
        'boundState',
      });
      expect(b['currency'], isNull);
    }
    final daily = bucket(body, 'dailyTokens', ai.value);
    expect(daily['unit'], 'token');
    expect(daily['limit'], '100');
    expect(daily['settled'], '20');
    expect(daily['held'], '30');
    expect(daily['available'], isNull);
    expect(daily['boundState'], 'unknown');

    final b2 = bucket(body, 'layerTokens', 'b2DeepChat');
    expect(b2['limit'], '100');
    expect(b2['settled'], '20');
    expect(b2['held'], '30');
    expect(b2['available'], '50');
    expect(b2['boundState'], 'known');

    final b1 = bucket(body, 'layerTokens', 'b1FastBrain');
    expect(b1['limit'], '0');
    expect(b1['boundState'], 'unknown');
    expect(b1['available'], isNull);

    final chat = bucket(body, 'capabilityTokens', 'chat');
    expect(chat['limit'], '60');
    expect(chat['settled'], '20');
    expect(chat['held'], '30');
    expect(chat['available'], '10');
    expect(chat['boundState'], 'known');

    final chatFast = bucket(body, 'capabilityTokens', 'chatFast');
    expect(chatFast['limit'], '0');
    expect(chatFast['boundState'], 'unknown');
    expect(chatFast['available'], isNull);

    final asrToken = bucket(body, 'capabilityTokens', 'asr');
    expect(asrToken['limit'], '20');
    expect(asrToken['settled'], '0');
    expect(asrToken['held'], '0');
    expect(asrToken['available'], '20');
    expect(asrToken['boundState'], 'known');

    final ttsUnit = bucket(body, 'capabilityUnit', 'tts:characters');
    expect(ttsUnit['unit'], 'character');
    expect(ttsUnit['limit'], isNull);
    expect(ttsUnit['settled'], '0');
    expect(ttsUnit['held'], '10');
    expect(ttsUnit['available'], isNull);
    expect(ttsUnit['boundState'], 'notApplicable');

    final asrUnit = bucket(body, 'capabilityUnit', 'asr:audio_ms');
    expect(asrUnit['unit'], 'audio_ms');
    expect(asrUnit['limit'], isNull);
    expect(asrUnit['settled'], '0');
    expect(asrUnit['held'], '60001');
    expect(asrUnit['available'], isNull);
    expect(asrUnit['boundState'], 'notApplicable');

    final outstanding = body['outstanding']! as Map;
    expect(outstanding.keys.toSet(), {
      'pendingCount',
      'oldestStartedAtUtc',
      'affectedCapabilities',
      'affectedBuckets',
      'outsideWindow',
    });
    expect(outstanding['pendingCount'], 2);
    expect(outstanding['oldestStartedAtUtc'], '2026-11-14T16:01:02.000Z');
    expect(outstanding['affectedCapabilities'], ['asr', 'chat']);
    expect(outstanding['outsideWindow'], false);
    final affected = (outstanding['affectedBuckets']! as List)
        .cast<Map<String, Object?>>();
    expect(affected, [
      {'bucketKind': 'capabilityTokens', 'scope': 'chat'},
      {'bucketKind': 'capabilityUnit', 'scope': 'asr:audio_ms'},
      {'bucketKind': 'dailyTokens', 'scope': ai.value},
      {'bucketKind': 'layerTokens', 'scope': 'b2DeepChat'},
    ]);

    final items = itemsOf(body);
    expect(items.length, 4);
    // Ordered started_at_utc DESC, attempt_pk DESC: chat-pending, asr, tts, chat-settled.
    expect(items.map((i) => i['publicId']), ['att_4', 'att_3', 'att_2', 'att_1']);
    for (final item in items) {
      expect(item.keys.toSet(), {
        'publicId',
        'startedAtUtc',
        'budgetDay',
        'capability',
        'budgetLayer',
        'origin',
        'executor',
        'backend',
        'state',
        'reason',
        'measures',
        'holds',
        'costStatus',
        'revision',
      });
      expect((item['startedAtUtc']! as String).endsWith('Z'), true);
      expect(item['budgetLayer'], 'b2DeepChat');
      expect(item['costStatus'], 'unknown');
      for (final m in (item['measures']! as List).cast<Map<String, Object?>>()) {
        expect(m.keys.toSet(), {'metric', 'unit', 'actual', 'conversionVersion'});
      }
      for (final h in (item['holds']! as List).cast<Map<String, Object?>>()) {
        expect(h.keys.toSet(), {
          'bucketKind',
          'scope',
          'unit',
          'currency',
          'initialBound',
          'remainingHold',
          'charged',
        });
        expect(h['currency'], isNull);
      }
    }

    final pendingChat = items[0];
    expect(pendingChat['capability'], 'chat');
    expect(pendingChat['state'], 'pendingReview');
    expect(pendingChat['reason'], 'awaitingReceipt');
    expect(pendingChat['revision'], 3);
    expect(pendingChat['measures'], [
      {'metric': 'tokens', 'unit': 'token', 'actual': null, 'conversionVersion': null},
    ]);
    expect(pendingChat['holds'], [
      {
        'bucketKind': 'capabilityTokens',
        'scope': 'chat',
        'unit': 'token',
        'currency': null,
        'initialBound': '30',
        'remainingHold': '30',
        'charged': null,
      },
      {
        'bucketKind': 'dailyTokens',
        'scope': ai.value,
        'unit': 'token',
        'currency': null,
        'initialBound': '30',
        'remainingHold': '30',
        'charged': null,
      },
      {
        'bucketKind': 'layerTokens',
        'scope': 'b2DeepChat',
        'unit': 'token',
        'currency': null,
        'initialBound': '30',
        'remainingHold': '30',
        'charged': null,
      },
    ]);

    final pendingAsr = items[1];
    expect(pendingAsr['capability'], 'asr');
    expect(pendingAsr['state'], 'pendingReview');
    expect(pendingAsr['reason'], 'awaitingReceipt');
    expect(pendingAsr['measures'], [
      {'metric': 'audio_ms', 'unit': 'audio_ms', 'actual': null, 'conversionVersion': null},
    ]);
    expect(pendingAsr['holds'], [
      {
        'bucketKind': 'capabilityUnit',
        'scope': 'asr:audio_ms',
        'unit': 'audio_ms',
        'currency': null,
        'initialBound': '60001',
        'remainingHold': '60001',
        'charged': null,
      },
    ]);

    final reservedTts = items[2];
    expect(reservedTts['capability'], 'tts');
    expect(reservedTts['state'], 'reserved');
    expect(reservedTts['reason'], isNull);
    expect(reservedTts['revision'], 1);
    expect(reservedTts['measures'], [
      {'metric': 'characters', 'unit': 'character', 'actual': null, 'conversionVersion': null},
    ]);
    expect(reservedTts['holds'], [
      {
        'bucketKind': 'capabilityUnit',
        'scope': 'tts:characters',
        'unit': 'character',
        'currency': null,
        'initialBound': '10',
        'remainingHold': '10',
        'charged': null,
      },
    ]);

    final settledChat = items[3];
    expect(settledChat['state'], 'settled');
    expect(settledChat['reason'], isNull);
    expect(settledChat['revision'], 3);
    expect(settledChat['measures'], [
      {'metric': 'tokens', 'unit': 'token', 'actual': '12', 'conversionVersion': null},
      {'metric': 'tokens', 'unit': 'token', 'actual': '8', 'conversionVersion': null},
      {'metric': 'tokens', 'unit': 'token', 'actual': '20', 'conversionVersion': null},
    ]);
    expect((settledChat['holds']! as List).length, 3);
    final dailyHold = (settledChat['holds']! as List)
        .cast<Map<String, Object?>>()
        .singleWhere((h) => h['bucketKind'] == 'dailyTokens');
    expect(dailyHold['charged'], '20');
    expect(dailyHold['remainingHold'], '0');
    expect(dailyHold['initialBound'], '20');

    // No request ids, prompts or payload content leak in the response.
    final encoded = jsonEncode(body);
    for (final sentinel in ['chat-settled', 'tts-reserved', 'asr-pending', 'legacy-pending']) {
      expect(encoded.contains(sentinel), false, reason: sentinel);
    }
  });

  test('keyset pagination, cursor binding and detail route', () async {
    for (var i = 1; i <= 5; i++) {
      await accounting().reserve(context('page-$i', digest: 'd$i'), [tokenBound(5)]);
      clock.advance(const Duration(seconds: 1));
    }
    final page1 = json(await read(query: const {'limit': '2'}));
    expect(itemsOf(page1).map((i) => i['publicId']), ['att_5', 'att_4']);
    final cursor1 = page1['nextCursor']! as String;
    expect(cursor1.length <= 512, true);
    final page2 = json(
      await read(query: {'limit': '2', 'cursor': cursor1}),
    );
    expect(itemsOf(page2).map((i) => i['publicId']), ['att_3', 'att_2']);
    final cursor2 = page2['nextCursor']! as String;
    final page3 = json(
      await read(query: {'limit': '2', 'cursor': cursor2}),
    );
    expect(itemsOf(page3).map((i) => i['publicId']), ['att_1']);
    expect(page3['nextCursor'], isNull);
    // A cursor is bound to its filter/window; changing them is rejected.
    expect((await read(query: {'limit': '2', 'cursor': cursor1, 'capability': 'asr'})).status, 400);
    expect((await read(query: {'limit': '2', 'cursor': cursor1, 'days': '2'})).status, 400);
    // Limit is not part of the binding: a different page size is allowed.
    final wider = json(await read(query: {'limit': '3', 'cursor': cursor1}));
    expect(itemsOf(wider).map((i) => i['publicId']), ['att_3', 'att_2', 'att_1']);
    expect(wider['nextCursor'], isNull);
    // A cursor issued for another owner's AI is rejected for this owner.
    final otherAi = await createOtherAi();
    expect(
      (await read(actor: 'other', aiId: otherAi.value, query: {'cursor': cursor1})).status,
      400,
    );
    // Tampered cursor is rejected.
    expect((await read(query: {'cursor': '${cursor1}x'})).status, 400);

    // Detail: exact shape, owner-only; another owner gets 404 for the same id.
    final detailBody = json(await detail('att_3'));
    expect(detailBody.keys.toSet(), {'schemaVersion', 'asOfUtc', 'item', 'receipts'});
    expect(detailBody['schemaVersion'], 'usageAttempts/1');
    final item = detailBody['item']! as Map<String, Object?>;
    expect(item['publicId'], 'att_3');
    expect(item['capability'], 'chat');
    final receipts = (detailBody['receipts']! as List).cast<Map<String, Object?>>();
    expect(receipts, isEmpty);
    expect((await detail('att_3', actor: 'other')).status, 404);
    expect((await detail('att_3', actor: 'other', aiId: ai.value)).status, 404);
  });

  test('strict validation of query, body and path parameters', () async {
    expect((await read(query: {'unknown': '1'})).status, 400);
    for (final days in ['0', '31', '07', '-1', 'abc', '1.0']) {
      expect((await read(query: {'days': days})).status, 400, reason: 'days=$days');
    }
    for (final limit in ['0', '101', '01', '20.0', 'x']) {
      expect((await read(query: {'limit': limit})).status, 400, reason: 'limit=$limit');
    }
    expect((await read(query: {'capability': 'gpt'})).status, 400);
    expect((await read(query: {'state': 'pending'})).status, 400);
    expect((await read(query: {'executor': 'device'})).status, 400);
    expect((await read(query: {'origin': 'user'})).status, 400);
    expect((await read(query: {'cursor': 'not a cursor'})).status, 400);
    expect((await read(query: {'cursor': 'a' * 513})).status, 400);
    expect((await read(body: {'x': 1})).status, 400);
    // Valid empty query still works.
    expect((await read()).status, 200);

    // Detail: no query/body, strict public id, bad AI id.
    expect((await detail('att_1', query: {'x': '1'})).status, 400);
    expect((await detail('att_1', body: {'x': 1})).status, 400);
    for (final bad in ['att_0', 'abc', 'att_-1', 'att_01', '1']) {
      expect((await detail(bad)).status, 400, reason: bad);
    }
    expect((await detail('att_1', aiId: 'bad id')).status, 400);
    expect((await read(aiId: 'bad id')).status, 400);
    expect((await read(aiId: 'missing')).status, 404);
    expect((await detail('att_999')).status, 404);
  });

  test('owner-only authorization: anonymous, stale, spoofed, other owner and admin', () async {
    await seedChatUncertain('auth-chat', bound: 10, reason: 'providerFailure');
    expect((await read(anonymous: true)).status, 401);
    expect((await detail('att_1', anonymous: true)).status, 401);
    expect((await read(actor: 'other')).status, 404);
    expect((await detail('att_1', actor: 'other')).status, 404);
    // Admin is not the operator: owner scope still hides the AI.
    expect((await read(actor: 'admin')).status, 404);
    expect((await detail('att_1', actor: 'admin')).status, 404);
    // A spoofed principal/device pair does not authorize.
    final principal = (await accounts.authenticate(
      tokens['owner']!.accessToken,
    ))!;
    final spoofed = Pipeline(
      router: router,
      authenticate: (_) async => principal,
    );
    expect((await read(actor: 'other', through: spoofed)).status, 401);
    expect(
      (await read(
        through: Pipeline(
          router: router,
          authenticate: (_) async => Principal(
            accountId: principal.accountId,
            deviceId: 'wrong-device',
            isAdmin: true,
          ),
        ),
      )).status,
      401,
    );
    // Refreshing rotates the device token: the old access token is stale.
    final fresh = (await accounts.refresh(tokens['owner']!.refreshToken)).value;
    expect((await read()).status, 401);
    final session = (await accounts.scope(fresh.accessToken)).value;
    await session.devices.revoke(ids['owner']!, fresh.deviceId);
    expect((await read(bearer: fresh.accessToken)).status, 401);
  });

  test('unconfigured AI returns the single-key configurationRequired body', () async {
    final owner = (await accounts.scope(tokens['owner']!.accessToken)).value;
    final account = (await owner.accounts.createAi(
      operator: ids['owner']!,
      displayName: 'Unconfigured AI',
    )).value;
    final unconfigured = (await AiIdentityResolver.forOwner(
      ownerId: ids['owner']!.value,
      db: db,
    ).register(account)).value.profileId;
    final response = await read(aiId: unconfigured.value);
    expect(response.status, 200);
    expect(response.json, {'configurationRequired': true});
  });

  test('days window, outsideWindow, pending summary and state/origin/executor filters', () async {
    await seedChatUncertain('old-pending', bound: 20, reason: 'providerFailure');
    final started = clock.now().toUtc().toIso8601String();
    // Move to the next local day. The access token issued on the previous day
    // is stale after the jump, so sign in again for the next-day reads.
    clock.advance(const Duration(hours: 24));
    tokens['owner'] = (await accounts.login(
      ids['owner']!,
      password,
      deviceName: 'owner',
    )).value;
    final nextDay = json(await read(query: const {'days': '1'}));
    expect(nextDay['budgetDay'], '2026-11-16');
    expect((nextDay['summary']! as Map)['startDay'], '2026-11-16');
    expect((nextDay['summary']! as Map)['endDay'], '2026-11-16');
    expect(itemsOf(nextDay), isEmpty);
    expect(nextDay['nextCursor'], isNull);
    final outstanding = nextDay['outstanding']! as Map;
    expect(outstanding['pendingCount'], 1);
    expect(outstanding['oldestStartedAtUtc'], started);
    expect(outstanding['affectedCapabilities'], ['chat']);
    expect(outstanding['outsideWindow'], true);
    // Today's buckets show no carried-over hold; current-day availability is fresh.
    final daily = bucket(nextDay, 'dailyTokens', ai.value);
    expect(daily['settled'], '0');
    expect(daily['held'], '0');
    expect(daily['available'], '100');
    expect(daily['boundState'], 'known');

    // Filtering by state does not change the outstanding pending summary.
    final byState = json(await read(query: const {'state': 'settled'}));
    expect(itemsOf(byState), isEmpty);
    expect((byState['outstanding']! as Map)['pendingCount'], 1);
    // capability/origin/executor filters within the default 7-day window
    // (the pending attempt from 2026-11-15 is still inside it).
    final filtered = json(
      await read(query: const {'capability': 'chat', 'state': 'pendingReview'}),
    );
    expect(itemsOf(filtered).map((i) => i['publicId']), ['att_1']);
    expect(
      (await read(query: const {'capability': 'tts'})).status,
      200,
    );
    expect(itemsOf(json(await read(query: const {'capability': 'tts'}))), isEmpty);
    expect(itemsOf(json(await read(query: const {'origin': 'owner'}))).length, 1);
    expect(itemsOf(json(await read(query: const {'origin': 'group'}))), isEmpty);
    expect(itemsOf(json(await read(query: const {'executor': 'host'}))).length, 1);
    expect(itemsOf(json(await read(query: const {'executor': 'android'}))), isEmpty);
  });

  test('agent-layer attempts and legacy agent rows stay off the BudgetLayer surface', () async {
    // A legacy agent-layer unknown row still marks the shared daily/cap chat
    // bucket unknown (it is a real shared token exposure) but never becomes an
    // item. Agent-layer attempts (`budget_layer = 'agent'`) are excluded too.
    await db.execute(
      '''INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,offset_minutes,layer,capability,source_usage_unknown)
         VALUES(?,?,?,?,480,'agent','chat',1)''',
      [ids['owner']!.value, ai.value, 'legacy-agent', today],
    );
    await db.execute(
      '''INSERT INTO usage_attempts(
        owner_id,ai_id,request_id,request_digest,digest_version,capability,
        budget_layer,origin,executor,backend,started_at_utc,budget_day,
        dispatch_state,state,reason,revision
      ) VALUES(?,?,?,'d','v','chat','agent','agent','host','cloud',?,?,'none','pendingReview','awaitingReceipt',1)''',
      [
        ids['owner']!.value,
        ai.value,
        'agent-attempt',
        '2026-11-14T16:01:00.000Z',
        today,
      ],
    );
    final agentPk = (await db.query(
      "SELECT attempt_pk FROM usage_attempts WHERE request_id='agent-attempt'",
    )).single['attempt_pk'];
    final body = json(await read());
    expect(itemsOf(body), isEmpty);
    expect(body['nextCursor'], isNull);
    expect((body['outstanding']! as Map)['pendingCount'], 0);
    expect((body['outstanding']! as Map)['oldestStartedAtUtc'], isNull);
    expect((body['outstanding']! as Map)['affectedCapabilities'], isEmpty);
    expect((body['outstanding']! as Map)['affectedBuckets'], isEmpty);
    expect((body['outstanding']! as Map)['outsideWindow'], false);
    // The legacy agent unknown row exposes the shared token buckets.
    expect(bucket(body, 'dailyTokens', ai.value)['boundState'], 'unknown');
    expect(bucket(body, 'capabilityTokens', 'chat')['boundState'], 'unknown');
    // The agent-layer attempt is not addressable through this surface.
    expect((await detail('att_$agentPk')).status, 404);
  });
}
