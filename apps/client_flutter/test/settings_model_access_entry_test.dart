import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/model_center/model_access_screen.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// Covers the single owner-facing 模型接入 entry (`settings-open-model-access`):
/// a usable session pushes the guarded ModelAccessScreen (which now carries a
/// budget writer), an unusable one only shows the honest SnackBar.
class _Host extends HostConnection {
  _Host() : super(Uri.parse('http://fixture.invalid'), 'fixture');

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async => throw StateError('no host fixture for $method $path');
}

class _Runtime extends ClientRuntime {
  _Runtime(_Host host) {
    connection = host;
  }

  String? owner = 'owner-fixture';
  int epoch = 1;
  Object lockEpoch = Object();
  bool isLocked = false;

  @override
  bool get online => true;
  @override
  bool get locked => isLocked;
  @override
  String? get connectedAccountId => owner;
  @override
  Object? get ownAiSessionContext => owner == null ? null : epoch;
  @override
  Object? get ownAiDirectContext =>
      isLocked || owner == null ? null : lockEpoch;
  @override
  ThemeMode get themeMode => ThemeMode.light;
  @override
  List<ShellOwnedAi> get ownAiAccounts => const [];
}

Finder _entry() => find.byKey(const Key('settings-open-model-access'));

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    260,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('tapping 模型接入 pushes ModelAccessScreen for a usable session', (
    tester,
  ) async {
    final runtime = _Runtime(_Host());
    addTearDown(runtime.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(model: runtime, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _reveal(tester, _entry());
    await tester.tap(_entry());
    await tester.pumpAndSettle();

    expect(find.byType(ModelAccessScreen), findsOneWidget);
    expect(find.byKey(const Key('model-access-screen')), findsOneWidget);
    // The route injects the budget writer, so every usage card can edit.
    final screen = tester.widget<ModelAccessScreen>(
      find.byType(ModelAccessScreen),
    );
    expect(screen.budgetWriter, isNotNull);
    expect(screen.isSessionCurrent, isNotNull);
    expect(screen.isSessionCurrent!(), isTrue);
    expect(find.text('连接宿主并解锁后才能管理模型接入。'), findsNothing);
  });

  testWidgets('a locked session only shows the honest SnackBar', (
    tester,
  ) async {
    final runtime = _Runtime(_Host())..isLocked = true;
    addTearDown(runtime.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(model: runtime, onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _reveal(tester, _entry());
    await tester.tap(_entry());
    await tester.pumpAndSettle();

    expect(find.byType(ModelAccessScreen), findsNothing);
    expect(find.text('连接宿主并解锁后才能管理模型接入。'), findsOneWidget);
  });

  testWidgets('a shell without a runtime connection only shows the SnackBar', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(model: TestShellModel(), onBack: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await _reveal(tester, _entry());
    await tester.tap(_entry());
    await tester.pumpAndSettle();

    expect(find.byType(ModelAccessScreen), findsNothing);
    expect(find.text('连接宿主并解锁后才能管理模型接入。'), findsOneWidget);
  });
}
