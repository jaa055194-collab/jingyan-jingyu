import 'dart:io';

import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/runtime.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/group_tools/group_tools_hub.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// UI PR evidence for the group AI configuration entry.
///
/// The same file must compile both before (a286c53, no group AI client) and
/// after this PR. It therefore drives production UI through keys and text only;
/// it never references the new page or API types. Overlay sheets and pushed
/// pages are inside the captured [RepaintBoundary] because that boundary wraps
/// the whole [MaterialApp].
///
/// Run from `apps/client_flutter`:
///   flutter test evidence/group-ai/group_ai_evidence_test.dart \
///     --update-goldens --no-pub \
///     --dart-define=CAPTURE_STAGE=before \
///     --dart-define=CAPTURE_CJK_FONT=C:\Windows\Fonts\simhei.ttf \
///     --dart-define=CAPTURE_ICON_FONT=...\MaterialIcons-Regular.otf
///
/// Use `CAPTURE_STAGE=after` in the PR worktree. The before run only captures
/// the existing group tools panel; the after run captures the entry, owner page,
/// member read-only page, and conflict state.
const String _stage = String.fromEnvironment('CAPTURE_STAGE');
const bool _isBefore = _stage == 'before';
const bool _isAfter = _stage == 'after';
const Key _boundary = Key('group-ai-evidence');
const String _conversationId = 'conv-1';
const String _settingsPath = '/api/v1/conversations/conv-1/ai-settings';

Map<String, Object?> _hostSettings() => <String, Object?>{
  'dailyCap': 30,
  'maxPerRound': 2,
  'minIntervalSeconds': 30,
  'autonomousInterjection': true,
  'interjectionGapSeconds': 600,
  'hosting': false,
};

class _CaptureConnection extends HostConnection {
  _CaptureConnection({this.conflictOnSave = false})
    : super(Uri.parse('http://127.0.0.1:9'), 'capture-token');

  final bool conflictOnSave;
  Map<String, Object?> settings = _hostSettings();
  int settingsReads = 0;

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path != _settingsPath) {
      throw StateError('unexpected capture request: $method $path');
    }
    if (method == 'GET') {
      settingsReads++;
      // Page load gets the baseline snapshot. A later save preflight gets a
      // different snapshot, which exercises the real conflict UI.
      if (conflictOnSave && settingsReads >= 2) {
        return <String, Object?>{
          ...settings,
          'dailyCap': (settings['dailyCap']! as int) + 1,
        };
      }
      return Map<String, Object?>.of(settings);
    }
    if (method == 'PUT') {
      settings = <String, Object?>{
        ...settings,
        ...?body,
        'autonomousInterjection':
            body?['hosting'] == true || body?['autonomousInterjection'] == true,
        'minIntervalSeconds': settings['minIntervalSeconds'],
      };
      return const <String, Object?>{};
    }
    throw StateError('unexpected capture request: $method $path');
  }
}

class _CaptureRuntime extends ClientRuntime {
  _CaptureRuntime(
    this._host, {
    required this.accountId,
    required this.ownerAccountId,
  }) {
    connection = _host;
  }

  final _CaptureConnection _host;
  final String accountId;
  final String ownerAccountId;

  @override
  String? get connectedAccountId => accountId;
  @override
  bool get locked => false;
  @override
  bool get online => true;
  @override
  List<ShellConversation> get conversations => <ShellConversation>[
    ShellConversation(
      id: _conversationId,
      title: '鲸语产品群',
      kind: 'group',
      ownerAccountId: ownerAccountId,
    ),
  ];
}

class _CaptureHarness extends StatelessWidget {
  const _CaptureHarness({required this.model});

  final ShellViewModel model;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: FilledButton(
        key: const Key('capture-open-group-tools'),
        onPressed: () => openGroupTools(context, model, _conversationId),
        child: const Text('打开群工具'),
      ),
    ),
  );
}

bool _fontsLoaded = false;

