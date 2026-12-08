import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

class _LogoutModel extends TestShellModel {
  _LogoutModel() {
    connectedAccountId = 'account-a';
  }

  int logoutCalls = 0;

  @override
  Future<void> logout() async {
    logoutCalls++;
  }
}

final Finder _entry = find.byKey(const Key('settings-logout'));
final Finder _confirm = find.byKey(const Key('settings-logout-confirm'));
final Finder _cancel = find.byKey(const Key('settings-logout-cancel'));

Future<_LogoutModel> _pumpSettings(WidgetTester tester) async {
  final model = _LogoutModel();
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ListenableBuilder(
          listenable: model,
          builder: (context, child) =>
              SettingsScreen(model: model, onBack: () {}),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return model;
}

Future<void> _openLogout(WidgetTester tester) async {
  await tester.scrollUntilVisible(
    _entry,
    240,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  await tester.tap(_entry);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('settings shows the logout entry and cache consequence', (
    tester,
  ) async {
    await _pumpSettings(tester);
    await tester.scrollUntilVisible(
      _entry,
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    expect(_entry, findsOneWidget);
    expect(find.text('退出登录'), findsOneWidget);
    expect(find.text('退出后可重新填写宿主地址或换账号登录；本机已缓存内容按现有清理规则处理'), findsOneWidget);
  });

  testWidgets('logout confirmation can be cancelled without logging out', (
    tester,
  ) async {
    final model = await _pumpSettings(tester);
    await _openLogout(tester);

    expect(find.text('退出登录？'), findsOneWidget);
    expect(find.textContaining('回到连接页'), findsOneWidget);
    expect(_confirm, findsOneWidget);
    expect(_cancel, findsOneWidget);

    await tester.tap(_cancel);
    await tester.pumpAndSettle();

    expect(model.logoutCalls, 0);
    expect(_confirm, findsNothing);
  });

  testWidgets('confirming logout calls the model exactly once', (tester) async {
    final model = await _pumpSettings(tester);
    await _openLogout(tester);

    await tester.tap(_confirm);
    await tester.pumpAndSettle();

    expect(model.logoutCalls, 1);
    expect(_confirm, findsNothing);
  });

  testWidgets('logout requires an authenticated unlocked idle session', (
    tester,
  ) async {
    final model = await _pumpSettings(tester);
    await tester.scrollUntilVisible(
      _entry,
      240,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();

    for (final state in [
      (authenticated: false, locked: false, busy: false),
      (authenticated: true, locked: true, busy: false),
      (authenticated: true, locked: false, busy: true),
    ]) {
      model.connectedAccountId = state.authenticated ? 'account-a' : null;
      model.locked = state.locked;
      model.busy = state.busy;
      model.notifyListeners();
      await tester.pump();
      expect(
        tester.widget<ListTile>(_entry).onTap,
        isNull,
        reason: 'state: $state',
      );
    }
    expect(model.logoutCalls, 0);
  });
}
