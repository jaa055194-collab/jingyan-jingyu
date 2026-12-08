import 'package:client_flutter/net/group_collab_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

/// A recording [HostConnection] double: never touches a socket, returns the
/// queued JSON body, and records the exact wire request.
class _FakeConnection extends HostConnection {
  _FakeConnection() : super(Uri.parse('http://127.0.0.1:9'), 'token');

  final calls =
      <
        ({
          String method,
          String path,
          Map<String, Object?>? body,
          Map<String, String>? query,
        })
      >[];
  Map<String, Object?> body = const {};
  Object? error;

  void _record(
    String method,
    String path,
    Map<String, Object?>? body,
    Map<String, String>? query,
  ) {
    calls.add((method: method, path: path, body: body, query: query));
    if (error case final Object failure) throw failure;
  }

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    _record(method, path, body, query);
    return this.body;
  }

  @override
  Future<Map<String, Object?>> getBoundedJson(
    String path, {
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    _record('GET', path, null, null);
    return body;
  }

  @override
  Future<Map<String, Object?>> getBoundedJsonWithQuery(
    String path, {
    required Map<String, String> query,
    required int maxResponseBytes,
    HostReadCancellation? cancellation,
  }) async {
    _record('GET', path, null, query);
    return body;
  }
}

Map<String, Object?> pollJson({
  String id = 'poll-1',
  String question = '周末去哪里',
  int totalVotes = 3,
  List<int> counts = const [1, 2],
  List<int> myChoice = const [0],
  bool multiSelect = false,
  bool anonymous = false,
  String? closesAt,
  String? closedAt,
  String status = 'open',
}) => {
  'id': id,
  'conversationId': 'conv-1',
  'creatorId': 'alice',
  'question': question,
  'options': ['山顶', '海边'],
  'multiSelect': multiSelect,
  'anonymous': anonymous,
  'closesAt': closesAt,
  'closedAt': closedAt,
  'status': status,
  'createdAt': '2026-11-30T04:00:00.000Z',
  'totalVotes': totalVotes,
  'counts': counts,
  'myChoice': myChoice,
};

Map<String, Object?> chainJson({
  String id = 'chain-1',
  int entryCount = 1,
  Map<String, Object?>? myEntry,
}) => {
  'id': id,
  'conversationId': 'conv-1',
  'creatorId': 'alice',
  'title': '周末爬山报名',
  'note': '早上八点集合',
  'closesAt': null,
  'closedAt': null,
  'status': 'open',
  'createdAt': '2026-11-30T04:00:00.000Z',
  'entryCount': entryCount,
  'myEntry': myEntry,
};

Map<String, Object?> chainEntryJson({
  String id = 'entry-1',
  String accountId = 'alice',
  String text = '我参加',
  int position = 1,
}) => {
  'id': id,
  'accountId': accountId,
  'text': text,
  'position': position,
  'createdAt': '2026-11-30T04:01:00.000Z',
  'updatedAt': '2026-11-30T04:01:00.000Z',
};

Map<String, Object?> todoJson({
  String id = 'todo-1',
  String status = 'open',
  String? completedBy,
  String? completedAt,
}) => {
  'id': id,
  'conversationId': 'conv-1',
  'creatorId': 'alice',
  'title': '买水果',
  'note': null,
  'assigneeAccountId': 'bob',
  'dueAt': null,
  'status': status,
  'completedBy': completedBy,
  'completedAt': completedAt,
  'createdAt': '2026-11-30T04:00:00.000Z',
  'updatedAt': '2026-11-30T04:00:00.000Z',
};

