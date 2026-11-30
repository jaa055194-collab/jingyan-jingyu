import 'package:client_flutter/features/group_tools/group_todos_screen.dart';
import 'package:client_flutter/net/group_collab_api.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

GroupTodo todo({
  String id = 'todo-1',
  String title = '买水果',
  String? note = '香蕉和牛奶',
  String? assigneeAccountId = 'bob',
  DateTime? dueAt,
  bool done = false,
  String creatorId = 'alice',
  String status = 'open',
}) => GroupTodo(
  id: id,
  conversationId: 'conv-1',
  creatorId: creatorId,
  title: title,
  note: note,
  assigneeAccountId: assigneeAccountId,
  dueAt: dueAt,
  status: done ? 'done' : status,
  completedBy: done ? 'bob' : null,
  completedAt: done ? DateTime.utc(2026, 11, 30, 6) : null,
  createdAt: DateTime.utc(2026, 11, 30, 4),
  updatedAt: DateTime.utc(2026, 11, 30, 4),
);

Future<void> pumpTodos(
  WidgetTester tester, {
  TodoListLoader? listTodos,
  TodoCreator? createTodo,
  TodoStatusWriter? setTodoStatus,
  TodoEditor? updateTodo,
  TodoDeleter? deleteTodo,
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
      home: GroupTodosScreen(
        key: UniqueKey(),
        conversationId: 'conv-1',
        listTodos: listTodos,
        createTodo: createTodo,
        setTodoStatus: setTodoStatus,
        updateTodo: updateTodo,
        deleteTodo: deleteTodo,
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
    await pumpTodos(tester);
    expect(find.byKey(const Key('todos-unbound')), findsOneWidget);
    expect(find.textContaining('当前未连接宿主'), findsOneWidget);
    expect(find.byKey(const Key('todo-create')), findsNothing);
  });

  testWidgets('open list renders host todos and toggles only on receipt', (
    tester,
  ) async {
    final requested = <String>[];
    final toggles = <String>[];
    var current = [
      todo(dueAt: DateTime.utc(2026, 12, 2, 9)),
    ];
    await pumpTodos(
      tester,
      listTodos: ({required status}) async {
        requested.add(status);
        return current;
      },
      setTodoStatus: (todoId, {required done}) async {
        toggles.add('$todoId:$done');
        current = [todo(done: true)];
        return current.single;
      },
    );
    expect(requested, ['open']);
    expect(find.byKey(const Key('todos-list')), findsOneWidget);
    expect(find.text('买水果'), findsOneWidget);
    expect(find.text('香蕉和牛奶'), findsOneWidget);
    expect(find.text('指派给 bob'), findsOneWidget);
    expect(find.text('截止 2026-12-02 09:00 UTC'), findsOneWidget);
    await tester.tap(find.byKey(const Key('todo-toggle-todo-1')));
    await tester.pumpAndSettle();
    expect(toggles, ['todo-1:true']);
    // The open filter no longer contains the completed host receipt.
    expect(find.byKey(const Key('todos-empty')), findsOneWidget);
  });

  testWidgets('done filter reads host done todos', (tester) async {
    final requested = <String>[];
    await pumpTodos(
      tester,
      listTodos: ({required status}) async {
        requested.add(status);
        return status == 'done'
            ? [todo(id: 'todo-2', title: '已买水果', done: true)]
            : const [];
      },
    );
    expect(find.byKey(const Key('todos-empty')), findsOneWidget);
    await tester.tap(find.byKey(const Key('todos-filter-done')));
    await tester.pumpAndSettle();
    expect(requested, ['open', 'done']);
    expect(find.text('已买水果'), findsOneWidget);
    expect(find.textContaining('由 bob 完成'), findsOneWidget);
  });

  testWidgets('create validates and sends trimmed fields only after host receipt', (
    tester,
  ) async {
    final created = <String>[];
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => const [],
      createTodo:
          ({required title, note, assigneeAccountId, dueAt}) async {
            created.add('$title|$note|$assigneeAccountId');
            return todo(
              id: 'todo-new',
              title: title,
              note: note,
              assigneeAccountId: assigneeAccountId,
              dueAt: dueAt,
            );
          },
    );
    await tester.tap(find.byKey(const Key('todo-create')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todo-create-dialog')), findsOneWidget);
    await tester.tap(find.byKey(const Key('todo-submit')));
    await tester.pumpAndSettle();
    expect(created, isEmpty);
    expect(find.byKey(const Key('todo-form-error')), findsOneWidget);

    await tester.enterText(find.byKey(const Key('todo-title')), ' 交水电费 ');
    await tester.enterText(find.byKey(const Key('todo-note')), ' 本月 ');
    await tester.enterText(find.byKey(const Key('todo-assignee')), ' bob ');
    await tester.tap(find.byKey(const Key('todo-submit')));
    await tester.pumpAndSettle();
    expect(created, ['交水电费|本月|bob']);
    expect(find.text('交水电费'), findsOneWidget);
    expect(find.byKey(const Key('todo-create-dialog')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('create failure keeps the dialog and the entered title', (
    tester,
  ) async {
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => const [],
      createTodo:
          ({required title, note, assigneeAccountId, dueAt}) async =>
              throw hostFailure(FailureCode.invalidArgument),
    );
    await tester.tap(find.byKey(const Key('todo-create')));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const Key('todo-title')), '保留的待办');
    await tester.tap(find.byKey(const Key('todo-submit')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todo-create-dialog')), findsOneWidget);
    expect(find.text('保留的待办'), findsOneWidget);
    expect(find.textContaining('指派成员不是本群成员'), findsOneWidget);
    await tester.tap(find.byKey(const Key('todo-cancel')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todo-create-dialog')), findsNothing);
  });

  testWidgets('only the creator sees edit/delete and delete waits for receipt', (
    tester,
  ) async {
    var deletes = 0;
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => [
        todo(id: 'todo-mine'),
        todo(id: 'todo-other', title: '别人的待办', creatorId: 'bob'),
      ],
      deleteTodo: (todoId) async {
        deletes++;
      },
      updateTodo:
          (todoId, {required title, note, assigneeAccountId, dueAt}) async =>
              todo(id: todoId, title: title),
    );
    expect(find.byKey(const Key('todo-delete-todo-mine')), findsOneWidget);
    expect(find.byKey(const Key('todo-delete-todo-other')), findsNothing);
    expect(find.byKey(const Key('todo-edit-todo-mine')), findsOneWidget);
    expect(find.byKey(const Key('todo-edit-todo-other')), findsNothing);
    await tester.tap(find.byKey(const Key('todo-delete-todo-mine')));
    await tester.pumpAndSettle();
    expect(deletes, 1);
    expect(find.text('买水果'), findsNothing);
    expect(find.text('别人的待办'), findsOneWidget);
  });

  testWidgets('creator edits todo through the injected editor', (tester) async {
    final edits = <String>[];
    var current = todo(note: '旧备注');
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => [current],
      updateTodo:
          (todoId, {required title, note, assigneeAccountId, dueAt}) async {
            edits.add('$todoId|$title|$note');
            current = todo(title: title, note: note);
            return current;
          },
    );
    await tester.tap(find.byKey(const Key('todo-edit-todo-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todo-edit-dialog')), findsOneWidget);
    expect(find.text('买水果'), findsWidgets);
    await tester.enterText(find.byKey(const Key('todo-title')), '买水果和牛奶');
    await tester.enterText(find.byKey(const Key('todo-note')), '新备注');
    await tester.tap(find.byKey(const Key('todo-submit')));
    await tester.pumpAndSettle();
    expect(edits, ['todo-1|买水果和牛奶|新备注']);
    expect(find.text('买水果和牛奶'), findsOneWidget);
  });

  testWidgets('denied, unavailable and malformed reads stay distinct', (
    tester,
  ) async {
    await pumpTodos(
      tester,
      listTodos: ({required status}) async =>
          throw hostFailure(FailureCode.unauthenticated),
    );
    expect(find.byKey(const Key('todos-denied')), findsOneWidget);
    expect(find.textContaining('upstream-private-detail'), findsNothing);

    await pumpTodos(
      tester,
      listTodos: ({required status}) async =>
          throw hostFailure(FailureCode.unavailable),
    );
    expect(find.byKey(const Key('todos-unavailable')), findsOneWidget);

    await pumpTodos(
      tester,
      listTodos: ({required status}) async =>
          throw const FormatException('private-json'),
    );
    expect(find.byKey(const Key('todos-malformed')), findsOneWidget);
    expect(find.textContaining('private-json'), findsNothing);
  });

  testWidgets('write failure shows an honest banner without local changes', (
    tester,
  ) async {
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => [todo()],
      setTodoStatus: (todoId, {required done}) async =>
          throw hostFailure(FailureCode.conflict),
    );
    await tester.tap(find.byKey(const Key('todo-toggle-todo-1')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todo-write-error')), findsOneWidget);
    expect(find.textContaining('待办状态已变化'), findsOneWidget);
    // The checkbox still reflects the host authority, not the failed tap.
    final checkbox = tester.widget<Checkbox>(
      find.byKey(const Key('todo-toggle-todo-1')),
    );
    expect(checkbox.value, isFalse);
  });

  testWidgets('session change hides decrypted todo content immediately', (
    tester,
  ) async {
    var current = true;
    final changes = ValueNotifier<int>(0);
    addTearDown(changes.dispose);
    await pumpTodos(
      tester,
      listTodos: ({required status}) async => [todo()],
      sessionCurrent: () => current,
      sessionChanges: changes,
    );
    expect(find.text('买水果'), findsOneWidget);
    current = false;
    changes.value = 1;
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('todos-session-invalidated')), findsOneWidget);
    expect(find.text('买水果'), findsNothing);
  });
}
