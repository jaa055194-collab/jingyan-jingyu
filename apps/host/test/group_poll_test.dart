import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/audit/audit_log.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/group_tools/group_collab_migrations.dart';
import 'package:jingyu_host/src/social/group_tools/group_collab_routes.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async =>
      'test:$password';

  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

void main() {
  late Directory directory;
  late List<Migration> migrations;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late ConversationService conversations;
  late FakeClock clock;
  late InMemoryAuditLog audit;
  late Pipeline pipeline;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  late String group;
  late String joinedGroup;
  var serial = 0;
  const password = 'group-poll-test-passphrase';

  Pipeline mounted({Principal? cachedPrincipal}) {
    final router = Router();
    mountGroupCollabRoutes(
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
    String poll = 'poll-1',
    Object? body,
    Map<String, String> query = const {},
    String? bearer,
    Pipeline? through,
  }) => (through ?? pipeline).handle(
    HostRequest(
      method: method,
      path: route
          .replaceFirst('{conversationId}', conversation ?? group)
          .replaceFirst('{pollId}', poll),
      query: query,
      headers: {'authorization': 'Bearer ${bearer ?? tokens[actor]}'},
      body: body,
    ),
  );

  Future<Map<String, Object?>> createPoll({
    String actor = 'owner',
    String? conversation,
    Map<String, Object?> body = const {
      'question': '周末团建去哪里？',
      'options': ['爬山', '看电影', '吃火锅'],
    },
  }) async {
    final response = await send(
      'POST',
      Routes.groupPolls,
      actor: actor,
      conversation: conversation,
      body: body,
    );
    expect(response.status, 201);
    return response.json as Map<String, Object?>;
  }

  Future<Map<String, Object?>> detailOf(String pollId, {String actor = 'owner'}) async {
    final response = await send(
      'GET',
      Routes.groupPoll,
      actor: actor,
      poll: pollId,
    );
    expect(response.status, 200);
    return response.json as Map<String, Object?>;
  }

  setUp(() async {
    serial = 0;
    directory = await Directory.systemTemp.createTemp('group-poll-');
    migrations = [
      ...allMigrations,
      ...accountsMigrations,
      ...socialMigrations,
      privateConversationMigration,
      ...groupCollabMigrations,
    ];
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: migrations,
    );
    clock = FakeClock(DateTime.utc(2026, 11, 14, 9));
    cipher = AesGcmColumnCipher(List<int>.filled(32, 7));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ids = {};
    tokens = {};
    ids['owner'] = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    tokens['owner'] = (await accounts.login(
      ids['owner']!,
      password,
      deviceName: 'owner device',
    )).value.accessToken;
    final admin = (await accounts.scope(tokens['owner']!)).value;
    for (final name in ['sender', 'third', 'late', 'outsider']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    conversations = ConversationService(
      database: db,
      clock: clock,
      headSeq: (tx, conversationId) async => 0,
      accountExists: (tx, id) async =>
          (await tx.query(
            'SELECT id FROM account WHERE id = ? AND disabled = 0',
            [id],
          )).isNotEmpty,
      newId: () => 'group-${++serial}',
    );
    group = (await conversations.createGroup(
      ownerAccountId: ids['owner']!.value,
      name: 'Group',
    )).value.id;
    joinedGroup = (await conversations.createGroup(
      ownerAccountId: ids['owner']!.value,
      name: 'Joined group',
      historyVisibility: HistoryVisibility.joined,
    )).value.id;
    for (final name in ['sender', 'third']) {
      for (final conversation in [group, joinedGroup]) {
        expect(
          (await conversations.addMember(
            actorAccountId: ids['owner']!.value,
            conversationId: conversation,
            memberAccountId: ids[name]!.value,
          )).isOk,
          isTrue,
        );
      }
    }
    audit = InMemoryAuditLog();
    pipeline = mounted();
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('create seals question/options at rest and returns host authority', () async {
    final closesAt = clock.now().toUtc().add(const Duration(days: 3));
    final created = await createPoll(
      body: {
        'question': '周末团建去哪里？',
        'options': ['爬山', '看电影', '吃火锅'],
        'multiSelect': true,
        'anonymous': false,
        'closesAt': closesAt.toIso8601String(),
      },
    );
    final pollId = created['id'] as String;
    expect(created['conversationId'], group);
    expect(created['creatorId'], ids['owner']!.value);
    expect(created['question'], '周末团建去哪里？');
    expect(created['options'], ['爬山', '看电影', '吃火锅']);
    expect(created['multiSelect'], isTrue);
    expect(created['anonymous'], isFalse);
    expect(created['status'], 'open');
    expect(created['totalVotes'], 0);
    expect(created['counts'], [0, 0, 0]);
    expect(created['myChoice'], isEmpty);
    expect(created['closesAt'], closesAt.toIso8601String());
    expect(created['closedAt'], isNull);
    expect(created['createdAt'], clock.now().toUtc().toIso8601String());
    expect(created['voters'], isEmpty);

    final rows = await db.query('SELECT * FROM group_polls');
    expect(rows, hasLength(1));
    final raw = rows.single;
    expect(raw['question'] as String, startsWith('v1:'));
    expect(raw['options'] as String, startsWith('v1:'));
    expect(raw['question'] as String, isNot(contains('团建')));
    expect(raw['options'] as String, isNot(contains('爬山')));
    expect(raw['options'] as String, isNot(contains('看电影')));

    final entries = await audit.forTarget('groupPoll', pollId);
    expect(entries, hasLength(1));
    expect(entries.single.action, 'group.poll.create');
    expect(entries.single.actorId, ids['owner']!.value);
    expect(entries.single.targetKind, 'groupPoll');
    expect(entries.single.meta, {'conversationId': group});
    final encoded = jsonEncode([for (final entry in entries) entry.meta]);
    expect(encoded, isNot(contains('团建')));
    expect(encoded, isNot(contains('爬山')));

    expect(
      await db.query(
        'SELECT version FROM schema_migrations WHERE version IN (320, 321) ORDER BY version',
      ),
      [
        {'version': 320},
        {'version': 321},
      ],
    );
  });

  test('create validates question, options, deadline and body whitelist', () async {
    final tooLongQuestion = List.filled(201, '问').join();
    final tooLongOption = List.filled(101, '选').join();
    final cases = <Map<String, Object?>>[
      {'question': '', 'options': ['A', 'B']},
      {'question': '   ', 'options': ['A', 'B']},
      {'question': tooLongQuestion, 'options': ['A', 'B']},
      {'question': 'Q', 'options': ['A']},
      {'question': 'Q', 'options': ['A', 'B', 'C', 'D', 'E', 'F', 'G', 'H', 'I', 'J', 'K']},
      {'question': 'Q', 'options': ['A', 'A']},
      {'question': 'Q', 'options': ['A ', 'A']},
      {'question': 'Q', 'options': ['A', ' ']},
      {'question': 'Q', 'options': ['A', tooLongOption]},
      {'question': 'Q', 'options': 'AB'},
      {'question': 'Q', 'options': [1, 2]},
      {'question': 'Q', 'options': ['A', 'B'], 'extra': true},
      {'question': 'Q', 'options': ['A', 'B'], 'multiSelect': 'yes'},
      {'question': 'Q', 'options': ['A', 'B'], 'anonymous': 1},
      {'question': 'Q', 'options': ['A', 'B'], 'closesAt': 'tomorrow'},
      {'question': 'Q', 'options': ['A', 'B'], 'closesAt': '2026-11-20T00:00:00'},
      {
        'question': 'Q',
        'options': ['A', 'B'],
        'closesAt': clock.now().toUtc().subtract(const Duration(minutes: 1)).toIso8601String(),
      },
      {
        'question': 'Q',
        'options': ['A', 'B'],
        'closesAt': clock.now().toUtc().add(const Duration(days: 366)).toIso8601String(),
      },
      {'question': 7, 'options': ['A', 'B']},
      {'question': 'Q'},
    ];
    for (final body in cases) {
      final response = await send('POST', Routes.groupPolls, body: body);
      expect(response.status, 400, reason: '$body');
    }
    final valid = {'question': 'Valid', 'options': ['A', 'B']};
    expect(
      (await send('POST', Routes.groupPolls, actor: 'outsider', body: valid)).status,
      404,
    );
    expect(
      (await send(
        'POST',
        Routes.groupPolls,
        conversation: 'no-such-group',
        body: valid,
      )).status,
      404,
    );
    expect(await db.query('SELECT * FROM group_polls'), isEmpty);
    expect(audit.entries, isEmpty);
  });

  test('votes replace atomically and counts are computed by the host', () async {
    final created = await createPoll(body: {
      'question': '午餐吃什么？',
      'options': ['面', '饭', '沙拉'],
    });
    final pollId = created['id'] as String;

    var response = await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [0]},
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['totalVotes'], 1);
    expect(detail['counts'], [1, 0, 0]);
    expect(detail['myChoice'], [0]);
    expect((detail['voters'] as List).single, {
      'accountId': ids['owner']!.value,
      'choice': [0],
      'at': clock.now().toUtc().toIso8601String(),
    });

    clock.advance(const Duration(minutes: 1));
    response = await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [2]},
    );
    detail = response.json as Map<String, Object?>;
    expect(detail['totalVotes'], 1);
    expect(detail['counts'], [0, 0, 1]);
    expect(detail['myChoice'], [2]);
    expect(await db.query('SELECT * FROM group_poll_votes'), hasLength(1));

    response = await send(
      'POST',
      Routes.groupPollVotes,
      actor: 'sender',
      poll: pollId,
      body: {'choice': [0]},
    );
    detail = response.json as Map<String, Object?>;
    expect(detail['totalVotes'], 2);
    expect(detail['counts'], [1, 0, 1]);
    expect(detail['myChoice'], [0]);
    expect((detail['voters'] as List), hasLength(2));

    final ownerView = await detailOf(pollId);
    expect(ownerView['myChoice'], [2]);
    expect(ownerView['counts'], [1, 0, 1]);
    final senderView = await detailOf(pollId, actor: 'sender');
    expect(senderView['myChoice'], [0]);

    for (final choice in <Object?>[
      <Object?>[],
      [3],
      [-1],
      [0, 1],
      ['0'],
      [0.0],
      null,
    ]) {
      final body = <String, Object?>{'choice': choice};
      expect(
        (await send('POST', Routes.groupPollVotes, poll: pollId, body: body)).status,
        400,
        reason: '$choice',
      );
    }
    expect(
      (await send(
        'POST',
        Routes.groupPollVotes,
        poll: pollId,
        body: {'choice': [0], 'actorAccountId': ids['owner']!.value},
      )).status,
      400,
    );

    final rawVote = (await db.query(
      'SELECT choice FROM group_poll_votes WHERE voter_id = ?',
      [ids['owner']!.value],
    )).single['choice'] as String;
    expect(rawVote, startsWith('v1:'));
    final voteAudits = (await audit.forTarget('groupPoll', pollId))
        .where((entry) => entry.action == 'group.poll.vote')
        .toList();
    expect(voteAudits, hasLength(3));
    final encoded = jsonEncode([for (final entry in voteAudits) entry.meta]);
    expect(encoded, isNot(contains('面')));
    expect(encoded, isNot(contains('choice')));
  });

  test('multi-select enforces range, uniqueness and ascending order', () async {
    final created = await createPoll(body: {
      'question': '多选',
      'options': ['A', 'B', 'C', 'D'],
      'multiSelect': true,
    });
    final pollId = created['id'] as String;
    var response = await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [0, 2]},
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['myChoice'], [0, 2]);
    expect(detail['counts'], [1, 0, 1, 0]);
    for (final choice in <List<int>>[
      [0, 0],
      [2, 1],
      [0, 1, 2, 3, 4],
      [4],
      [0, 1, 2, 3, 3],
    ]) {
      expect(
        (await send(
          'POST',
          Routes.groupPollVotes,
          poll: pollId,
          body: {'choice': choice},
        )).status,
        400,
        reason: '$choice',
      );
    }
    // Replaces the previous multi-select with another valid subset.
    response = await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [1]},
    );
    expect(response.status, 200);
    detail = response.json as Map<String, Object?>;
    expect(detail['myChoice'], [1]);
    expect(detail['counts'], [0, 1, 0, 0]);
  });

  test('deadline closes voting but counts stay readable', () async {
    final closesAt = clock.now().toUtc().add(const Duration(minutes: 1));
    final created = await createPoll(body: {
      'question': '截止测试',
      'options': ['A', 'B'],
      'closesAt': closesAt.toIso8601String(),
    });
    final pollId = created['id'] as String;
    expect(
      (await send(
        'POST',
        Routes.groupPollVotes,
        poll: pollId,
        body: {'choice': [0]},
      )).status,
      200,
    );
    clock.advance(const Duration(minutes: 5));
    expect(
      (await send(
        'POST',
        Routes.groupPollVotes,
        actor: 'sender',
        poll: pollId,
        body: {'choice': [1]},
      )).status,
      409,
    );
    expect(
      (await send('DELETE', Routes.groupPollVotes, poll: pollId)).status,
      409,
    );
    final detail = await detailOf(pollId);
    expect(detail['status'], 'closed');
    expect(detail['closedAt'], isNull);
    expect(detail['totalVotes'], 1);
    expect(detail['counts'], [1, 0]);
    expect(detail['closesAt'], closesAt.toIso8601String());
  });

  test('close: creator or owner only, repeat close is idempotent', () async {
    final bySender = await createPoll(
      actor: 'sender',
      body: {'question': '关票', 'options': ['A', 'B']},
    );
    final pollId = bySender['id'] as String;
    expect(
      (await send(
        'PATCH',
        Routes.groupPoll,
        actor: 'third',
        poll: pollId,
        body: {'action': 'close'},
      )).status,
      403,
    );
    for (final body in <Object?>[null, {}, {'action': 'open'}, {'action': 'close', 'x': 1}]) {
      expect(
        (await send('PATCH', Routes.groupPoll, actor: 'sender', poll: pollId, body: body)).status,
        400,
        reason: '$body',
      );
    }
    var response = await send(
      'PATCH',
      Routes.groupPoll,
      actor: 'sender',
      poll: pollId,
      body: {'action': 'close'},
    );
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['status'], 'closed');
    expect(detail['closedAt'], clock.now().toUtc().toIso8601String());

    response = await send(
      'PATCH',
      Routes.groupPoll,
      actor: 'sender',
      poll: pollId,
      body: {'action': 'close'},
    );
    expect(response.status, 200);
    detail = response.json as Map<String, Object?>;
    expect(detail['status'], 'closed');

    final closeAudits = (await audit.forTarget('groupPoll', pollId))
        .where((entry) => entry.action == 'group.poll.close');
    expect(closeAudits, hasLength(1));

    expect(
      (await send(
        'POST',
        Routes.groupPollVotes,
        poll: pollId,
        body: {'choice': [0]},
      )).status,
      409,
    );

    // The group owner may close another member's poll.
    final byOther = await createPoll(
      actor: 'third',
      body: {'question': '群主关票', 'options': ['A', 'B']},
    );
    expect(
      (await send(
        'PATCH',
        Routes.groupPoll,
        poll: byOther['id'] as String,
        body: {'action': 'close'},
      )).status,
      200,
    );
  });

  test('revoking a vote is idempotent and audited once', () async {
    final created = await createPoll();
    final pollId = created['id'] as String;
    await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [1]},
    );
    var response = await send('DELETE', Routes.groupPollVotes, poll: pollId);
    expect(response.status, 200);
    var detail = response.json as Map<String, Object?>;
    expect(detail['totalVotes'], 0);
    expect(detail['myChoice'], isEmpty);
    response = await send('DELETE', Routes.groupPollVotes, poll: pollId);
    expect(response.status, 200);
    detail = response.json as Map<String, Object?>;
    expect(detail['totalVotes'], 0);
    final revokes = (await audit.forTarget('groupPoll', pollId))
        .where((entry) => entry.action == 'group.poll.vote.revoke');
    expect(revokes, hasLength(1));
  });

  test('non-members get 404 everywhere and change nothing', () async {
    final created = await createPoll();
    final pollId = created['id'] as String;
    final requests = <(String, String, Object?)>[
      ('GET', Routes.groupPolls, null),
      ('GET', Routes.groupPoll, null),
      ('POST', Routes.groupPollVotes, {'choice': [0]}),
      ('DELETE', Routes.groupPollVotes, null),
      ('PATCH', Routes.groupPoll, {'action': 'close'}),
    ];
    for (final request in requests) {
      expect(
        (await send(
          request.$1,
          request.$2,
          actor: 'outsider',
          poll: pollId,
          body: request.$3,
        )).status,
        404,
        reason: '${request.$1} ${request.$2}',
      );
    }
    expect(
      (await send('GET', Routes.groupPoll, poll: 'missing-poll')).status,
      404,
    );
    expect(
      (await send('GET', Routes.groupPolls, conversation: 'no-group')).status,
      404,
    );
    expect(await db.query('SELECT * FROM group_poll_votes'), isEmpty);
    expect(
      (await db.query('SELECT closed_at FROM group_polls')).single['closed_at'],
      isNull,
    );
  });

  test("history_visibility='joined' hides polls created before joining", () async {
    final created = await createPoll(
      conversation: joinedGroup,
      body: {'question': '加入前', 'options': ['A', 'B']},
    );
    final pollId = created['id'] as String;
    clock.advance(const Duration(minutes: 5));
    expect(
      (await conversations.addMember(
        actorAccountId: ids['owner']!.value,
        conversationId: joinedGroup,
        memberAccountId: ids['late']!.value,
      )).isOk,
      isTrue,
    );
    expect(
      (await send('GET', Routes.groupPolls, actor: 'late', conversation: joinedGroup)).json,
      {'items': <Object?>[]},
    );
    for (final request in <(String, Object?)>[
      ('GET', null),
      ('POST', {'choice': [0]}),
      ('PATCH', {'action': 'close'}),
    ]) {
      final route = request.$1 == 'PATCH' ? Routes.groupPoll : request.$1 == 'POST' ? Routes.groupPollVotes : Routes.groupPoll;
      expect(
        (await send(
          request.$1,
          route,
          actor: 'late',
          conversation: joinedGroup,
          poll: pollId,
          body: request.$2,
        )).status,
        404,
        reason: request.$1,
      );
    }
    expect(
      (await send(
        'GET',
        Routes.groupPoll,
        actor: 'sender',
        conversation: joinedGroup,
        poll: pollId,
      )).status,
      200,
    );
    final newer = await createPoll(
      actor: 'late',
      conversation: joinedGroup,
      body: {'question': '加入后', 'options': ['X', 'Y']},
    );
    final visible = (await send(
      'GET',
      Routes.groupPolls,
      actor: 'late',
      conversation: joinedGroup,
    )).json as Map<String, Object?>;
    expect([for (final item in visible['items'] as List) (item as Map)['id']], [newer['id']]);
  });

  test('list is newest first and limit/query/bodies are validated', () async {
    final first = await createPoll(body: {'question': '第一个', 'options': ['A', 'B']});
    clock.advance(const Duration(minutes: 1));
    final second = await createPoll(body: {'question': '第二个', 'options': ['A', 'B']});
    final list = (await send('GET', Routes.groupPolls)).json as Map<String, Object?>;
    expect([
      for (final item in list['items'] as List) (item as Map)['id'],
    ], [second['id'], first['id']]);
    expect(
      ((list['items'] as List).first as Map)['status'],
      'open',
    );
    for (final limit in ['0', '51', 'abc', '-1', '1.5']) {
      expect(
        (await send('GET', Routes.groupPolls, query: {'limit': limit})).status,
        400,
        reason: limit,
      );
    }
    expect(
      (await send('GET', Routes.groupPolls, query: {'unknown': '1'})).status,
      400,
    );
    expect(
      (await send('GET', Routes.groupPolls, query: {'limit': '1'})).status,
      200,
    );
    expect(
      (await send('GET', Routes.groupPolls, body: <String, Object?>{})).status,
      400,
    );
    expect(
      (await send('GET', Routes.groupPoll, poll: first['id'] as String, query: {'limit': '1'})).status,
      400,
    );
    for (final conversation in ['bad%2Fid']) {
      expect(
        (await send('GET', Routes.groupPolls, conversation: conversation)).status,
        400,
        reason: conversation,
      );
    }
    // An empty path segment cannot match the route at all (uniform 404).
    expect(
      (await send('GET', Routes.groupPolls, conversation: '')).status,
      404,
    );
  });

  test('anonymous polls never expose voters', () async {
    final created = await createPoll(body: {
      'question': '匿名投票',
      'options': ['A', 'B'],
      'anonymous': true,
    });
    final pollId = created['id'] as String;
    final voted = (await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [0]},
    )).json as Map<String, Object?>;
    expect(voted.containsKey('voters'), isFalse);
    expect(voted['totalVotes'], 1);
    final mine = await detailOf(pollId);
    expect(mine.containsKey('voters'), isFalse);
    expect(mine['myChoice'], [0]);
    final other = await detailOf(pollId, actor: 'sender');
    expect(other.containsKey('voters'), isFalse);
    expect(other['myChoice'], isEmpty);
    expect(other['counts'], [1, 0]);
  });

  test('sealed polls survive a database restart unchanged', () async {
    final created = await createPoll(body: {
      'question': '重启后仍在',
      'options': ['甲', '乙'],
      'multiSelect': true,
    });
    final pollId = created['id'] as String;
    await send(
      'POST',
      Routes.groupPollVotes,
      poll: pollId,
      body: {'choice': [1]},
    );
    final before = await detailOf(pollId);
    await db.close();
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: migrations,
    );
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    pipeline = mounted();
    final after = await detailOf(pollId);
    expect(after, before);
    expect(after['question'], '重启后仍在');
    expect(after['counts'], [0, 1]);
    expect(after['myChoice'], [1]);
  });

  test('every request re-checks the live bearer, not just the principal', () async {
    final created = await createPoll();
    final pollId = created['id'] as String;
    final principal = (await accounts.authenticate(tokens['owner']!))!;
    final cached = mounted(cachedPrincipal: principal);
    for (final bearer in [tokens['sender']!, tokens['third']!, 'invalid']) {
      expect(
        (await send('GET', Routes.groupPoll, poll: pollId, bearer: bearer, through: cached)).status,
        401,
        reason: bearer,
      );
    }
    final secondDevice = (await accounts.login(
      ids['owner']!,
      password,
      deviceName: 'second owner device',
    )).value.accessToken;
    expect(
      (await send('GET', Routes.groupPoll, poll: pollId, bearer: secondDevice, through: cached)).status,
      401,
    );
    final owner = (await accounts.scope(tokens['owner']!)).value;
    expect(
      (await owner.devices.revoke(ids['owner']!, DeviceId.parse(principal.deviceId))).isOk,
      isTrue,
    );
    expect(
      (await send('GET', Routes.groupPoll, poll: pollId, through: cached)).status,
      401,
    );
    expect(await db.query('SELECT * FROM group_poll_votes'), isEmpty);
  });
}
