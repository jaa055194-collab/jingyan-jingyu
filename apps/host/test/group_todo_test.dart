import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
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
    String todo = 'todo-1',
    Object? body,
    Map<String, String> query = const {},
    String? bearer,
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: route
          .replaceFirst('{conversationId}', conversation ?? group)
          .replaceFirst('{todoId}', todo),
      query: query,
      headers: {'authorization': 'Bearer ${bearer ?? tokens[actor]}'},
      body: body,
    ),
  );

  Future<List<Map<String, Object?>>> auditRows() =>
      db.query('SELECT * FROM audit_log ORDER BY id');

  Future<Map<String, Object?>> createTodo({
    String actor = 'owner',
    String? conversation,
    String title = '待办事项',
    String? note,
    String? assignee,
    String? dueAt,
  }) async {
    final response = await send(
      'POST',
      Routes.groupTodos,
      actor: actor,
      conversation: conversation,
      body: {
        'title': title,
        'note': ?note,
        'assigneeAccountId': ?assignee,
        'dueAt': ?dueAt,
      },
    );
    expect(response.status, 201, reason: response.encodeBody());
    return response.json as Map<String, Object?>;
  }

  Future<Map<String, Object?>> listTodos({
    String actor = 'owner',
    String? conversation,
    Map<String, String> query = const {},
  }) async {
    final response = await send(
      'GET',
      Routes.groupTodos,
      actor: actor,
      conversation: conversation,
      query: query,
    );
    expect(response.status, 200, reason: response.encodeBody());
    final json = response.json as Map<String, Object?>;
    return {
      'items': json['items'] as List<Object?>,
    };
  }

  setUp(() async {
    serial = 0;
    directory = await Directory.systemTemp.createTemp('group-todo-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...socialMigrations,
        privateConversationMigration,
        ...groupCalendarMigrations,
      ],
    );
    clock = FakeClock(DateTime.utc(2026, 11, 14));
    cipher = AesGcmColumnCipher(List<int>.filled(32, 23));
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
    for (final name in ['sender', 'third', 'late', 'outsider', 'disabled']) {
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
    audit = SqliteAuditLog(db);
    pipeline = mounted();
    group = await createGroup(
      'Todo All',
      visibility: 'all',
      members: ['sender', 'third', 'disabled'],
    );
    joinedGroup = await createGroup(
      'Todo Joined',
      visibility: 'joined',
      members: ['sender', 'third'],
    );
    await admin.accounts.disable(ids['disabled']!);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('migration 322 creates the encrypted todo table', () async {
    expect(await db.schemaVersion(), 323);
    final migrations = await db.query(
      'SELECT version FROM schema_migrations WHERE version IN (322, 323)',
    );
    expect(migrations.map((row) => row['version']), [322, 323]);
    final columns = await db.query('PRAGMA table_info(group_todos)');
    expect(columns.map((row) => row['name']), [
      'id',
      'conversation_id',
      'creator_id',
      'title',
      'note',
      'assignee_id',
      'due_at',
      'status',
      'completed_by',
      'completed_at',
      'created_at',
      'updated_at',
    ]);
  });

  test('creates a todo with sealed title/note and lists it', () async {
    final created = await createTodo(
      title: '周末采购清单',
      note: '买牛奶和面包',
      dueAt: '2026-11-20T09:00:00+08:00',
    );
    expect(created['conversationId'], group);
    expect(created['creatorId'], ids['owner']!.value);
    expect(created['title'], '周末采购清单');
    expect(created['note'], '买牛奶和面包');
    expect(created['dueAt'], '2026-11-20T01:00:00.000Z');
    expect(created['status'], 'open');
    expect(created['createdAt'], '2026-11-14T00:00:00.000Z');
    expect(created['updatedAt'], '2026-11-14T00:00:00.000Z');
    expect(created.containsKey('completedBy'), isFalse);
    expect(created.containsKey('completedAt'), isFalse);
    final id = created['id'] as String;
    expect(validateId(id), id);

    final raw = (await db.query('SELECT * FROM group_todos')).single;
    final sealedTitle = raw['title'] as String;
    final sealedNote = raw['note'] as String;
    expect(sealedTitle, startsWith('v1:'));
    expect(sealedNote, startsWith('v1:'));
    expect(sealedTitle, isNot(contains('周末采购清单')));
    expect(sealedNote, isNot(contains('买牛奶')));
    expect(raw['due_at'], '2026-11-20T01:00:00.000Z');
    expect(raw['status'], 'open');

    final listed = await listTodos();
    final items = listed['items']! as List<Object?>;
    expect(items, hasLength(1));
    expect(items.single, containsPair('id', id));

    final audits = await auditRows();
    expect(audits.map((row) => row['action']), ['group.todo.create']);
    expect(audits.single['actor_id'], ids['owner']!.value);
    expect(audits.single['target_kind'], 'conversation');
    expect(audits.single['target_id'], group);
    expect(jsonDecode(audits.single['meta']! as String), {'todoId': id});
    final encoded = jsonEncode(audits);
    expect(encoded, isNot(contains('周末采购清单')));
    expect(encoded, isNot(contains('买牛奶')));
  });

  test('any member completes and reopens idempotently', () async {
    final created = await createTodo(title: '完成我');
    final id = created['id'] as String;
    final done = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'sender',
      todo: id,
      body: {'status': 'done'},
    );
    expect(done.status, 200);
    var todo = done.json as Map<String, Object?>;
    expect(todo['status'], 'done');
    expect(todo['completedBy'], ids['sender']!.value);
    expect(todo['completedAt'], '2026-11-14T00:00:00.000Z');

    clock.advance(const Duration(minutes: 5));
    final again = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'third',
      todo: id,
      body: {'status': 'done'},
    );
    expect(again.status, 200);
    todo = again.json as Map<String, Object?>;
    expect(todo['status'], 'done');
    expect(todo['completedBy'], ids['sender']!.value);
    expect(todo['completedAt'], '2026-11-14T00:00:00.000Z');
    expect(todo['updatedAt'], '2026-11-14T00:00:00.000Z');

    final reopened = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'third',
      todo: id,
      body: {'status': 'open'},
    );
    expect(reopened.status, 200);
    todo = reopened.json as Map<String, Object?>;
    expect(todo['status'], 'open');
    expect(todo.containsKey('completedBy'), isFalse);
    expect(todo.containsKey('completedAt'), isFalse);
    expect(todo['updatedAt'], '2026-11-14T00:05:00.000Z');

    final openAgain = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'sender',
      todo: id,
      body: {'status': 'open'},
    );
    expect(openAgain.status, 200);
    expect(
      (openAgain.json as Map<String, Object?>)['updatedAt'],
      todo['updatedAt'],
    );

    final listed = await listTodos();
    expect((listed['items']! as List<Object?>), hasLength(1));
    final audits = await auditRows();
    expect(audits.map((row) => row['action']), [
      'group.todo.create',
      'group.todo.update',
      'group.todo.update',
      'group.todo.update',
      'group.todo.update',
    ]);
    expect(
      audits.where((row) => row['action'] == 'group.todo.update'),
      everyElement(containsPair('target_id', group)),
    );
  });

  test('assignee must be an active current member', () async {
    for (final assignee in [
      ids['outsider']!.value,
      ids['disabled']!.value,
      'ghost-account',
    ]) {
      final response = await send(
        'POST',
        Routes.groupTodos,
        body: {'title': '指派', 'assigneeAccountId': assignee},
      );
      expect(response.status, 400, reason: assignee);
    }
    expect(await db.query('SELECT * FROM group_todos'), isEmpty);

    final created = await createTodo(
      title: '指派给成员',
      assignee: ids['sender']!.value,
    );
    expect(created['assigneeAccountId'], ids['sender']!.value);

    final assigned = await send(
      'PATCH',
      Routes.groupTodo,
      todo: created['id'] as String,
      body: {'assigneeAccountId': ids['third']!.value},
    );
    expect(assigned.status, 200);
    expect(
      (assigned.json as Map<String, Object?>)['assigneeAccountId'],
      ids['third']!.value,
    );

    final cleared = await send(
      'PATCH',
      Routes.groupTodo,
      todo: created['id'] as String,
      body: {'assigneeAccountId': null},
    );
    expect(cleared.status, 200);
    expect(
      (cleared.json as Map<String, Object?>).containsKey('assigneeAccountId'),
      isFalse,
    );

    final reAssigned = await send(
      'PATCH',
      Routes.groupTodo,
      todo: created['id'] as String,
      body: {'assigneeAccountId': ids['disabled']!.value},
    );
    expect(reAssigned.status, 400);
  });

  test('only creator or group owner edits fields', () async {
    final created = await createTodo(actor: 'sender', title: '创建者待办');
    final id = created['id'] as String;
    final sealedBefore =
        (await db.query('SELECT * FROM group_todos')).single['title'];

    final forbidden = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'third',
      todo: id,
      body: {'title': '别人改标题'},
    );
    expect(forbidden.status, 403);
    expect(
      (await db.query('SELECT * FROM group_todos')).single['title'],
      sealedBefore,
    );

    final edited = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'sender',
      todo: id,
      body: {
        'title': '创建者改标题',
        'note': '创建者备注',
        'assigneeAccountId': ids['third']!.value,
        'dueAt': '2026-12-01T00:00:00Z',
      },
    );
    expect(edited.status, 200);
    final editedJson = edited.json as Map<String, Object?>;
    expect(editedJson['title'], '创建者改标题');
    expect(editedJson['note'], '创建者备注');
    expect(editedJson['assigneeAccountId'], ids['third']!.value);
    expect(editedJson['dueAt'], '2026-12-01T00:00:00.000Z');
    final raw = (await db.query('SELECT * FROM group_todos')).single;
    expect(raw['title'] as String, isNot(contains('创建者改标题')));
    expect(raw['note'] as String, isNot(contains('创建者备注')));

    final ownerEdit = await send(
      'PATCH',
      Routes.groupTodo,
      todo: id,
      body: {'title': '群主改标题'},
    );
    expect(ownerEdit.status, 200);
    expect(
      (ownerEdit.json as Map<String, Object?>)['title'],
      '群主改标题',
    );

    final anyMemberStatus = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'third',
      todo: id,
      body: {'status': 'done'},
    );
    expect(anyMemberStatus.status, 200);
    expect(
      (anyMemberStatus.json as Map<String, Object?>)['status'],
      'done',
    );
  });

  test('mixed bodies and malformed input are rejected without mutation',
      () async {
    final created = await createTodo(title: '原始标题');
    final id = created['id'] as String;
    final auditsBefore = (await auditRows()).length;

    final mixed = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'sender',
      todo: id,
      body: {'status': 'done', 'title': '无权修改'},
    );
    expect(mixed.status, 403);
    final raw = (await db.query('SELECT * FROM group_todos')).single;
    expect(raw['status'], 'open');
    expect(await auditRows(), hasLength(auditsBefore));

    for (final body in <Object?>[
      null,
      <String, Object?>{},
      <Object?>[],
      'text',
      {'status': 'other'},
      {'status': 1},
      {'title': 7},
      {'title': '   '},
      {'title': 'x' * 201},
      {'note': 7},
      {'note': 'x' * 1001},
      {'assigneeAccountId': 7},
      {'dueAt': 7},
      {'dueAt': '2026-11-20'},
      {'dueAt': '2026-11-20T09:00:00'},
      {'extra': 1},
      {'status': 'done', 'extra': 1},
    ]) {
      final response = await send(
        'PATCH',
        Routes.groupTodo,
        todo: id,
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    for (final body in <Object?>[
      null,
      <String, Object?>{},
      <Object?>[],
      'text',
      {'title': 7},
      {'title': 'x' * 201},
      {'title': 'ok', 'note': 7},
      {'title': 'ok', 'assigneeAccountId': 7},
      {'title': 'ok', 'dueAt': 'not-a-time'},
      {'title': 'ok', 'actorAccountId': ids['owner']!.value},
      {'title': 'ok', 'conversationId': group},
    ]) {
      final response = await send('POST', Routes.groupTodos, body: body);
      expect(response.status, 400, reason: '$body');
    }
    for (final query in <Map<String, String>>[
      {'bogus': '1'},
      {'limit': '0'},
      {'limit': '51'},
      {'limit': 'x'},
      {'status': 'bogus'},
    ]) {
      final response = await send(
        'GET',
        Routes.groupTodos,
        query: query,
      );
      expect(response.status, 400, reason: '$query');
    }
    expect(
      (await send('GET', Routes.groupTodos, conversation: 'bad%2Fid')).status,
      400,
    );
    expect((await db.query('SELECT * FROM group_todos')).length, 1);

    final nonMember = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'outsider',
      todo: id,
      body: {'status': 'done'},
    );
    expect(nonMember.status, 404);
    expect(
      (await db.query('SELECT * FROM group_todos')).single['status'],
      'open',
    );
  });

  test('deletes are limited to creator or group owner', () async {
    final ownerTodo = await createTodo(title: '群主创建');
    final senderTodo = await createTodo(actor: 'sender', title: '成员创建');
    final ownerTodoId = ownerTodo['id'] as String;
    final senderTodoId = senderTodo['id'] as String;

    for (final (actor, id) in [
      ('third', ownerTodoId),
      ('third', senderTodoId),
    ]) {
      final response = await send(
        'DELETE',
        Routes.groupTodo,
        actor: actor,
        todo: id,
      );
      expect(response.status, 403, reason: '$actor $id');
    }
    expect((await db.query('SELECT * FROM group_todos')).length, 2);

    final creatorDelete = await send(
      'DELETE',
      Routes.groupTodo,
      actor: 'sender',
      todo: senderTodoId,
    );
    expect(creatorDelete.status, 200);
    expect(creatorDelete.json, {'deleted': true});
    final ownerDelete = await send(
      'DELETE',
      Routes.groupTodo,
      todo: ownerTodoId,
    );
    expect(ownerDelete.status, 200);
    expect(await db.query('SELECT * FROM group_todos'), isEmpty);

    final another = await createTodo(title: '再建一条');
    final nonMemberDelete = await send(
      'DELETE',
      Routes.groupTodo,
      actor: 'outsider',
      todo: another['id'] as String,
    );
    expect(nonMemberDelete.status, 404);
    expect((await db.query('SELECT * FROM group_todos')).length, 1);
    expect((await auditRows()).map((row) => row['action']), [
      'group.todo.create',
      'group.todo.create',
      'group.todo.delete',
      'group.todo.delete',
      'group.todo.create',
    ]);
  });

  test('status filters and ordering follow created_at DESC', () async {
    final first = await createTodo(title: '第一');
    clock.advance(const Duration(seconds: 1));
    final second = await createTodo(title: '第二');
    clock.advance(const Duration(seconds: 1));
    final third = await createTodo(title: '第三');

    Future<List<Object?>> idsFor(Map<String, String> query) async {
      final listed = await listTodos(query: query);
      return [
        for (final item in listed['items']! as List<Object?>)
          (item! as Map<String, Object?>)['id'],
      ];
    }

    expect(await idsFor({}), [third['id'], second['id'], first['id']]);
    expect(await idsFor({'limit': '2'}), [third['id'], second['id']]);
    expect(await idsFor({'limit': '1'}), [third['id']]);

    final done = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'sender',
      todo: second['id'] as String,
      body: {'status': 'done'},
    );
    expect(done.status, 200);
    expect(await idsFor({}), [third['id'], first['id']]);
    expect(await idsFor({'status': 'done'}), [second['id']]);
    expect(await idsFor({'status': 'all'}), [
      third['id'],
      second['id'],
      first['id'],
    ]);
  });

  test('history_visibility=joined hides todos created before joining', () async {
    final early = await createTodo(
      conversation: joinedGroup,
      title: '加入前的待办',
    );
    final earlyAll = await createTodo(title: '全员可见的旧待办');
    clock.advance(const Duration(minutes: 5));
    await addMember(joinedGroup, 'late');
    await addMember(group, 'late');

    final lateList = await listTodos(actor: 'late', conversation: joinedGroup);
    expect(lateList['items'], isEmpty);
    final hiddenUpdate = await send(
      'PATCH',
      Routes.groupTodo,
      actor: 'late',
      conversation: joinedGroup,
      todo: early['id'] as String,
      body: {'status': 'done'},
    );
    expect(hiddenUpdate.status, 404);
    final hiddenDelete = await send(
      'DELETE',
      Routes.groupTodo,
      actor: 'late',
      conversation: joinedGroup,
      todo: early['id'] as String,
    );
    expect(hiddenDelete.status, 404);
    final creatorList = await listTodos(
      actor: 'sender',
      conversation: joinedGroup,
    );
    expect((creatorList['items']! as List<Object?>), hasLength(1));

    final visibleAll = await listTodos(actor: 'late');
    expect(visibleAll['items'], [
      containsPair('id', earlyAll['id']),
    ]);

    final lateCreated = await createTodo(
      actor: 'late',
      conversation: joinedGroup,
      title: '加入后的待办',
    );
    final lateAfter = await listTodos(actor: 'late', conversation: joinedGroup);
    expect(lateAfter['items'], [
      containsPair('id', lateCreated['id']),
    ]);
    expect((await db.query('SELECT * FROM group_todos')).length, 3);
  });

  test('cached principal cannot authorize another account or revoked bearer',
      () async {
    final created = await createTodo(title: '鉴权');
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
          Routes.groupTodos,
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
        Routes.groupTodos,
        through: cached,
      )).status,
      401,
    );
    expect((await db.query('SELECT * FROM group_todos')).length, 1);
    final freshLogin = (await accounts.login(
      ids['owner']!,
      secret,
      deviceName: 'owner fresh device',
    )).value.accessToken;
    final stillThere = await send(
      'DELETE',
      Routes.groupTodo,
      bearer: freshLogin,
      todo: created['id'] as String,
    );
    expect(stillThere.status, 200);
  });
}