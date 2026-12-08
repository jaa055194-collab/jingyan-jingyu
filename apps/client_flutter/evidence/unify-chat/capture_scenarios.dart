import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_hub/ai_hub_screen.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../test/ui_test.dart' show TestShellModel;
import 'capture_common.dart';

class _AfterHubModel extends TestShellModel {
  _AfterHubModel({required this.hostConfig, bool online = true}) {
    connectedAccountId = 'owner-a';
    this.online = online;
    queuedCount = 0;
  }

  @override
  bool ownAiLoaded = true;
  final List<ShellOwnedAi> accounts = const [
    ShellOwnedAi(accountId: 'ai-a', displayName: '潮汐', disabled: false),
  ];
  final PrivateAiHostChatConfig hostConfig;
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

  @override
  Future<OwnAiChatEntry> checkOwnAiChatEntry(String aiAccountId) async =>
      OwnAiChatEntry.ready;

  @override
  Future<PrivateAiHostChatConfig> readOwnAiHostChatConfig(
    String aiAccountId,
  ) async => hostConfig;
}

const _httpsHost = PrivateAiHostChatConfig(
  status: PrivateAiHostChatStatus.configured,
  providerName: '宿主供应商 A',
  model: 'host/chat-v1',
  baseUrl: 'https://model.example.test/v1',
  phoneEndpoint: 'https://model.example.test/v1/chat/completions',
);

const _httpHost = PrivateAiHostChatConfig(
  status: PrivateAiHostChatStatus.configured,
  providerName: '宿主供应商 A',
  model: 'host/chat-v1',
  baseUrl: 'http://host.example.test/v1',
  phoneEndpoint: null,
);

Widget _hubHome(_AfterHubModel model) => Scaffold(
  body: ListenableBuilder(
    listenable: model,
    builder: (_, _) => AiHubScreen(
      model: model,
      onOpenOwnAiChat: (_, _) async {},
      onOpenLocalPrivateChat: (_) {},
    ),
  ),
);

Future<void> _pumpHub(WidgetTester tester, _AfterHubModel model) async {
  await tester.pumpWidget(buildUnifyChatCaptureApp(_hubHome(model)));
  await tester.pumpAndSettle();
  await revealUnifyChatRow(
    tester,
    find.byKey(const Key('android-ai-row-ai-a')),
  );
}

Future<void> _openModelSettings(
  WidgetTester tester,
  PrivateAiHostChatConfig config,
) async {
  final chat = UnifyChatCapturePort();
  addTearDown(chat.dispose);
  await tester.pumpWidget(
    buildUnifyChatCaptureApp(
      AndroidPrivateAiScreen(chat: chat, readHostConfig: () async => config),
    ),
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
  expect(stage, 'after');

  // A: the same AI now has a host-backed primary entry and an explicit local
  // fallback, each with its own subtitle.
  await _pumpHub(tester, _AfterHubModel(hostConfig: _httpsHost));
  expect(find.text('使用宿主已配置模型'), findsOneWidget);
  expect(find.text('离线模式：本机直连（自备密钥）'), findsOneWidget);
  await capture('unify-chat-a-ai-hub-after');

  // B: host offline is a deliberate confirmation, never a silent direct jump.
  await _pumpHub(tester, _AfterHubModel(hostConfig: _httpsHost, online: false));
  await tester.tap(find.byKey(const Key('android-ai-open-chat-ai-a')));
  await tester.pumpAndSettle();
  expect(find.text('当前为离线模式：本机直连'), findsOneWidget);
  expect(find.text('进入本机直连'), findsOneWidget);
  await capture('unify-chat-b-offline-dialog-after');

  // C: read-only host metadata appears at the top of the local settings.
  await _openModelSettings(tester, _httpsHost);
  expect(find.text('宿主 Provider：宿主供应商 A'), findsOneWidget);
  expect(find.text('宿主模型：host/chat-v1'), findsOneWidget);
  expect(find.text('宿主 API 地址：https://model.example.test/v1'), findsOneWidget);
  await capture('unify-chat-c-host-config-https-after');

  // D: HTTP is not silently dropped; the manual HTTPS action is explicit.
  await _openModelSettings(tester, _httpHost);
  expect(find.text('宿主地址为 http，手机直连需 https，请手动填写'), findsOneWidget);
  await capture('unify-chat-d-host-config-http-after');
}
