import 'dart:typed_data';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/group_tools/group_album_screen.dart';
import 'package:client_flutter/net/group_media_api.dart';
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

const _pngBytes = <int>[
  137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, 73, 72, 68, 82, //
  0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, 31, 21, 196, 137, //
  0, 0, 0, 10, 73, 68, 65, 84, 120, 156, 99, 0, 1, 0, 0, 5, 0, //
  1, 13, 10, 45, 180, 0, 0, 0, 0, 73, 69, 78, 68, 174, 66, 96, 130, //
];

GroupAlbumItem _albumItem() => GroupAlbumItem(
  id: 'album-1',
  conversationId: 'group-1',
  uploaderId: 'me',
  attachmentId: 'attachment-1',
  createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
  mime: 'image/png',
  size: _pngBytes.length,
);

/// Opens the real group album screen and its full-screen photo viewer.
Future<void> _pumpAlbumViewer(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: GroupAlbumScreen(
        conversationId: 'group-1',
        myAccountId: 'me',
        loadItems: () async => <GroupAlbumItem>[_albumItem()],
        readImage: (String itemId) async => Uint8List.fromList(_pngBytes),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('album-item-album-1')));
  await tester.pumpAndSettle();
}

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

  for (final Size size in const <Size>[Size(390, 844), Size(1280, 960)]) {
    testWidgets('the album photo viewer keeps the full viewport at '
        '${size.width.toInt()}x${size.height.toInt()}', (
      WidgetTester tester,
    ) async {
      await _pumpAlbumViewer(tester, size);

      expect(find.byKey(const Key('album-fullscreen')), findsOneWidget);
      final Finder surface = find.descendant(
        of: find.byKey(const Key('album-fullscreen')),
        matching: find.byWidgetPredicate(
          (Widget widget) =>
              widget is Material && widget.type == MaterialType.card,
        ),
      );
      expect(surface, findsOneWidget);
      final Rect rect = tester.getRect(surface);
      // The full-bleed image viewer ignores the shared text-dialog cap.
      expect(rect.width, closeTo(size.width, 1));
      expect(rect.height, closeTo(size.height, 1));
      expect(rect.left, closeTo(0, 1));
      expect(rect.top, closeTo(0, 1));
      expect(find.byKey(const Key('album-fullscreen-close')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