void main() {
  group('PollSummary / PollDetail parsing', () {
    test('parses a strict summary and keeps host authoritative counts', () {
      final poll = PollSummary.fromJson(pollJson());
      expect(poll.id, 'poll-1');
      expect(poll.question, '周末去哪里');
      expect(poll.options, ['山顶', '海边']);
      expect(poll.counts, [1, 2]);
      expect(poll.totalVotes, 3);
      expect(poll.myChoice, [0]);
      expect(poll.closed, isFalse);
      expect(poll.voted, isTrue);
      expect(poll.createdAt.isUtc, isTrue);
    });

    test('detail parses voters and is empty for anonymous polls', () {
      final detail = PollDetail.fromJson({
        ...pollJson(),
        'voters': [
          {
            'accountId': 'alice',
            'choice': [0],
            'at': '2026-11-30T04:05:00.000Z',
          },
        ],
      });
      expect(detail.voters.single.accountId, 'alice');
      expect(detail.voters.single.choice, [0]);

      final anonymous = PollDetail.fromJson({
        ...pollJson(anonymous: true),
        'voters': null,
      });
      expect(anonymous.voters, isEmpty);
    });

    test('rejects unknown fields, bad counts and out-of-range choices', () {
      expect(
        () => PollSummary.fromJson({...pollJson(), 'secret': 1}),
        throwsFormatException,
      );
      expect(
        () => PollSummary.fromJson(pollJson(counts: [1])),
        throwsFormatException,
      );
      expect(
        () => PollSummary.fromJson(pollJson(myChoice: [2])),
        throwsFormatException,
      );
      expect(
        () => PollSummary.fromJson(pollJson(question: ' ')),
        throwsFormatException,
      );
      expect(
        () => PollSummary.fromJson(
          pollJson()..remove('createdAt'),
        ),
        throwsFormatException,
      );
      expect(
        () => PollSummary.fromJson(pollJson(closesAt: '2026-11-30 12:00')),
        throwsFormatException,
      );
      expect(
        () => PollDetail.fromJson({
          ...pollJson(anonymous: true),
          'voters': const [],
        }),
        throwsFormatException,
      );
    });
  });

  group('ChainSummary / ChainDetail parsing', () {
    test('parses summary with my entry and detail order', () {
      final summary = ChainSummary.fromJson(
        chainJson(
          myEntry: {'id': 'entry-1', 'text': '我参加', 'position': 1},
        ),
      );
      expect(summary.title, '周末爬山报名');
      expect(summary.myEntry?.position, 1);
      expect(summary.entryCount, 1);

      final detail = ChainDetail.fromJson({
        ...chainJson(
          entryCount: 2,
          myEntry: {'id': 'entry-1', 'text': '我参加', 'position': 1},
        ),
        'entries': [
          chainEntryJson(),
          chainEntryJson(id: 'entry-2', accountId: 'bob', text: '我也来', position: 2),
        ],
      });
      expect(detail.entries.map((entry) => entry.position), [1, 2]);
    });

    test('rejects duplicate or unordered entries and count mismatch', () {
      expect(
        () => ChainDetail.fromJson({
          ...chainJson(entryCount: 2),
          'entries': [
            chainEntryJson(position: 2),
            chainEntryJson(id: 'entry-2', accountId: 'bob', position: 1),
          ],
        }),
        throwsFormatException,
      );
      expect(
        () => ChainDetail.fromJson({
          ...chainJson(entryCount: 2),
          'entries': [chainEntryJson()],
        }),
        throwsFormatException,
      );
      expect(
        () => ChainSummary.fromJson({...chainJson(), 'entries': const []}),
        throwsFormatException,
      );
    });
  });

  group('GroupTodo parsing', () {
    test('parses open and done todos', () {
      final open = GroupTodo.fromJson(todoJson());
      expect(open.done, isFalse);
      expect(open.assigneeAccountId, 'bob');
      final done = GroupTodo.fromJson(
        todoJson(
          status: 'done',
          completedBy: 'bob',
          completedAt: '2026-11-30T05:00:00.000Z',
        ),
      );
      expect(done.done, isTrue);
      expect(done.completedBy, 'bob');
    });

    test('rejects unknown status and oversized title', () {
      expect(
        () => GroupTodo.fromJson(todoJson(status: 'archived')),
        throwsFormatException,
      );
      expect(
        () => GroupTodo.fromJson({...todoJson(), 'title': 'x' * 201}),
        throwsFormatException,
      );
    });
  });

  group('GroupPollApi wire calls', () {
    test('list uses bounded GET with limit query and strict items shape', () async {
      final connection = _FakeConnection()
        ..body = {
          'items': [pollJson()],
        };
      final polls = await GroupPollApi(connection).list('conv-1', limit: 5);
      expect(polls.single.id, 'poll-1');
      final call = connection.calls.single;
      expect(call.method, 'GET');
      expect(call.path, '/api/v1/conversations/conv-1/polls');
      expect(call.query, {'limit': '5'});

      connection.body = {'items': [pollJson(id: 'dup'), pollJson(id: 'dup')]};
      await expectLater(
        GroupPollApi(connection).list('conv-1'),
        throwsFormatException,
      );
      connection.body = {'items': const [], 'extra': 1};
      await expectLater(
        GroupPollApi(connection).list('conv-1'),
        throwsFormatException,
      );
      await expectLater(
        GroupPollApi(connection).list('conv-1', limit: 0),
        throwsFormatException,
      );
    });

    test('create validates locally then posts the exact body', () async {
      final connection = _FakeConnection()..body = pollJson();
      final detail = await GroupPollApi(connection).create(
        'conv-1',
        question: ' 周末去哪里 ',
        options: const [' 山顶 ', '海边'],
        multiSelect: true,
        closesAt: DateTime.utc(2026, 12, 1, 12),
      );
      expect(detail.id, 'poll-1');
      final call = connection.calls.single;
      expect(call.method, 'POST');
      expect(call.body, {
        'question': '周末去哪里',
        'options': ['山顶', '海边'],
        'multiSelect': true,
        'anonymous': false,
        'closesAt': '2026-12-01T12:00:00.000Z',
      });

      final count = connection.calls.length;
      await expectLater(
        GroupPollApi(connection).create(
          'conv-1',
          question: '只有一个选项',
          options: const ['a'],
        ),
        throwsFormatException,
      );
      await expectLater(
        GroupPollApi(connection).create(
          'conv-1',
          question: '重复选项',
          options: const ['a', 'a'],
        ),
        throwsFormatException,
      );
      expect(connection.calls.length, count);
    });

    test('vote, retract and close target the vote and poll routes', () async {
      final connection = _FakeConnection()..body = pollJson();
      final api = GroupPollApi(connection);
      await api.vote('conv-1', 'poll-1', const [1]);
      expect(connection.calls.last.method, 'POST');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/polls/poll-1/votes',
      );
      expect(connection.calls.last.body, {
        'choice': [1],
      });

      await api.retractVote('conv-1', 'poll-1');
      expect(connection.calls.last.method, 'DELETE');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/polls/poll-1/votes',
      );

      await api.close('conv-1', 'poll-1');
      expect(connection.calls.last.method, 'PATCH');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/polls/poll-1',
      );
      expect(connection.calls.last.body, {'action': 'close'});
    });

    test('host failures surface as HostRequestException for the UI', () async {
      final connection = _FakeConnection()
        ..error = const HostRequestException(
          Failure(FailureCode.conflict, 'upstream-private'),
        );
      await expectLater(
        GroupPollApi(connection).vote('conv-1', 'poll-1', const [0]),
        throwsA(
          isA<HostRequestException>().having(
            (error) => error.failure.code,
            'code',
            FailureCode.conflict,
          ),
        ),
      );
      expect(
        classifyGroupToolFailure(
          const HostRequestException(Failure(FailureCode.conflict, 'x')),
        ),
        GroupToolFailure.conflict,
      );
      expect(
        classifyGroupToolFailure(
          const HostRequestException(Failure(FailureCode.unauthenticated, 'x')),
        ),
        GroupToolFailure.denied,
      );
      expect(classifyGroupToolFailure(const FormatException('x')),
          GroupToolFailure.malformed);
      expect(
        groupToolFailureMessage(
          classifyGroupToolFailure(
            const HostRequestException(Failure(FailureCode.rateLimited, 'x')),
          ),
        ),
        '请求过于频繁，请稍后重试',
      );
      expect(
        groupToolFailureMessage(
          classifyGroupToolFailure(
            const HostRequestException(
              Failure(FailureCode.budgetExhausted, 'x'),
            ),
          ),
        ),
        '额度不足',
      );
      expect(
        groupToolFailureMessage(
          classifyGroupToolFailure(
            const HostRequestException(Failure(FailureCode.internal, 'x')),
          ),
        ),
        '宿主内部错误，请稍后重试',
      );
      expect(
        groupToolFailureMessage(
          classifyGroupToolFailure(
            const HostRequestException(Failure(FailureCode.unavailable, 'x')),
          ),
        ),
        '宿主暂不可用，请稍后重试',
      );
    });
  });

  group('GroupChainApi wire calls', () {
    test('list and detail parse host chains', () async {
      final connection = _FakeConnection()
        ..body = {
          'items': [chainJson()],
        };
      final chains = await GroupChainApi(connection).list('conv-1');
      expect(chains.single.title, '周末爬山报名');
      expect(connection.calls.single.query, {'limit': '20'});

      connection.body = {
        ...chainJson(),
        'entries': [chainEntryJson()],
      };
      final detail = await GroupChainApi(connection).read('conv-1', 'chain-1');
      expect(detail.entries.single.position, 1);
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/chains/chain-1',
      );
    });

    test('create, entry write and close post validated bodies', () async {
      final connection = _FakeConnection()
        ..body = {
          ...chainJson(),
          'entries': [chainEntryJson()],
        };
      final api = GroupChainApi(connection);
      await api.create('conv-1', title: ' 周末爬山报名 ', note: ' 八点集合 ');
      expect(connection.calls.last.body, {
        'title': '周末爬山报名',
        'note': '八点集合',
      });

      await api.writeEntry('conv-1', 'chain-1', ' 我参加 ');
      expect(connection.calls.last.method, 'POST');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/chains/chain-1/entries',
      );
      expect(connection.calls.last.body, {'text': '我参加'});

      await api.close('conv-1', 'chain-1');
      expect(connection.calls.last.body, {'action': 'close'});

      await api.deleteEntry('conv-1', 'chain-1');
      expect(connection.calls.last.method, 'DELETE');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/chains/chain-1/entries',
      );

      await api.delete('conv-1', 'chain-1');
      expect(connection.calls.last.method, 'DELETE');
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/chains/chain-1',
      );
    });
  });

  group('GroupTodoApi wire calls', () {
    test('list sends status filter and parses todos', () async {
      final connection = _FakeConnection()
        ..body = {
          'items': [todoJson()],
        };
      final todos = await GroupTodoApi(connection).list('conv-1', status: 'done');
      expect(todos.single.id, 'todo-1');
      expect(connection.calls.single.query, {'status': 'done', 'limit': '20'});
      await expectLater(
        GroupTodoApi(connection).list('conv-1', status: 'archived'),
        throwsFormatException,
      );
    });

    test('create, status, edit and delete use todo routes', () async {
      final connection = _FakeConnection()..body = todoJson();
      final api = GroupTodoApi(connection);
      await api.create(
        'conv-1',
        title: ' 买水果 ',
        note: ' 香蕉 ',
        assigneeAccountId: 'bob',
        dueAt: DateTime.utc(2026, 12, 2, 9),
      );
      expect(connection.calls.last.body, {
        'title': '买水果',
        'note': '香蕉',
        'assigneeAccountId': 'bob',
        'dueAt': '2026-12-02T09:00:00.000Z',
      });

      await api.setStatus('conv-1', 'todo-1', done: true);
      expect(
        connection.calls.last.path,
        '/api/v1/conversations/conv-1/todos/todo-1',
      );
      expect(connection.calls.last.body, {'status': 'done'});

      await api.edit('conv-1', 'todo-1', title: '买水果和牛奶');
      expect(connection.calls.last.body, {'title': '买水果和牛奶'});

      await api.delete('conv-1', 'todo-1');
      expect(connection.calls.last.method, 'DELETE');

      await expectLater(
        api.create('conv-1', title: ''),
        throwsFormatException,
      );
    });
  });
}