Future<void> _loadFonts() async {
  if (_fontsLoaded) return;
  final cjkPath = const String.fromEnvironment('CAPTURE_CJK_FONT');
  if (cjkPath.isNotEmpty) {
    final file = File(cjkPath);
    if (file.existsSync()) {
      final bytes = file.readAsBytesSync();
      for (final family in <String>['Ahem', 'Roboto', 'CaptureCJK']) {
        await (FontLoader(
          family,
        )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
    }
  }
  final iconPath = const String.fromEnvironment('CAPTURE_ICON_FONT');
  if (iconPath.isNotEmpty) {
    final file = File(iconPath);
    if (file.existsSync()) {
      await (FontLoader('MaterialIcons')..addFont(
            Future.value(ByteData.sublistView(file.readAsBytesSync())),
          ))
          .load();
    }
  }
  _fontsLoaded = true;
}

Future<void> _pumpEvidence(WidgetTester tester, _CaptureRuntime runtime) async {
  tester.view.physicalSize = const Size(390, 844);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildAppTheme(Brightness.light),
        home: _CaptureHarness(model: runtime),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _openGroupTools(WidgetTester tester) async {
  await tester.tap(find.byKey(const Key('capture-open-group-tools')));
  await tester.pumpAndSettle();
}

Future<void> _openGroupAiPage(WidgetTester tester) async {
  await _openGroupTools(tester);
  final entry = find.byKey(const Key('group-settings-ai'));
  await tester.scrollUntilVisible(
    entry,
    140,
    scrollable: find.byType(Scrollable).last,
  );
  await tester.pumpAndSettle();
  await tester.tap(entry);
  await tester.pumpAndSettle();
}

Future<void> _capture(WidgetTester tester, String relativePath) async {
  // matchesGoldenFile resolves `relativePath` against this test file's
  // directory; create the same project-relative directory first.
  File('evidence/group-ai/$relativePath').parent.createSync(recursive: true);
  await expectLater(find.byKey(_boundary), matchesGoldenFile(relativePath));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('before: group tools panel has no group AI settings section', (
    tester,
  ) async {
    await _loadFonts();
    final connection = _CaptureConnection();
    final runtime = _CaptureRuntime(
      connection,
      accountId: 'owner-1',
      ownerAccountId: 'owner-1',
    );
    addTearDown(runtime.dispose);
    addTearDown(connection.close);
    await _pumpEvidence(tester, runtime);
    await _openGroupTools(tester);
    await tester.scrollUntilVisible(
      find.byKey(const Key('group-tools-calendar')),
      140,
      scrollable: find.byType(Scrollable).last,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('group-settings-ai')), findsNothing);
    await _capture(tester, 'before/01-group-tools-panel-390x844.png');
    expect(tester.takeException(), isNull);
  }, skip: !_isBefore);

  testWidgets(
    'after: group settings exposes the group AI configuration entry',
    (tester) async {
      await _loadFonts();
      final connection = _CaptureConnection();
      final runtime = _CaptureRuntime(
        connection,
        accountId: 'owner-1',
        ownerAccountId: 'owner-1',
      );
      addTearDown(runtime.dispose);
      addTearDown(connection.close);
      await _pumpEvidence(tester, runtime);
      await _openGroupTools(tester);
      final entry = find.byKey(const Key('group-settings-ai'));
      await tester.scrollUntilVisible(
        entry,
        140,
        scrollable: find.byType(Scrollable).last,
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('group-settings-title')), findsOneWidget);
      await _capture(tester, 'after/01-group-settings-entry-390x844.png');
      expect(tester.takeException(), isNull);
    },
    skip: !_isAfter,
  );

  testWidgets('after: owner sees editable host settings', (tester) async {
    await _loadFonts();
    final connection = _CaptureConnection();
    final runtime = _CaptureRuntime(
      connection,
      accountId: 'owner-1',
      ownerAccountId: 'owner-1',
    );
    addTearDown(runtime.dispose);
    addTearDown(connection.close);
    await _pumpEvidence(tester, runtime);
    await _openGroupAiPage(tester);
    expect(find.byKey(const Key('group-ai-daily-cap')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-readonly')), findsNothing);
    await _capture(tester, 'after/02-owner-config-390x844.png');
    expect(tester.takeException(), isNull);
  }, skip: !_isAfter);

  testWidgets('after: non-owner sees an explicit read-only page', (
    tester,
  ) async {
    await _loadFonts();
    final connection = _CaptureConnection();
    final runtime = _CaptureRuntime(
      connection,
      accountId: 'member-1',
      ownerAccountId: 'owner-1',
    );
    addTearDown(runtime.dispose);
    addTearDown(connection.close);
    await _pumpEvidence(tester, runtime);
    await _openGroupAiPage(tester);
    expect(find.byKey(const Key('group-ai-readonly')), findsOneWidget);
    expect(find.byKey(const Key('group-ai-save')), findsNothing);
    await _capture(tester, 'after/03-member-readonly-390x844.png');
    expect(tester.takeException(), isNull);
  }, skip: !_isAfter);

  testWidgets(
    'after: a changed host snapshot shows the conflict and reload action',
    (tester) async {
      await _loadFonts();
      final connection = _CaptureConnection(conflictOnSave: true);
      final runtime = _CaptureRuntime(
        connection,
        accountId: 'owner-1',
        ownerAccountId: 'owner-1',
      );
      addTearDown(runtime.dispose);
      addTearDown(connection.close);
      await _pumpEvidence(tester, runtime);
      await _openGroupAiPage(tester);

      final dailyCap = find.byKey(const Key('group-ai-daily-cap'));
      await tester.ensureVisible(dailyCap);
      await tester.enterText(dailyCap, '40');
      final save = find.byKey(const Key('group-ai-save'));
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      final conflict = find.byKey(const Key('group-ai-conflict'));
      expect(conflict, findsOneWidget);
      await tester.ensureVisible(conflict);
      await tester.pumpAndSettle();
      await _capture(tester, 'after/04-conflict-390x844.png');
      expect(tester.takeException(), isNull);
    },
    skip: !_isAfter,
  );
}
