import 'package:client_flutter/features/group_tools/group_chains_screen.dart';
import 'package:client_flutter/net/group_collab_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

ChainSummary chain({
  String id = 'chain-1',
  String title = '周末爬山报名',
  String? note = '早上八点集合',
  int entryCount = 2,
  ChainEntrySummary? myEntry,
  bool closed = false,
  DateTime? closesAt,
}) => ChainSummary(
  id: id,
  conversationId: 'conv-1',
  creatorId: 'alice',
  title: title,
  note: note,
  closesAt: closesAt,
  closedAt: closed ? DateTime.utc(2026, 11, 30, 6) : null,
  status: closed ? 'closed' : 'open',
  createdAt: DateTime.utc(2026, 11, 30, 4),
  entryCount: entryCount,
  myEntry: myEntry,
);

ChainEntrySummary myEntry({String id = 'entry-1', String text = '我参加'}) =>
    ChainEntrySummary(id: id, text: text, position: 1);

ChainEntry entry({
  String id = 'entry-1',
  String accountId = 'alice',
  String text = '我参加',
  int position = 1,
}) => ChainEntry(
  id: id,
  accountId: accountId,
  text: text,
  position: position,
  createdAt: DateTime.utc(2026, 11, 30, 4, 1),
  updatedAt: DateTime.utc(2026, 11, 30, 4, 1),
);

ChainDetail detail({
  String id = 'chain-1',
  String title = '周末爬山报名',
  String? note = '早上八点集合',
  List<ChainEntry> entries = const [],
  ChainEntrySummary? mine,
  bool closed = false,
}) => ChainDetail(
  id: id,
  conversationId: 'conv-1',
  creatorId: 'alice',
  title: title,
  note: note,
  closesAt: null,
  closedAt: closed ? DateTime.utc(2026, 11, 30, 6) : null,
  status: closed ? 'closed' : 'open',
  createdAt: DateTime.utc(2026, 11, 30, 4),
  entryCount: entries.length,
  myEntry: mine,
  entries: entries,
);

