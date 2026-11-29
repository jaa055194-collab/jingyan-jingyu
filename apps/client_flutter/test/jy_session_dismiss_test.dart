import 'package:client_flutter/ui/ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('dismisses its own route once the session stops matching', (
    tester,
  ) async {
    final session = ValueNotifier<Object?>(Object());
    final token = session.value;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (_) => JySessionDismiss(
                    changes: session,
                    active: () => session.value == token,
                    child: const Text('sheet-body', key: Key('sheet-body')),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sheet-body')), findsOneWidget);

    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('sheet-body')), findsNothing);
    session.dispose();
  });

  testWidgets('dismisses nested dialogs above its route too', (tester) async {
    final session = ValueNotifier<Object?>(Object());
    final token = session.value;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (sheetContext) => JySessionDismiss(
                    changes: session,
                    active: () => session.value == token,
                    child: FilledButton(
                      onPressed: () => showDialog<void>(
                        context: sheetContext,
                        builder: (_) =>
                            const AlertDialog(title: Text('nested-confirm')),
                      ),
                      child: const Text('ask'),
                    ),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('ask'));
    await tester.pumpAndSettle();
    expect(find.text('nested-confirm'), findsOneWidget);

    session.value = Object();
    await tester.pumpAndSettle();
    expect(find.text('nested-confirm'), findsNothing);
    expect(find.text('ask'), findsNothing);
    session.dispose();
  });

  testWidgets('stays put while the session still matches', (tester) async {
    final session = ValueNotifier<Object?>(Object());
    final token = session.value;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => Center(
              child: FilledButton(
                onPressed: () => showModalBottomSheet<void>(
                  context: context,
                  builder: (_) => JySessionDismiss(
                    changes: session,
                    active: () => session.value == token,
                    child: const Text('kept', key: Key('kept')),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    session.notifyListeners();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('kept')), findsOneWidget);
    session.dispose();
  });
}
