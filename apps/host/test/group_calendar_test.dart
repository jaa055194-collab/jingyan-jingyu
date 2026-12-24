import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/ai/companion/companion_migrations.dart';
import 'package:jingyu_host/src/ai/companion/companion_commitment_reschedule_migration.dart';
import 'package:jingyu_host/src/social/group_tools/group_calendar_migrations.dart';
import 'package:jingyu_host/src/social/group_tools/group_calendar_routes.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String raw) async => 'test:$raw';

  @override
  Future<bool> verifyAsync(String raw, String encodedHash) async =>
      encodedHash == 'test:$raw';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late SqliteAuditLog audit;
  late Pipeline pipeline;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  late String group;
  late String joinedGroup;
  late String ownerAi;
  late String otherAi;
  late Map<String, String> commitments;
  var serial = 0;
  const secret = 'group-tools-test-secret-2026';

  Future<void> addMember(String groupId, String actor) async {
    await db.execute(
      '''INSERT INTO social_members
      (conversation_id, account_id, joined_at, first_visible_seq)
      VALUES (?, ?, ?, ?)''',
      [
        groupId,
        ids[actor]!.value,
        clock.now().toUtc().millisecondsSinceEpoch,
        1,
      ],
    );
  }

  Future<String> createGroup(
    String name, {
    required String visibility,
    required List<String> members,
  }) async {
    final groupId = 'group-${++serial}';
    await db.execute(
      '''INSERT INTO social_conversations
      (id, owner_account_id, name, history_visibility, created_at)
      VALUES (?, ?, ?, ?, ?)''',
      [
        groupId,
        ids['owner']!.value,
        name,
        visibility,
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    for (final actor in ['owner', ...members]) {
      await addMember(groupId, actor);
    }
    return groupId;
  }

  Future<void> insertCommitment({
    required String id,
    required String aiId,
    required String ownerId,
    required String status,
  }) async {
    final now = clock.now().toUtc().toIso8601String();
    await db.execute(
      '''INSERT INTO companion_commitments
      (id, ai_account_id, owner_account_id, title, detail, starts_at, ends_at,
       utc_offset_minutes, status, evidence_level, source, confidence, quote,
       source_message_ids, dedupe_key, reminder_offsets_minutes, created_at,
       updated_at, decided_at, completed_at, candidate_expires_at)
      VALUES (?, ?, ?, ?, NULL, ?, NULL, ?, ?, 'user_stated', 'owner_manual',
        100, NULL, '[]', ?, '[]', ?, ?, NULL, NULL, NULL)''',
      [
        id,
        aiId,
        ownerId,
        cipher.encrypt(
          '约定标题',
          aad: 'companion_commitments:title:$ownerId:$aiId:$id',
        ),
        '2026-11-15T10:00:00.000Z',
        480,
        status,
        'dedupe-$id',
        now,
        now,
      ],
    );
  }

  Pipeline mounted({Principal? cachedPrincipal}) {
    final router = Router();
    mountGroupCalendarRoutes(
      router,
      database: db,
      cipher: cipher,
      clock: clock,
      accounts: accounts,
      audit: audit,
    );
    return Pipeline(
      router: router,
      authenticate: cachedPrincipal == null
          ? DbAuthenticator(accounts).call
          : (_) async => cachedPrincipal,
    );
  }

  Future<HostResponse> send(
    String method,
    String route, {
    String actor = 'owner',
    String? conversation,
    String event = 'event-1',
    Object? body,
    Map<String, String> query = const {},
    String? bearer,
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: route
          .replaceFirst('{conversationId}', conversation ?? group)
          .replaceFirst('{eventId}', event),
      query: query,
      headers: {'authorization': 'Bearer ${bearer ?? tokens[actor]}'},
      body: body,
    ),
  );

  Future<List<Map<String, Object?>>> auditRows() =>
      db.query('SELECT * FROM audit_log ORDER BY id');

  Future<Map<String, Object?>> createEvent({
    String actor = 'owner',
    String? conversation,
    String title = '团队周会',
    String? note,
    String startsAt = '2026-11-20T10:00:00Z',
    String? endsAt,
    int utcOffsetMinutes = 480,
    String? sourceCommitmentId,
  }) async {
    final response = await send(
      'POST',
      Routes.groupCalendar,
      actor: actor,
      conversation: conversation,
      body: {
        'title': title,
        'note': ?note,
        'startsAt': startsAt,
        'endsAt': ?endsAt,
        'utcOffsetMinutes': utcOffsetMinutes,
        'sourceCommitmentId': ?sourceCommitmentId,
      },
    );
    expect(response.status, 201, reason: response.encodeBody());
    return response.json as Map<String, Object?>;
  }

  Future<List<Object?>> listEvents({
    String actor = 'owner',
    String? conversation,
    Map<String, String> query = const {},
  }) async {
    final response = await send(
      'GET',
      Routes.groupCalendar,
      actor: actor,
      conversation: conversation,
      query: query,
    );
    expect(response.status, 200, reason: response.encodeBody());
    final json = response.json as Map<String, Object?>;
    return json['items']! as List<Object?>;
  }

  setUp(() async {
    serial = 0;
    directory = await Directory.systemTemp.createTemp('group-calendar-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...socialMigrations,
        privateConversationMigration,
        companionMigration,
        companionCommitmentRescheduleMigration,
        ...groupCalendarMigrations,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 14));
    cipher = AesGcmColumnCipher(List<int>.filled(32, 29));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    final owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    ids['owner'] = owner;
    tokens['owner'] = (await accounts.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final admin = (await accounts.scope(tokens['owner']!)).value;
    for (final name in ['sender', 'third', 'late', 'outsider', 'other']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: secret,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        secret,
        deviceName: '$name device',
      )).value.accessToken;
    }
    ownerAi = (await admin.accounts.createAi(
      operator: ids['owner']!,
      displayName: 'Owner AI',
    )).value.value;
    final otherSession = (await accounts.scope(tokens['other']!)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: ids['other']!,
      displayName: 'Other AI',
    )).value.value;
    commitments = {
      'own': 'commitment-own',
      'candidate': 'commitment-candidate',
      'other': 'commitment-other',
      'mixed': 'commitment-mixed',
    };
    await insertCommitment(
      id: commitments['own']!,
      aiId: ownerAi,
      ownerId: ids['owner']!.value,
      status: 'confirmed',
    );
    await insertCommitment(
      id: commitments['candidate']!,
      aiId: ownerAi,
      ownerId: ids['owner']!.value,
      status: 'candidate',
    );
    await insertCommitment(
      id: commitments['other']!,
      aiId: otherAi,
      ownerId: ids['other']!.value,
      status: 'confirmed',
    );
    await insertCommitment(
      id: commitments['mixed']!,
      aiId: otherAi,
      ownerId: ids['owner']!.value,
      status: 'confirmed',
    );
    audit = SqliteAuditLog(db);
    pipeline = mounted();
    group = await createGroup(
      'Calendar All',
      visibility: 'all',
      members: ['sender', 'third'],
    );
    joinedGroup = await createGroup(
      'Calendar Joined',
      visibility: 'joined',
      members: ['sender', 'third'],
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('migration 323 creates the calendar event table', () async {
    // 本测试的迁移清单同时含约定改期迁移 1330（用于改期后的发布快照回归）。
    expect(await db.schemaVersion(), 1330);
    final migrations = await db.query(
      'SELECT version FROM schema_migrations WHERE version IN (322, 323)',
    );
    expect(migrations.map((row) => row['version']), [322, 323]);
    final columns = await db.query('PRAGMA table_info(group_calendar_events)');
    expect(columns.map((row) => row['name']), [
      'id',
      'conversation_id',
      'creator_id',
      'title',
      'note',
      'starts_at',
      'ends_at',
      'utc_offset_minutes',
      'source_commitment_id',
      'created_at',
    ]);
  });

  test('creates an event with sealed text and round-trips timezone offset',
      () async {
    final created = await createEvent(
      title: '团队周会',
      note: '讨论里程碑与风险',
      startsAt: '2026-11-20T10:00:00+08:00',
      endsAt: '2026-11-20T11:30:00+08:00',
    );
    expect(created['conversationId'], group);
    expect(created['creatorId'], ids['owner']!.value);
    expect(created['title'], '团队周会');
    expect(created['note'], '讨论里程碑与风险');
    expect(created['startsAt'], '2026-11-20T02:00:00.000Z');
    expect(created['endsAt'], '2026-11-20T03:30:00.000Z');
    expect(created['utcOffsetMinutes'], 480);
    expect(created['createdAt'], '2026-11-14T00:00:00.000Z');
    expect(created.containsKey('sourceCommitmentId'), isFalse);
    expect(validateId(created['id']! as String), created['id']);

    final raw = (await db.query('SELECT * FROM group_calendar_events')).single;
    expect(raw['title'] as String, startsWith('v1:'));
    expect(raw['title'] as String, isNot(contains('团队周会')));
    expect(raw['note'] as String, isNot(contains('讨论里程碑')));
    expect(raw['starts_at'], '2026-11-20T02:00:00.000Z');
    expect(raw['utc_offset_minutes'], 480);
    expect(raw['source_commitment_id'], isNull);

    final audits = await auditRows();
    expect(audits.map((row) => row['action']), ['group.calendar.create']);
    expect(audits.single['target_id'], group);
    expect(jsonDecode(audits.single['meta']! as String), {
      'eventId': created['id'],
    });
    final encoded = jsonEncode(audits);
    expect(encoded, isNot(contains('团队周会')));
    expect(encoded, isNot(contains('讨论里程碑')));
  });

  test('lists by default window ascending and validates range', () async {
    final earlier = await createEvent(
      title: '较早事件',
      startsAt: '2026-11-01T00:00:00Z',
    );
    final middle = await createEvent(
      title: '中间事件',
      startsAt: '2026-11-14T10:00:00+08:00',
    );
    final later = await createEvent(
      title: '较晚事件',
      startsAt: '2026-11-20T00:00:00Z',
    );
    await createEvent(title: '太早', startsAt: '2026-09-01T00:00:00Z');
    await createEvent(title: '太晚', startsAt: '2027-06-01T00:00:00Z');

    final defaults = await listEvents();
    expect(defaults, hasLength(3));
    expect(
      [for (final item in defaults) (item! as Map<String, Object?>)['id']],
      [earlier['id'], middle['id'], later['id']],
    );

    final window = await listEvents(
      query: {
        'from': '2026-11-10T00:00:00Z',
        'to': '2026-11-30T00:00:00Z',
      },
    );
    expect(window, hasLength(2));
    expect(
      [for (final item in window) (item! as Map<String, Object?>)['id']],
      [middle['id'], later['id']],
    );

    expect(
      (await send(
        'GET',
        Routes.groupCalendar,
        query: {'from': '2026-11-30T00:00:00Z', 'to': '2026-11-01T00:00:00Z'},
      )).status,
      400,
    );
    expect(
      (await send(
        'GET',
        Routes.groupCalendar,
        query: {
          'from': '2026-01-01T00:00:00Z',
          'to': '2027-06-01T00:00:00Z',
        },
      )).status,
      400,
    );
    expect(
      (await send(
        'GET',
        Routes.groupCalendar,
        query: {
          'from': '2026-01-01T00:00:00Z',
          'to': '2027-02-05T00:00:00Z',
        },
      )).status,
      200,
    );
    for (final query in <Map<String, String>>[
      {'from': 'yesterday'},
      {'to': '2026-11-14'},
      {'limit': '0'},
      {'limit': '51'},
      {'limit': 'x'},
      {'bogus': '1'},
    ]) {
      expect(
        (await send('GET', Routes.groupCalendar, query: query)).status,
        400,
        reason: '$query',
      );
    }
    expect(
      (await send(
        'GET',
        Routes.groupCalendar,
        conversation: 'bad%2Fid',
      )).status,
      400,
    );
  });

  test('sourceCommitmentId must be a confirmed commitment of own AI', () async {
    final created = await createEvent(
      title: '从约定导入',
      sourceCommitmentId: commitments['own'],
    );
    expect(created['sourceCommitmentId'], commitments['own']);
    final raw = (await db.query('SELECT * FROM group_calendar_events')).single;
    expect(raw['source_commitment_id'], commitments['own']);
    final audits = await auditRows();
    expect(jsonDecode(audits.single['meta']! as String), {
      'eventId': created['id'],
      'sourceCommitmentId': commitments['own'],
    });
    expect(jsonEncode(audits), isNot(contains('约定标题')));

    for (final commitment in [
      commitments['candidate']!,
      commitments['other']!,
      commitments['mixed']!,
      'ghost-commitment',
      'bad/id',
    ]) {
      final response = await send(
        'POST',
        Routes.groupCalendar,
        body: {
          'title': '不能导入',
          'startsAt': '2026-11-20T00:00:00Z',
          'utcOffsetMinutes': 0,
          'sourceCommitmentId': commitment,
        },
      );
      expect(response.status, 400, reason: commitment);
    }
    expect((await db.query('SELECT * FROM group_calendar_events')).length, 1);

    final outsiderWithOwnCommitment = await send(
      'POST',
      Routes.groupCalendar,
      actor: 'outsider',
      body: {
        'title': '非成员',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
        'sourceCommitmentId': commitments['own'],
      },
    );
    expect(outsiderWithOwnCommitment.status, 404);
  });

  // GPT大人 2026-12-24 裁决（收口点 3）：已发布的群日历条目保留发布时的
  // 时间快照与"来自约定"标记，不随约定改期自动联动；联动另立待办
  // 「FR-24 × FR-53 群日历来源约定变更联动」，不阻断 PR-1。
  test('published event keeps its publish-time snapshot after reschedule', () async {
    final created = await createEvent(
      title: '从约定导入',
      startsAt: '2026-11-15T10:00:00Z',
      sourceCommitmentId: commitments['own'],
    );
    // 模拟 PR-1 reschedule 对约定行的效果：新时间、新排期代次、修订号 +1。
    await db.execute(
      '''UPDATE companion_commitments
       SET starts_at='2026-11-18T14:00:00.000Z', ends_at=NULL,
           schedule_generation=schedule_generation+1, revision=revision+1
       WHERE id=?''',
      [commitments['own']],
    );
    final raw =
        (await db.query(
              'SELECT starts_at, ends_at, utc_offset_minutes, '
              'source_commitment_id FROM group_calendar_events WHERE id=?',
              [created['id']],
            )).single;
    // 发布时的时间快照原样保留，不跟随约定的新时间。
    expect(raw['starts_at'], '2026-11-15T10:00:00.000Z');
    expect(raw['ends_at'], isNull);
    expect(raw['utc_offset_minutes'], 480);
    // "来自约定"标记仍在，读者仍能追溯来源约定。
    expect(raw['source_commitment_id'], commitments['own']);
    final listed = (await listEvents()) as List<Map<String, Object?>>;
    expect(listed.single['startsAt'], contains('2026-11-15T10:00'));
    expect(listed.single['sourceCommitmentId'], commitments['own']);
  });

  test('non-members get 404 from every endpoint', () async {
    final created = await createEvent(title: '成员事件');
    final listResponse = await send(
      'GET',
      Routes.groupCalendar,
      actor: 'outsider',
    );
    expect(listResponse.status, 404);
    final createResponse = await send(
      'POST',
      Routes.groupCalendar,
      actor: 'outsider',
      body: {
        'title': '非成员事件',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
      },
    );
    expect(createResponse.status, 404);
    final deleteResponse = await send(
      'DELETE',
      Routes.groupCalendarEvent,
      actor: 'outsider',
      event: created['id'] as String,
    );
    expect(deleteResponse.status, 404);
    expect((await db.query('SELECT * FROM group_calendar_events')).length, 1);
    expect((await auditRows()).length, 1);
  });

  test('only creator or group owner deletes', () async {
    final senderEvent = await createEvent(actor: 'sender', title: '成员事件');
    final senderEventId = senderEvent['id'] as String;
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        actor: 'third',
        event: senderEventId,
      )).status,
      403,
    );
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        actor: 'sender',
        event: senderEventId,
      )).status,
      200,
    );

    final ownerEvent = await createEvent(title: '群主事件');
    final ownerEventId = ownerEvent['id'] as String;
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        actor: 'sender',
        event: ownerEventId,
      )).status,
      403,
    );
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        event: ownerEventId,
      )).status,
      200,
    );
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        event: 'ghost-event',
      )).status,
      404,
    );
    expect(await db.query('SELECT * FROM group_calendar_events'), isEmpty);
    expect((await auditRows()).map((row) => row['action']), [
      'group.calendar.create',
      'group.calendar.delete',
      'group.calendar.create',
      'group.calendar.delete',
    ]);
  });

  test('strict body whitelist and event validation', () async {
    final invalidBodies = <Object?>[
      null,
      <String, Object?>{},
      <Object?>[],
      'text',
      {'startsAt': '2026-11-20T00:00:00Z', 'utcOffsetMinutes': 0},
      {'title': 'x', 'utcOffsetMinutes': 0},
      {'title': 'x', 'startsAt': '2026-11-20T00:00:00Z'},
      {'title': 7, 'startsAt': '2026-11-20T00:00:00Z', 'utcOffsetMinutes': 0},
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00',
        'utcOffsetMinutes': 0,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': '480',
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': -721,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 841,
      },
      {
        'title': '',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'endsAt': '2026-11-19T00:00:00Z',
        'utcOffsetMinutes': 0,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'endsAt': '2026-12-21T00:00:00Z',
        'utcOffsetMinutes': 0,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
        'note': 7,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
        'sourceCommitmentId': 7,
      },
      {
        'title': 'x',
        'startsAt': '2026-11-20T00:00:00Z',
        'utcOffsetMinutes': 0,
        'actorAccountId': ids['owner']!.value,
      },
    ];
    for (final body in invalidBodies) {
      expect(
        (await send('POST', Routes.groupCalendar, body: body)).status,
        400,
        reason: '$body',
      );
    }
    expect(
      (await send(
        'POST',
        Routes.groupCalendar,
        query: {'x': '1'},
        body: {
          'title': 'x',
          'startsAt': '2026-11-20T00:00:00Z',
          'utcOffsetMinutes': 0,
        },
      )).status,
      400,
    );
    expect(await db.query('SELECT * FROM group_calendar_events'), isEmpty);

    for (final offset in [-720, 840]) {
      final created = await createEvent(
        title: '边界偏移 $offset',
        startsAt: '2026-11-20T00:00:00Z',
        utcOffsetMinutes: offset,
      );
      expect(created['utcOffsetMinutes'], offset);
    }
    final exactlyThirtyDays = await createEvent(
      title: '三十天',
      startsAt: '2026-11-20T00:00:00Z',
      endsAt: '2026-12-20T00:00:00Z',
    );
    expect(exactlyThirtyDays['endsAt'], '2026-12-20T00:00:00.000Z');
  });

  test('different utc offsets are stored and returned independently', () async {
    final shanghai = await createEvent(
      title: '上海',
      startsAt: '2026-11-20T10:00:00+08:00',
      utcOffsetMinutes: 480,
    );
    final utc = await createEvent(
      title: 'UTC',
      startsAt: '2026-11-20T02:00:00Z',
      utcOffsetMinutes: 0,
    );
    final newYork = await createEvent(
      title: '纽约',
      startsAt: '2026-11-19T21:00:00-05:00',
      utcOffsetMinutes: -300,
    );
    expect(shanghai['startsAt'], '2026-11-20T02:00:00.000Z');
    expect(utc['startsAt'], '2026-11-20T02:00:00.000Z');
    expect(newYork['startsAt'], '2026-11-20T02:00:00.000Z');
    final offsets = <Object?, Object?>{};
    for (final item in await listEvents()) {
      final map = item! as Map<String, Object?>;
      offsets[map['id']] = map['utcOffsetMinutes'];
    }
    expect(offsets[shanghai['id']], 480);
    expect(offsets[utc['id']], 0);
    expect(offsets[newYork['id']], -300);
  });

  test('history_visibility=joined hides events created before joining', () async {
    final early = await createEvent(
      conversation: joinedGroup,
      title: '加入前的事件',
    );
    final earlyAll = await createEvent(title: '全员可见的旧事件');
    clock.advance(const Duration(minutes: 5));
    await addMember(joinedGroup, 'late');
    await addMember(group, 'late');

    expect(await listEvents(actor: 'late', conversation: joinedGroup), isEmpty);
    final hiddenDelete = await send(
      'DELETE',
      Routes.groupCalendarEvent,
      actor: 'late',
      conversation: joinedGroup,
      event: early['id'] as String,
    );
    expect(hiddenDelete.status, 404);
    expect(
      await listEvents(actor: 'sender', conversation: joinedGroup),
      hasLength(1),
    );

    final visibleAll = await listEvents(actor: 'late');
    expect(
      [for (final item in visibleAll) (item! as Map<String, Object?>)['id']],
      [earlyAll['id']],
    );

    final lateEvent = await createEvent(
      actor: 'late',
      conversation: joinedGroup,
      title: '加入后的事件',
      startsAt: '2026-11-21T00:00:00Z',
    );
    final lateList = await listEvents(actor: 'late', conversation: joinedGroup);
    expect(
      [for (final item in lateList) (item! as Map<String, Object?>)['id']],
      [lateEvent['id']],
    );
    expect((await db.query('SELECT * FROM group_calendar_events')).length, 3);
  });

  test('cached principal cannot authorize another or revoked bearer', () async {
    final created = await createEvent(title: '鉴权事件');
    final principal = (await accounts.authenticate(tokens['owner']!))!;
    final cached = mounted(cachedPrincipal: principal);
    final secondDevice = (await accounts.login(
      ids['owner']!,
      secret,
      deviceName: 'owner second device',
    )).value.accessToken;
    for (final bearer in [tokens['sender']!, secondDevice, 'invalid']) {
      expect(
        (await send(
          'GET',
          Routes.groupCalendar,
          bearer: bearer,
          through: cached,
        )).status,
        401,
      );
    }
    final ownerSession = (await accounts.scope(tokens['owner']!)).value;
    expect(
      (await ownerSession.devices.revoke(
        ids['owner']!,
        DeviceId.parse(principal.deviceId),
      )).isOk,
      isTrue,
    );
    expect(
      (await send(
        'GET',
        Routes.groupCalendar,
        through: cached,
      )).status,
      401,
    );
    expect((await db.query('SELECT * FROM group_calendar_events')).length, 1);
    final freshLogin = (await accounts.login(
      ids['owner']!,
      secret,
      deviceName: 'owner fresh device',
    )).value.accessToken;
    expect(
      (await send(
        'DELETE',
        Routes.groupCalendarEvent,
        bearer: freshLogin,
        event: created['id'] as String,
      )).status,
      200,
    );
  });
}