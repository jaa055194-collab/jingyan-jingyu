import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/profile/profile_avatar.dart';
import 'package:client_flutter/features/profile/profile_preferences.dart';
import 'package:client_flutter/features/profile/profile_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'ui_test.dart' show TestShellModel;

/// A view-model double that records local profile writes like the runtime.
class _ProfileModel extends TestShellModel {
  _ProfileModel() {
    connectedAccountId = 'acct-1234';
    online = true;
  }

  String storedDisplayName = '';
  String storedSignature = '';
  String storedAvatarStyle = ProfileAvatarStyleIds.defaultStyle;
  final List<String> displayNameWrites = <String>[];
  final List<String> signatureWrites = <String>[];
  final List<String> avatarWrites = <String>[];
  bool failNextDisplayNameWrite = false;
  bool failNextSignatureWrite = false;
  bool failNextAvatarWrite = false;

  @override
  String get profileDisplayName => storedDisplayName;

  @override
  String get profileSignature => storedSignature;

  @override
  String get profileAvatarStyle => storedAvatarStyle;

  @override
  Future<void> setProfileDisplayName(String value) async {
    if (busy) {
      return;
    }
    if (failNextDisplayNameWrite) {
      failNextDisplayNameWrite = false;
      error = '本机存储写入失败';
      notifyListeners();
      return;
    }
    displayNameWrites.add(value);
    storedDisplayName = normalizeProfileDisplayName(value);
    error = null;
    notifyListeners();
  }

  @override
  Future<void> setProfileSignature(String value) async {
    if (busy) {
      return;
    }
    if (failNextSignatureWrite) {
      failNextSignatureWrite = false;
      error = '本机存储写入失败';
      notifyListeners();
      return;
    }
    signatureWrites.add(value);
    storedSignature = normalizeProfileSignature(value);
    error = null;
    notifyListeners();
  }

  @override
  Future<void> setProfileAvatarStyle(String value) async {
    if (busy) {
      return;
    }
    if (failNextAvatarWrite) {
      failNextAvatarWrite = false;
      error = '本机存储写入失败';
      notifyListeners();
      return;
    }
    avatarWrites.add(value);
    storedAvatarStyle = normalizeProfileAvatarStyleId(value);
    error = null;
    notifyListeners();
  }
}