Future<void> pumpChains(
  WidgetTester tester, {
  ChainListLoader? listChains,
  ChainReader? readChain,
  ChainCreator? createChain,
  ChainEntryWriter? writeEntry,
  ChainEntryDeleter? deleteEntry,
  ChainCloser? closeChain,
  ChainDeleter? deleteChain,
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
      home: GroupChainsScreen(
        key: UniqueKey(),
        conversationId: 'conv-1',
        listChains: listChains,
        readChain: readChain,
        createChain: createChain,
        writeEntry: writeEntry,
        deleteEntry: deleteEntry,
        closeChain: closeChain,
        deleteChain: deleteChain,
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
    await pumpChains(tester);
    expect(find.byKey(const Key('chains-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('chain-create')), findsNothing);
  });

  testWidgets('renders host chains with status, note and my entry', (
    tester,
  ) async {
    await pumpChains(
      tester,
      listChains: () async => [
        chain(myEntry: myEntry()),
        chain(
          id: 'chain-2',
          title: '年会节目报名',
          note: null,
          entryCount: 0,
          closed: true,
          closesAt: DateTime.utc(2026, 12, 1, 12),
        ),
      ],
    );
    expect(find.byKey(const Key('chains-list')), findsOneWidget);
    expect(find.text('周末爬山报名'), findsOneWidget);
    expect(find.text('早上八点集合'), findsOneWidget);
    expect(find.text('我的接龙：我参加'), findsOneWidget);
    expect(find.text('2 人参与'), findsOneWidget);
    expect(find.text('0 人参与'), findsOneWidget);
    expect(find.text('进行中'), findsOneWidget);
    expect(find.text('已结束'), findsOneWidget);
    expect(find.textContaining('2026-12-01 12:00'), findsOneWidget);
  });

  testWidgets('detail lists entries by position and joins with host receipt', (
    tester,
  ) async {
    final writes = <String>[];
    var current = detail(
      entries: [entry()],
      mine: myEntry(),
    );
    await pumpChains(
      tester,
      listChains: () async => [chain(entryCount: 1, myEntry: myEntry())],
      readChain: (_) async => current,
      writeEntry: (chainId, text) async {
        writes.add(text);
        current = detail(
          entries: [entry(), entry(id: 'entry-2', accountId: 'bob', text: text, position: 2)],
          mine: myEntry(),
        );
        return current;
      },
    );
    await tester.tap(find.byKey(const ValueKey('chain-chain-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chain-detail')), findsOneWidget);
    expect(find.byKey(const ValueKey('chain-entry-1')), findsOneWidget);
    expect(find.text('我 · 第 1 位'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const Key('chain-entry-text')));
    await tester.enterText(
      find.byKey(const Key('chain-entry-text')),
      ' 我也来 ',
    );
    await tester.ensureVisible(find.byKey(const Key('chain-join')));
    await tester.tap(find.byKey(const Key('chain-join')));
    await tester.pumpAndSettle();
    expect(writes, ['我也来']);
    expect(find.byKey(const ValueKey('chain-entry-2')), findsOneWidget);
    expect(find.text('bob · 第 2 位'), findsOneWidget);
  });

  testWidgets('failed join keeps the dialog and entered text', (tester) async {
    await pumpChains(
      tester,
      listChains: () async => [chain(entryCount: 0)],
      readChain: (_) async => detail(),
      writeEntry: (_, _) async => throw hostFailure(FailureCode.unavailable),
    );
    await tester.tap(find.byKey(const ValueKey('chain-chain-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('chain-entry-text')));
    await tester.enterText(
      find.byKey(const Key('chain-entry-text')),
      '保留的内容',
    );
    await tester.ensureVisible(find.byKey(const Key('chain-join')));
    await tester.tap(find.byKey(const Key('chain-join')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chain-write-error')), findsOneWidget);
    expect(find.textContaining('宿主暂不可用'), findsOneWidget);
    expect(find.text('保留的内容'), findsOneWidget);
    expect(find.textContaining('upstream-private-detail'), findsNothing);
  });

  testWidgets('leave entry removes only after the receipt', (tester) async {
    var leaves = 0;
    var current = detail(entries: [entry()], mine: myEntry());
    await pumpChains(
      tester,
      listChains: () async => [chain(entryCount: 1, myEntry: myEntry())],
      readChain: (_) async => current,
      deleteEntry: (_) async {
        leaves++;
        current = detail();
        return current;
      },
    );
    await tester.tap(find.byKey(const ValueKey('chain-chain-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('chain-leave')));
    await tester.tap(find.byKey(const Key('chain-leave')));
    await tester.pumpAndSettle();
    expect(leaves, 1);
    expect(find.byKey(const ValueKey('chain-entry-1')), findsNothing);
    expect(find.text('还没有人参与，成为第一个。'), findsOneWidget);
  });

  testWidgets('close and delete are sent once and reflected honestly', (
    tester,
  ) async {
    var closes = 0;
    var deletes = 0;
    await pumpChains(
      tester,
      listChains: () async => [chain(entryCount: 0)],
      readChain: (_) async => detail(),
      closeChain: (_) async {
        closes++;
        return detail(closed: true);
      },
      deleteChain: (_) async {
        deletes++;
      },
    );
    await tester.tap(find.byKey(const ValueKey('chain-chain-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('chain-close')));
    await tester.tap(find.byKey(const Key('chain-close')));
    await tester.pumpAndSettle();
    expect(closes, 1);
    expect(find.textContaining('该接龙已结束'), findsOneWidget);

    await tester.tap(find.byKey(const Key('chain-detail-close')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('chain-chain-1')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const Key('chain-delete')));
    await tester.tap(find.byKey(const Key('chain-delete')));
    await tester.pumpAndSettle();
    expect(deletes, 1);
    expect(find.byKey(const Key('chain-detail')), findsNothing);
    expect(find.byKey(const Key('chains-empty')), findsOneWidget);
  });

  testWidgets('create validates locally then sends trimmed fields', (
    tester,
  ) async {
    final created = <(String, String?)>[];
    await pumpChains(
      tester,
      listChains: () async => const [],
      createChain:
          ({required title, note, closesAt}) async {
            created.add((title, note));
            return detail(title: title, note: note);
          },
    );
    await tester.tap(find.byKey(const Key('chain-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chain-create-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const Key('chain-submit')));
    await tester.pumpAndSettle();
    expect(created, isEmpty);
    expect(find.byKey(const Key('chain-form-error')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('chain-title')), ' 周末爬山报名 ');
    await tester.enterText(find.byKey(const Key('chain-note')), ' 八点集合 ');
    await tester.tap(find.byKey(const Key('chain-submit')));
    await tester.pumpAndSettle();
    expect(created, [('周末爬山报名', '八点集合')]);
    expect(find.text('周末爬山报名'), findsOneWidget);
  });

  testWidgets('denied, unavailable and malformed reads stay distinct', (
    tester,
  ) async {
    await pumpChains(
      tester,
      listChains: () async => throw hostFailure(FailureCode.forbidden),
    );
    expect(find.byKey(const Key('chains-denied')), findsOneWidget);
    expect(find.textContaining('upstream-private-detail'), findsNothing);

    await pumpChains(
      tester,
      listChains: () async => throw hostFailure(FailureCode.unavailable),
    );
    expect(find.byKey(const Key('chains-unavailable')), findsOneWidget);

    await pumpChains(
      tester,
      listChains: () async => throw const FormatException('private-json'),
    );
    expect(find.byKey(const Key('chains-malformed')), findsOneWidget);
    expect(find.textContaining('private-json'), findsNothing);
  });

  testWidgets('session change hides decrypted chain content immediately', (
    tester,
  ) async {
    var current = true;
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    await pumpChains(
      tester,
      listChains: () async => [chain()],
      sessionCurrent: () => current,
      sessionChanges: changes,
    );
    expect(find.text('周末爬山报名'), findsOneWidget);
    current = false;
    changes.value = 1;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('chains-session-invalidated')), findsOneWidget);
    expect(find.text('周末爬山报名'), findsNothing);
  });
}
