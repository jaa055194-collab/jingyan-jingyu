import 'package:client_flutter/features/group_tools/group_polls_screen.dart';
import 'package:client_flutter/net/group_collab_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

PollSummary poll({
  String id = 'poll-1',
  String question = '周末去哪里',
  List<String> options = const ['山顶', '海边'],
  List<int> counts = const [1, 2],
  int totalVotes = 3,
  List<int> myChoice = const [],
  bool multiSelect = false,
  bool anonymous = false,
  bool closed = false,
  DateTime? closesAt,
}) => PollSummary(
  id: id,
  conversationId: 'conv-1',
  creatorId: 'alice',
  question: question,
  options: options,
  multiSelect: multiSelect,
  anonymous: anonymous,
  closesAt: closesAt,
  closedAt: closed ? DateTime.utc(2026, 11, 30, 6) : null,
  status: closed ? 'closed' : 'open',
  createdAt: DateTime.utc(2026, 11, 30, 4),
  totalVotes: totalVotes,
  counts: counts,
  myChoice: myChoice,
);

PollDetail detail({
  String id = 'poll-1',
  String question = '周末去哪里',
  List<String> options = const ['山顶', '海边'],
  List<int> counts = const [1, 2],
  int totalVotes = 3,
  List<int> myChoice = const [],
  bool multiSelect = false,
  bool anonymous = false,
  bool closed = false,
  List<PollVoter> voters = const [],
}) => PollDetail(
  id: id,
  conversationId: 'conv-1',
  creatorId: 'alice',
  question: question,
  options: options,
  multiSelect: multiSelect,
  anonymous: anonymous,
  closesAt: null,
  closedAt: closed ? DateTime.utc(2026, 11, 30, 6) : null,
  status: closed ? 'closed' : 'open',
  createdAt: DateTime.utc(2026, 11, 30, 4),
  totalVotes: totalVotes,
  counts: counts,
  myChoice: myChoice,
  voters: voters,
);

Future<void> pumpPolls(
  WidgetTester tester, {
  PollListLoader? listPolls,
  PollReader? readPoll,
  PollCreator? createPoll,
  PollVoterWriter? vote,
  PollRetractor? retractVote,
  PollCloser? closePoll,
  String? currentAccountId = 'alice',
  bool Function()? sessionCurrent,
  Listenable? sessionChanges,
}) async {
  tester.view.physicalSize = const Size(400, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: GroupPollsScreen(
        key: UniqueKey(),
        conversationId: 'conv-1',
        listPolls: listPolls,
        readPoll: readPoll,
        createPoll: createPoll,
        vote: vote,
        retractVote: retractVote,
        closePoll: closePoll,
        currentAccountId: currentAccountId,
        sessionCurrent: sessionCurrent,
        sessionChanges: sessionChanges,
      ),
    ),
  );
  await tester.pumpAndSettle();
}

HostRequestException hostFailure(FailureCode code) =>
    HostRequestException(Failure(code, 'upstream-private-detail'));