Future<_ProfileModel> _pumpProfile(
  WidgetTester tester, {
  _ProfileModel? model,
  double textScale = 1,
  Size size = const Size(760, 1600),
}) async {
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final _ProfileModel target = model ?? _ProfileModel();
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: Builder(
        builder: (BuildContext context) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: ProfileScreen(model: target),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return target;
}

Future<void> _revealAndTap(WidgetTester tester, Key key) async {
  final Finder finder = find.byKey(key);
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

String? _textOf(WidgetTester tester, Key key) =>
    tester.widget<Text>(find.byKey(key)).data;

void main() {
  testWidgets('renders the real account state and the local-only note', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = await _pumpProfile(tester);

    expect(find.text('个人资料'), findsOneWidget);
    expect(find.byKey(const Key('profile-avatar-preview')), findsOneWidget);
    expect(_textOf(tester, const Key('profile-account-id')), 'acct-1234');
    expect(_textOf(tester, const Key('profile-connection-state')), '已连接 · 在线');
    expect(_textOf(tester, const Key('profile-lock-state')), '未锁定');
    expect(
      _textOf(tester, const Key('profile-display-name')),
      'acct-1234',
      reason: 'no local override yet: the account id is the honest default',
    );
    expect(find.text('还没有签名'), findsOneWidget);
    expect(find.byKey(const Key('profile-name-field')), findsOneWidget);
    expect(find.byKey(const Key('profile-signature-field')), findsOneWidget);
    expect(find.byKey(const Key('profile-save')), findsOneWidget);
    expect(
      find.textContaining('只保存在这台设备上'),
      findsWidgets,
      reason: 'the page states honestly that the host cannot see these fields',
    );
    expect(model.displayNameWrites, isEmpty);

    await expectLater(tester, meetsGuideline(androidTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
  });

  testWidgets('shows unconnected, offline and locked states honestly', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()
      ..connectedAccountId = null
      ..online = false
      ..locked = true;
    await _pumpProfile(tester, model: model);

    expect(_textOf(tester, const Key('profile-account-id')), '未登录');
    expect(_textOf(tester, const Key('profile-connection-state')), '未连接宿主');
    expect(_textOf(tester, const Key('profile-lock-state')), '已锁定');
    expect(find.text('已锁定'), findsWidgets);
    expect(find.byKey(const Key('profile-locked-note')), findsOneWidget);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('profile-name-field')))
          .enabled,
      isFalse,
    );
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('profile-save')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<OutlinedButton>(
            find.byKey(const Key('profile-change-avatar')),
          )
          .onPressed,
      isNull,
    );
    expect(
      _textOf(tester, const Key('profile-display-name')),
      '我',
      reason: 'without an account the honest default name is 「我」',
    );
  });

  testWidgets('picking an avatar style saves immediately and marks it', (
    WidgetTester tester,
  ) async {
    final SemanticsHandle semantics = tester.ensureSemantics();
    final _ProfileModel model = await _pumpProfile(tester);

    await _revealAndTap(tester, const Key('profile-change-avatar'));
    expect(find.byKey(const Key('profile-avatar-sheet')), findsOneWidget);
    for (final ProfileAvatarStyle style in profileAvatarStyles) {
      expect(
        find.byKey(Key('profile-avatar-style-${style.id}')),
        findsOneWidget,
        reason: 'every built-in style is offered',
      );
    }
    expect(model.avatarWrites, isEmpty);
    expect(
      find.descendant(
        of: find.byKey(const Key('profile-avatar-style-letter')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
      reason: 'the current style is marked with a check, not colour alone',
    );

    await _revealAndTap(tester, const Key('profile-avatar-style-spark'));
    expect(model.avatarWrites, [ProfileAvatarStyleIds.spark]);
    expect(model.storedAvatarStyle, ProfileAvatarStyleIds.spark);
    expect(find.byKey(const Key('profile-avatar-notice')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const Key('profile-avatar-style-spark')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const Key('profile-avatar-style-letter')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsNothing,
    );
    expect(
      tester.getSemantics(find.bySemanticsLabel('星光头像，当前使用')),
      isSemantics(
        label: '星光头像，当前使用',
        isSelected: true,
        isButton: true,
        hasTapAction: true,
      ),
    );

    await _revealAndTap(tester, const Key('profile-avatar-done'));
    expect(find.byKey(const Key('profile-avatar-sheet')), findsNothing);
    expect(
      tester
          .widget<ProfileAvatar>(
            find.byKey(const Key('profile-avatar-preview')),
          )
          .styleId,
      ProfileAvatarStyleIds.spark,
    );
    semantics.dispose();
  });

  testWidgets('revert restores the default avatar', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()
      ..storedAvatarStyle = ProfileAvatarStyleIds.pine;
    await _pumpProfile(tester, model: model);

    await _revealAndTap(tester, const Key('profile-change-avatar'));
    expect(
      tester
          .widget<TextButton>(find.byKey(const Key('profile-avatar-revert')))
          .onPressed,
      isNotNull,
    );
    await _revealAndTap(tester, const Key('profile-avatar-revert'));

    expect(model.avatarWrites.last, ProfileAvatarStyleIds.defaultStyle);
    expect(model.storedAvatarStyle, ProfileAvatarStyleIds.defaultStyle);
  });

  testWidgets('validates, then saves the local name and signature', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = await _pumpProfile(tester);

    await _revealAndTap(tester, const Key('profile-save'));
    expect(find.text('昵称需要 1–24 个字符'), findsOneWidget);
    expect(model.displayNameWrites, isEmpty);

    await tester.enterText(
      find.byKey(const Key('profile-name-field')),
      '  小鲸  ',
    );
    await tester.enterText(
      find.byKey(const Key('profile-signature-field')),
      '海边的风',
    );
    await _revealAndTap(tester, const Key('profile-save'));

    expect(model.displayNameWrites, ['小鲸']);
    expect(model.signatureWrites, ['海边的风']);
    expect(find.byKey(const Key('profile-save-error')), findsNothing);
    expect(_textOf(tester, const Key('profile-display-name')), '小鲸');
    expect(_textOf(tester, const Key('profile-signature')), '海边的风');
    expect(find.text('昵称和签名已保存到这台设备'), findsOneWidget);
  });

  testWidgets('a failed save keeps the input and says so', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()
      ..failNextDisplayNameWrite = true;
    await _pumpProfile(tester, model: model);

    await tester.enterText(find.byKey(const Key('profile-name-field')), '小鲸');
    await _revealAndTap(tester, const Key('profile-save'));

    expect(find.byKey(const Key('profile-save-error')), findsOneWidget);
    expect(find.text('没有保存成功，修改还在本页。请稍后重试。'), findsOneWidget);
    expect(model.displayNameWrites, isEmpty);
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('profile-name-field')))
          .controller
          ?.text,
      '小鲸',
    );
  });

  testWidgets('a busy shell disables saving but keeps the fields editable', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()..busy = true;
    await _pumpProfile(tester, model: model);

    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('profile-save')))
          .onPressed,
      isNull,
    );
    expect(
      tester
          .widget<TextField>(find.byKey(const Key('profile-name-field')))
          .enabled,
      isTrue,
    );
    expect(find.byKey(const Key('profile-busy-note')), findsOneWidget);
  });

  testWidgets('copies the real connected account id', (
    WidgetTester tester,
  ) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await _pumpProfile(tester);

    await _revealAndTap(tester, const Key('profile-copy-account'));
    expect(copied, 'acct-1234');
    expect(find.text('账号 ID 已复制'), findsOneWidget);
  });

  testWidgets('a failed avatar save keeps the previous avatar and says so', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()
      ..storedAvatarStyle = ProfileAvatarStyleIds.pine
      ..failNextAvatarWrite = true;
    await _pumpProfile(tester, model: model);

    await _revealAndTap(tester, const Key('profile-change-avatar'));
    await _revealAndTap(tester, const Key('profile-avatar-style-spark'));

    expect(find.byKey(const Key('profile-avatar-error')), findsOneWidget);
    expect(find.text('头像没有保存成功，还是原来的头像。请重试。'), findsOneWidget);
    expect(model.storedAvatarStyle, ProfileAvatarStyleIds.pine);
    expect(
      find.descendant(
        of: find.byKey(const Key('profile-avatar-style-pine')),
        matching: find.byIcon(Icons.check_rounded),
      ),
      findsOneWidget,
    );
  });

  testWidgets('reverting the name and signature clears the local override', (
    WidgetTester tester,
  ) async {
    final _ProfileModel model = _ProfileModel()
      ..storedDisplayName = '小鲸'
      ..storedSignature = '海边的风';
    await _pumpProfile(tester, model: model);

    expect(_textOf(tester, const Key('profile-display-name')), '小鲸');
    await _revealAndTap(tester, const Key('profile-reset'));

    expect(model.displayNameWrites.last, isEmpty);
    expect(model.signatureWrites.last, isEmpty);
    expect(_textOf(tester, const Key('profile-display-name')), 'acct-1234');
    expect(find.text('还没有签名'), findsOneWidget);
    expect(find.text('已恢复默认昵称和签名'), findsOneWidget);
  });

  testWidgets('stays usable at 1.3x text scale on a phone width', (
    WidgetTester tester,
  ) async {
    await _pumpProfile(tester, textScale: 1.3, size: const Size(390, 1600));
    expect(tester.takeException(), isNull);

    await _revealAndTap(tester, const Key('profile-change-avatar'));
    expect(tester.takeException(), isNull);
    expect(find.text('脚印'), findsOneWidget);
    await _revealAndTap(tester, const Key('profile-avatar-done'));
    expect(tester.takeException(), isNull);
  });
}
