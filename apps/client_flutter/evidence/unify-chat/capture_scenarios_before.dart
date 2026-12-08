import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_hub/ai_hub_screen.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;
import 'capture_common.dart';

/// Baseline-compatible scenario adapter. Copy this file to baseline-latest as
/// capture_scenarios.dart; it deliberately references only a286c53 APIs.
class _BeforeHubModel extends TestShellModel {
  _BeforeHubModel() {
    connectedAccountId = 'owner-a';
    online = true;
    queuedCount = 0;
  }

  @override
  bool ownAiLoaded = true;
  final List<ShellOwnedAi> accounts = const [
    ShellOwnedAi(accountId: 'ai-a', displayName: '潮汐', disabled: false),
  ];
  final ShellOwnAiDirectState direct = const ShellOwnAiDirectState(
    phase: ShellOwnAiDirectPhase.ready,
    profileId: 'profile-a',
    revision: 3,
    enabled: true,
    conversationId: 'conversation-a',
  );
  Object? epoch;

  @override
  List<ShellOwnedAi> get ownAiAccounts => accounts;
  @override
  Object? get ownAiSessionContext => connectedAccountId;
  @override
  Object? get ownAiDirectContext =>
      authenticated && !locked ? (epoch ??= Object()) : null;
  @override
  ShellOwnAiDirectState ownAiDirectState(String aiAccountId) =>
      aiAccountId == 'ai-a' ? direct : const ShellOwnAiDirectState();

  @override
  Future<void> loadOwnAiDirectConsent(String aiAccountId) async {}
}

Widget _hubHome(_BeforeHubModel model) => Scaffold(
  body: ListenableBuilder(
    listenable: model,
    builder: (_, _) =>
        AiHubScreen(model: model, onOpenOwnAiChat: (_, _) async {}),
  ),
);

Future<void> _pumpHub(WidgetTester tester, _BeforeHubModel model) async {
  await tester.pumpWidget(buildUnifyChatCaptureApp(_hubHome(model)));
  await tester.pumpAndSettle();
  await revealUnifyChatRow(
    tester,
    find.byKey(const Key('android-ai-row-ai-a')),
  );
}

Future<void> _openModelSettings(WidgetTester tester) async {
  final chat = UnifyChatCapturePort();
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    buildUnifyChatCaptureApp(AndroidPrivateAiScreen(chat: chat)),
  );
  await tester.pump();
  await tester.tap(find.byKey(const Key('private-ai-menu')));
  await tester.pumpAndSettle();
  await tester.tap(find.byKey(const Key('private-ai-model-settings')));
  await tester.pumpAndSettle();
}

Future<void> runUnifyChatCaptureScenarios(
  WidgetTester tester, {
  required String stage,
  required UnifyChatCapture capture,
}) async {
  expect(stage, 'before');

  // A-before: one ambiguous Android private-chat entry, using the old subtitle.
  await _pumpHub(tester, _BeforeHubModel());
  expect(find.text('私聊我的 AI'), findsOneWidget);
  expect(find.text('直连模型服务；设置好后，宿主离线也能用'), findsOneWidget);
  expect(find.text('本机直连'), findsNothing);
  await capture('unify-chat-a-ai-hub-before');

  // C-before: the model dialog has no host Provider/model/base-URL echo at all.
  await _openModelSettings(tester);
  expect(find.text('宿主模型配置（只读）'), findsNothing);
  expect(find.text('HTTPS 对话接口地址'), findsOneWidget);
  await capture('unify-chat-c-model-settings-before');
}
