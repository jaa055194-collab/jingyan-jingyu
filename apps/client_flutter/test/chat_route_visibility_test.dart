import 'package:client_flutter/app/shell_app.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// M2：被上方路由覆盖的聊天不算"实际可见"。可见性由 shell 上报给 runtime，
/// 用于已读推进与前台低延迟同步；这里验证路由覆盖会把它翻转为 false。
class _VisibilityModel extends TestShellModel {
  final List<bool> visibility = [];

  @override
  void setChatVisible(bool visible) {
    if (visibility.isEmpty || visibility.last != visible) {
      visibility.add(visible);
    }
  }
}

void main() {
  testWidgets('a pushed route covers the chat surface; popping restores it', (
    tester,
  ) async {
    final model = _VisibilityModel();
    await tester.pumpWidget(WhaleChatApp(model: model));
    await tester.pumpAndSettle();
    expect(model.visibility, isNotEmpty);
    expect(model.visibility.last, isTrue);

    final context = tester.element(find.byType(NavigationRail));

    // A dialog opened from the chat (pins, reactions, confirmations) is a
    // PopupRoute: the chat stays its visible surface and its own predicates
    // must keep working.
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(content: Text('modal')),
    );
    await tester.pumpAndSettle();
    expect(find.text('modal'), findsOneWidget);
    expect(model.visibility.last, isTrue);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    expect(find.text('modal'), findsNothing);
    expect(model.visibility.last, isTrue);

    // A full-screen page route really covers the chat surface.
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: Text('cover'))),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('cover'), findsOneWidget);
    expect(model.visibility.last, isFalse);

    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    expect(find.text('cover'), findsNothing);
    expect(model.visibility.last, isTrue);
  });
}
