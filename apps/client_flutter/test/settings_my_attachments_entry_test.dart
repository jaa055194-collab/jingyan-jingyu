import 'package:client_flutter/features/attachments/attachments_list_screen.dart';
import 'package:client_flutter/features/attachments/my_attachments_screen.dart';
import 'package:client_flutter/features/settings/developer_settings_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _EntryModel extends TestShellModel {
  _EntryModel({this.newEntry = true});

  bool newEntry;
  final List<bool> setCalls = <bool>[];

  @override
  bool get myAttachmentsNewEntry => newEntry;

  @override
  Future<void> setMyAttachmentsNewEntry(bool value) async {
    setCalls.add(value);
    newEntry = value;
    notifyListeners();
  }
}

Future<void> _pumpSettings(WidgetTester tester, TestShellModel model) async {
  tester.view.physicalSize = const Size(1000, 2100);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SettingsScreen(model: model, onBack: () {}),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('ordinary settings exposes 我的附件 and opens the new screen (unbound without runtime)', (
    tester,
  ) async {
    final model = _EntryModel();
    addTearDown(model.dispose);
    await _pumpSettings(tester, model);

    final entry = find.byKey(const Key('open-my-attachments'));
    await tester.scrollUntilVisible(entry, 300);
    await tester.pumpAndSettle();
    expect(find.text('我的附件'), findsOneWidget);
    expect(find.textContaining('全部来源引用'), findsOneWidget);

    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(MyAttachmentsScreen), findsOneWidget);
    // A non-runtime view model has no host connection: honest unbound state.
    expect(find.byKey(const Key('my-attachments-unbound')), findsOneWidget);
    expect(find.byType(AttachmentsListScreen), findsNothing);
  });

  testWidgets('turning the preference off routes the same entry to the legacy list', (
    tester,
  ) async {
    final model = _EntryModel(newEntry: false);
    addTearDown(model.dispose);
    await _pumpSettings(tester, model);

    final entry = find.byKey(const Key('open-my-attachments'));
    await tester.scrollUntilVisible(entry, 300);
    await tester.pumpAndSettle();
    expect(find.text('附件列表'), findsWidgets);
    expect(find.textContaining('旧入口'), findsOneWidget);

    await tester.tap(entry);
    await tester.pumpAndSettle();
    expect(find.byType(AttachmentsListScreen), findsOneWidget);
    expect(find.byKey(const Key('attachments-unbound')), findsOneWidget);
    expect(find.byType(MyAttachmentsScreen), findsNothing);
  });

  testWidgets('developer settings keeps legacy diagnostics and toggles the ordinary entry', (
    tester,
  ) async {
    final model = _EntryModel();
    addTearDown(model.dispose);
    tester.view.physicalSize = const Size(1000, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListenableBuilder(
            listenable: model,
            builder: (BuildContext context, Widget? _) =>
                DeveloperSettingsScreen(model: model),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Legacy diagnostics stay present and unchanged.
    await tester.scrollUntilVisible(
      find.byKey(const Key('open-attachments-list')),
      300,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('open-attachments-list')), findsOneWidget);
    expect(find.byKey(const Key('open-attachment-viewer')), findsOneWidget);

    final toggle = find.byKey(const Key('toggle-my-attachments-new-entry'));
    await tester.scrollUntilVisible(toggle, 300);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(model.setCalls, [false]);
    expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(model.setCalls, [false, true]);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
  });
}
