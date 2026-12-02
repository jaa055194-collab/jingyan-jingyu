import 'package:client_flutter/app/app_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Opens [dialog] from a real `showDialog` route, so the theme's
/// `dialogTheme` insets and constraints are the ones under test.
Future<void> _pumpDialog(WidgetTester tester, Size size, Widget dialog) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Scaffold(
        body: Builder(
          builder: (BuildContext context) => Center(
            child: FilledButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (BuildContext dialogContext) => dialog,
              ),
              child: const Text('打开对话框'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('打开对话框'));
  await tester.pumpAndSettle();
}

/// The visible dialog surface: the card [Material] inside the [AlertDialog].
Finder get _dialogSurface => find.descendant(
  of: find.byType(AlertDialog),
  matching: find.byWidgetPredicate(
    (Widget widget) => widget is Material && widget.type == MaterialType.card,
  ),
);

Widget _consentDialog() => AlertDialog(
  title: const Text('授权主人私聊'),
  content: const Text(
    '允许你的 AI 伙伴在这段 1:1 私聊中读取消息并回复。'
    '授权只对当前账户和这台设备生效，随时可以在设置中撤销；'
    '撤销后新的读取会停止，但已经保存的会话内容不会自动删除。',
  ),
  actions: <Widget>[
    TextButton(onPressed: () {}, child: const Text('暂不授权')),
    FilledButton(onPressed: () {}, child: const Text('允许')),
  ],
);

void main() {
  test('the theme carries the shared dialog size and insets', () {
    for (final Brightness brightness in Brightness.values) {
      final ThemeData theme = buildAppTheme(brightness);
      final DialogThemeData dialogTheme = theme.dialogTheme;
      expect(dialogTheme.constraints, appDialogConstraints);
      expect(dialogTheme.insetPadding, appDialogInsetPadding);
      expect(dialogTheme.constraints?.minWidth, 280);
      expect(dialogTheme.constraints?.maxWidth, 440);
    }
  });

  for (final Size size in const <Size>[Size(390, 844), Size(1280, 960)]) {
    testWidgets(
      'a consent dialog is proportional at ${size.width.toInt()}x${size.height.toInt()}',
      (WidgetTester tester) async {
        await _pumpDialog(tester, size, _consentDialog());

        expect(find.byType(AlertDialog), findsOneWidget);
        expect(_dialogSurface, findsOneWidget);
        final Rect surface = tester.getRect(_dialogSurface);
        final EdgeInsets insets = buildAppTheme(Brightness.light)
            .dialogTheme
            .insetPadding!;
        final double available = size.width - insets.horizontal;
        final double expected = available < 440 ? available : 440;

        // The theme constraint caps the dialog instead of the long content
        // stretching it across the whole window.
        expect(surface.width, closeTo(expected, 0.5));
        expect(surface.width, lessThanOrEqualTo(440.5));
        expect(surface.width, greaterThanOrEqualTo(279.5));
        expect(surface.width, lessThanOrEqualTo(available + 0.5));
        expect(
          surface.left,
          closeTo((size.width - surface.width) / 2, 1),
          reason: 'the dialog stays horizontally centred inside its insets',
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('long dialog content scrolls at phone size', (
    WidgetTester tester,
  ) async {
    final String body = List<String>.generate(
      40,
      (int index) => '第 ${index + 1} 条：这里是需要滚动查看的说明文字，不省略。',
    ).join('\n');
    await _pumpDialog(
      tester,
      const Size(390, 844),
      AlertDialog(
        scrollable: true,
        title: const Text('使用说明'),
        content: Text(body),
        actions: <Widget>[
          TextButton(onPressed: () {}, child: const Text('知道了')),
        ],
      ),
    );

    expect(tester.takeException(), isNull);
    final Finder scrollView = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(SingleChildScrollView),
    );
    expect(scrollView, findsOneWidget);
    final ScrollableState scrollable = tester.state<ScrollableState>(
      find.descendant(of: scrollView, matching: find.byType(Scrollable)),
    );
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    expect(scrollable.position.pixels, 0);

    await tester.drag(scrollView, const Offset(0, -220));
    await tester.pumpAndSettle();

    expect(scrollable.position.pixels, greaterThan(0));
    expect(tester.takeException(), isNull);
  });
}