void main() {
  testWidgets('without a host loader the surface is an honest unbound state', (
    tester,
  ) async {
    await pumpPolls(tester);
    expect(find.byKey(const Key('polls-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('poll-create')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('renders host list with status and vote count', (tester) async {
    await pumpPolls(
      tester,
      listPolls: () async => [
        poll(),
        poll(
          id: 'poll-2',
          question: '午饭吃什么',
          counts: const [0, 0],
          totalVotes: 0,
          closed: true,
          closesAt: DateTime.utc(2026, 11, 30, 5),
        ),
      ],
    );
    expect(find.byKey(const Key('polls-list')), findsOneWidget);
    expect(find.text('周末去哪里'), findsOneWidget);
    expect(find.text('午饭吃什么'), findsOneWidget);
    expect(find.text('进行中'), findsOneWidget);
    expect(find.text('已结束'), findsOneWidget);
    expect(find.text('共 3 票'), findsOneWidget);
    expect(find.text('共 0 票'), findsOneWidget);
    expect(find.textContaining('2026-11-30 05:00'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('empty list offers creation honestly', (tester) async {
    await pumpPolls(tester, listPolls: () async => const []);
    expect(find.byKey(const Key('polls-empty')), findsOneWidget);
    expect(find.byKey(const Key('poll-create')), findsOneWidget);
  });

  testWidgets('denied, unavailable and malformed reads stay distinct', (
    tester,
  ) async {
    await pumpPolls(
      tester,
      listPolls: () async => throw hostFailure(FailureCode.unauthenticated),
    );
    expect(find.byKey(const Key('polls-denied')), findsOneWidget);
    expect(find.textContaining('upstream-private-detail'), findsNothing);

    await pumpPolls(
      tester,
      listPolls: () async => throw hostFailure(FailureCode.unavailable),
    );
    expect(find.byKey(const Key('polls-unavailable')), findsOneWidget);

    await pumpPolls(
      tester,
      listPolls: () async => throw const FormatException('private-json'),
    );
    expect(find.byKey(const Key('polls-malformed')), findsOneWidget);
    expect(find.textContaining('private-json'), findsNothing);
  });

  testWidgets('detail shows host counts and single vote applies only receipt', (
    tester,
  ) async {
    final voted = <List<int>>[];
    var current = detail(
      voters: [
        PollVoter(
          accountId: 'alice',
          choice: const [0],
          at: DateTime.utc(2026, 11, 30, 5),
        ),
      ],
    );
    await pumpPolls(
      tester,
      listPolls: () async => [poll()],
      readPoll: (_) async => current,
      vote: (pollId, choice) async {
        voted.add(choice);
        current = detail(
          id: pollId,
          counts: const [1, 3],
          totalVotes: 4,
          myChoice: choice,
          voters: [
            PollVoter(
              accountId: 'bob',
              choice: const [0],
              at: DateTime.utc(2026, 11, 30, 5),
            ),
          ],
        );
        return current;
      },
      closePoll: (_) async => detail(closed: true),
      retractVote: (_) async => detail(),
    );
    await tester.tap(find.byKey(const ValueKey('poll-poll-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poll-detail')), findsOneWidget);
    expect(find.text('1 票 · 33%'), findsOneWidget);
    expect(find.text('2 票 · 67%'), findsOneWidget);
    expect(find.text('投票人（1）'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('poll-vote-1')));
    await tester.tap(find.byKey(const Key('poll-vote-1')));
    await tester.pumpAndSettle();
    expect(voted, [
      [1],
    ]);
    // Only the host receipt is displayed (list card + detail dialog).
    expect(find.text('1 票 · 25%'), findsOneWidget);
    expect(find.text('3 票 · 75%'), findsOneWidget);
    expect(find.text('共 4 票'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed vote shows honest error and keeps host counts', (
    tester,
  ) async {
    await pumpPolls(
      tester,
      listPolls: () async => [poll()],
      readPoll: (_) async => detail(),
      vote: (_, _) async => throw hostFailure(FailureCode.conflict),
    );
    await tester.tap(find.byKey(const ValueKey('poll-poll-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('poll-vote-0')));
    await tester.tap(find.byKey(const Key('poll-vote-0')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poll-write-error')), findsOneWidget);
    expect(find.textContaining('已结束或状态已变更'), findsOneWidget);
    expect(find.text('1 票 · 33%'), findsOneWidget);
    expect(find.textContaining('upstream-private-detail'), findsNothing);
  });

  testWidgets('multi-select collects a sorted choice before submitting', (
    tester,
  ) async {
    final multi = detail(
      multiSelect: true,
      options: const ['山顶', '海边', '古镇'],
      counts: const [0, 0, 0],
      totalVotes: 0,
    );
    final submitted = <List<int>>[];
    await pumpPolls(
      tester,
      listPolls: () async => [poll(multiSelect: true)],
      readPoll: (_) async => multi,
      vote: (_, choice) async {
        submitted.add(choice);
        return detail(
          multiSelect: true,
          options: const ['山顶', '海边', '古镇'],
          counts: const [1, 0, 1],
          totalVotes: 2,
          myChoice: choice,
        );
      },
    );
    await tester.tap(find.byKey(const ValueKey('poll-poll-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('poll-vote-2')));
    await tester.tap(find.byKey(const Key('poll-vote-2')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('poll-vote-0')));
    await tester.pump();
    await tester.ensureVisible(find.byKey(const Key('poll-vote-submit')));
    await tester.tap(find.byKey(const Key('poll-vote-submit')));
    await tester.pumpAndSettle();
    expect(submitted, [
      [0, 2],
    ]);
    expect(find.text('1 票 · 50%'), findsNWidgets(2));
  });

  testWidgets('close poll is sent once and reflected from the receipt', (
    tester,
  ) async {
    var closes = 0;
    await pumpPolls(
      tester,
      listPolls: () async => [poll()],
      readPoll: (_) async => detail(),
      closePoll: (_) async {
        closes++;
        return detail(closed: true);
      },
    );
    await tester.tap(find.byKey(const ValueKey('poll-poll-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('poll-close')));
    await tester.tap(find.byKey(const Key('poll-close')));
    await tester.pumpAndSettle();
    expect(closes, 1);
    expect(find.byKey(const Key('poll-close')), findsNothing);
  });

  testWidgets('create validates locally, then sends trimmed host fields', (
    tester,
  ) async {
    final created = <String>[];
    await pumpPolls(
      tester,
      listPolls: () async => const [],
      createPoll:
          ({
            required question,
            required options,
            required multiSelect,
            required anonymous,
            closesAt,
          }) async {
            created.add(
              '$question|${options.join(',')}|$multiSelect|$anonymous',
            );
            return detail(
              id: 'poll-new',
              question: question,
              options: options,
              counts: List<int>.filled(options.length, 0),
              totalVotes: 0,
            );
          },
    );
    await tester.tap(find.byKey(const Key('poll-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poll-create-dialog')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('poll-question')), ' 晚饭 ');
    await tester.enterText(find.byKey(const Key('poll-option-0')), ' 面 ');
    await tester.tap(find.byKey(const Key('poll-submit')));
    await tester.pumpAndSettle();
    expect(created, isEmpty);
    expect(find.byKey(const Key('poll-form-error')), findsOneWidget);
    expect(find.textContaining('至少需要 2 个选项'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('poll-option-1')), ' 饭 ');
    await tester.tap(find.byKey(const Key('poll-multi')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('poll-submit')));
    await tester.pumpAndSettle();
    expect(created, ['晚饭|面,饭|true|false']);
    // New poll appears only after the host receipt.
    expect(find.text('晚饭'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('create failure keeps the dialog and the entered question', (
    tester,
  ) async {
    await pumpPolls(
      tester,
      listPolls: () async => const [],
      createPoll:
          ({
            required question,
            required options,
            required multiSelect,
            required anonymous,
            closesAt,
          }) async => throw hostFailure(FailureCode.unavailable),
    );
    await tester.tap(find.byKey(const Key('poll-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('poll-question')), '保留的问题');
    await tester.enterText(find.byKey(const Key('poll-option-0')), '甲');
    await tester.enterText(find.byKey(const Key('poll-option-1')), '乙');
    await tester.tap(find.byKey(const Key('poll-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poll-create-dialog')), findsOneWidget);
    expect(find.text('保留的问题'), findsOneWidget);
    expect(find.textContaining('投票可能已创建'), findsOneWidget);
    await tester.tap(find.byKey(const Key('poll-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('poll-create-dialog')), findsNothing);
  });

  testWidgets('session change hides decrypted poll content immediately', (
    tester,
  ) async {
    var current = true;
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    await pumpPolls(
      tester,
      listPolls: () async => [poll()],
      sessionCurrent: () => current,
      sessionChanges: changes,
    );
    expect(find.text('周末去哪里'), findsOneWidget);
    current = false;
    changes.value = 1;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('polls-session-invalidated')), findsOneWidget);
    expect(find.text('周末去哪里'), findsNothing);
  });
}
