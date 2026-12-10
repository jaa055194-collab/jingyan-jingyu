import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/ai_config/owner_model_proactive_card.dart';
import 'package:client_flutter/features/ai_config/owner_rule_greeting_card.dart';
import 'package:client_flutter/features/chat/chat_pane.dart';
import 'package:client_flutter/features/chat/image_generation_workbench.dart';
import 'package:client_flutter/net/host_connection.dart';
import 'package:client_flutter/net/image_generation_api.dart';
import 'package:client_flutter/net/owner_model_proactive_api.dart';
import 'package:client_flutter/net/owner_rule_greeting_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:material_ui/material_ui.dart';

import 'support/owner_rule_greeting_fixture.dart'
    show GreetingConnection, greetingJson, greetingProfileA;
import 'ui_test.dart' show TestShellModel;

/// P1 dead-end repair: the budget / image-config notices must offer an optional
/// "go configure" action when a callback is injected, and stay text-only when it
/// is null (default preserves the existing behavior). These tests drive the real
/// widgets; only the host boundary is synthetic.
void main() {
  group('OwnerModelProactiveCard budget dead-end', () {
    late _ProactiveHost host;
    setUp(() => host = _ProactiveHost());
    tearDown(() async => host.close());

    Future<void> pump(WidgetTester t, {VoidCallback? onOpen}) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OwnerModelProactiveCard(
                api: OwnerModelProactiveApi(host),
                profileId: 'profile-a',
                aiLabel: '主动示例 A',
                isCurrent: () => true,
                canContactHost: () => true,
                onOpenModelAccess: onOpen,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('owner-model-proactive-read')));
      await t.pumpAndSettle();
    }

    testWidgets('budget outage offers configure action when callback injected', (
      t,
    ) async {
      host.settings = _proactiveJson(budgetReady: false);
      var opened = 0;
      await pump(t, onOpen: () => opened++);
      final action = find.byKey(
        const Key('owner-model-proactive-open-model-access'),
      );
      expect(action, findsOneWidget);
      await t.ensureVisible(action);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('budget outage stays text-only when callback null', (t) async {
      host.settings = _proactiveJson(budgetReady: false);
      await pump(t);
      expect(
        find.byKey(const Key('owner-model-proactive-open-model-access')),
        findsNothing,
      );
      expect(find.textContaining('预算暂不可用'), findsWidgets);
    });

    testWidgets('budget ready shows no configure action', (t) async {
      host.settings = _proactiveJson(budgetReady: true);
      await pump(t, onOpen: () {});
      expect(
        find.byKey(const Key('owner-model-proactive-open-model-access')),
        findsNothing,
      );
    });
  });

  group('OwnerRuleGreetingCard budget dead-end', () {
    late GreetingConnection host;
    setUp(() => host = GreetingConnection());
    tearDown(() async => host.close());

    Future<void> pump(WidgetTester t, {VoidCallback? onOpen}) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: OwnerRuleGreetingCard(
                api: OwnerRuleGreetingApi(host),
                profileId: greetingProfileA,
                aiLabel: '问候示例 A',
                isCurrent: () => true,
                canContactHost: () => true,
                onOpenModelAccess: onOpen,
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tap(find.byKey(const Key('owner-rule-greeting-read')));
      await t.pumpAndSettle();
    }

    testWidgets('budget outage offers configure action when callback injected', (
      t,
    ) async {
      host.settings[greetingProfileA] = greetingJson(budgetReady: false);
      var opened = 0;
      await pump(t, onOpen: () => opened++);
      final action = find.byKey(
        const Key('owner-rule-greeting-open-model-access'),
      );
      expect(action, findsOneWidget);
      await t.ensureVisible(action);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('budget outage stays text-only when callback null', (t) async {
      host.settings[greetingProfileA] = greetingJson(budgetReady: false);
      await pump(t);
      expect(
        find.byKey(const Key('owner-rule-greeting-open-model-access')),
        findsNothing,
      );
    });

    testWidgets('budget ready shows no configure action', (t) async {
      host.settings[greetingProfileA] = greetingJson(budgetReady: true);
      await pump(t, onOpen: () {});
      expect(
        find.byKey(const Key('owner-rule-greeting-open-model-access')),
        findsNothing,
      );
    });
  });

  group('ImageGenerationWorkbench error dead-end', () {
    Future<void> pump(
      WidgetTester t, {
      required Future<void> Function(ImageGenerationWorkbenchRequest) onGenerate,
      VoidCallback? onOpen,
    }) async {
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showImageGenerationWorkbench(
                  context,
                  onGenerate: onGenerate,
                  onOpenModelAccess: onOpen,
                ),
                child: const Text('open-workbench'),
              ),
            ),
          ),
        ),
      );
      await t.tap(find.text('open-workbench'));
      await t.pumpAndSettle();
    }

    testWidgets('config dead-end error offers action when callback injected', (
      t,
    ) async {
      var opened = 0;
      await pump(
        t,
        onGenerate: (_) async =>
            throw const FormatException('画图工具未绑定或已关闭'),
        onOpen: () => opened++,
      );
      await t.enterText(find.byKey(const Key('image-prompt')), '一只鲸鱼');
      await t.tap(find.byKey(const Key('image-generate')));
      await t.pumpAndSettle();
      final action = find.byKey(const Key('image-open-model-access'));
      expect(action, findsOneWidget);
      await t.tap(action);
      await t.pumpAndSettle();
      expect(opened, 1);
    });

    testWidgets('prompt validation error shows no configure action', (t) async {
      await pump(
        t,
        onGenerate: (_) async {},
        onOpen: () {},
      );
      await t.tap(find.byKey(const Key('image-generate')));
      await t.pumpAndSettle();
      expect(find.textContaining('请输入 1–4000 字'), findsOneWidget);
      expect(find.byKey(const Key('image-open-model-access')), findsNothing);
    });

    testWidgets('config dead-end stays text-only when callback null', (t) async {
      await pump(
        t,
        onGenerate: (_) async =>
            throw const FormatException('生图模型暂不可用；不会自动重复请求。'),
      );
      await t.enterText(find.byKey(const Key('image-prompt')), '一只鲸鱼');
      await t.tap(find.byKey(const Key('image-generate')));
      await t.pumpAndSettle();
      expect(find.byKey(const Key('image-open-model-access')), findsNothing);
    });
  });

  group('ChatPane /画图 inline dead-end', () {
    testWidgets('config dead-end notice offers action and opens model access', (
      t,
    ) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final model = _DeadEndChatModel();
      addTearDown(model.dispose);
      await t.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (context, _) => ChatPane(model: model),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      model.updateDraft('/画图 一只鲸鱼');
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(find.text('画图工具未绑定或已关闭'), findsOneWidget);
      final action = find.byKey(const Key('chat-image-open-model-access'));
      expect(action, findsOneWidget);
      await t.ensureVisible(action);
      await t.tap(action);
      await t.pumpAndSettle();
      // TestShellModel is not a ClientRuntime: openModelAccess keeps its honest
      // precondition SnackBar instead of pushing a route.
      expect(find.text('连接宿主并解锁后才能管理模型接入。'), findsOneWidget);
    });

    testWidgets('success notice shows no configure action', (t) async {
      t.view.physicalSize = const Size(390, 844);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final model = _DeadEndChatModel(fail: false);
      addTearDown(model.dispose);
      await t.pumpWidget(
        MaterialApp(
          theme: buildAppTheme(Brightness.light),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: model,
              builder: (context, _) => ChatPane(model: model),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      model.updateDraft('/画图 一只鲸鱼');
      await t.pumpAndSettle();
      await t.tap(find.byTooltip('发送'));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('chat-image-open-model-access')),
        findsNothing,
      );
    });
  });
}

Map<String, Object?> _proactiveJson({bool budgetReady = true}) => {
  'revision': 0,
  'enabled': false,
  'localMinute': 540,
  'offsetMinutes': null,
  'quietStartMinute': 1380,
  'quietEndMinute': 480,
  'intervalMinutes': 1440,
  'globalBlocked': false,
  'globalRevision': 0,
  'socialLevel': 'L3',
  'chatRevision': 1,
  'budgetReady': budgetReady,
  'lastSentAt': null,
};

class _ProactiveHost extends HostConnection {
  _ProactiveHost() : super(Uri.parse('http://proactive.invalid'), 'synthetic');
  Map<String, Object?> settings = _proactiveJson();
  Map<String, Object?> global = {'revision': 0, 'blocked': false};

  @override
  Future<Map<String, Object?>> request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool retryAuthentication = true,
    bool allowEmptySuccess = false,
  }) async {
    if (path == '/api/v1/accounts/me/owner-model-proactive') {
      return global;
    }
    if (path == '/api/v1/ai-profiles/profile-a/owner-model-proactive' &&
        method == 'GET') {
      return {
        ...settings,
        'globalBlocked': global['blocked'],
        'globalRevision': global['revision'],
      };
    }
    throw StateError('unexpected $method $path');
  }
}

const _imageSettings = ImageGenerationSettings(
  ownerId: 'owner',
  aiProfileId: 'profile-1',
  imageEnabled: true,
  onUserRequest: true,
  chatUnprompted: false,
  diaryIllustration: false,
  momentIllustration: false,
  stickerGeneration: false,
  selfieShare: false,
  proactiveToOwner: false,
  toFriends: false,
  approvalRequired: true,
  dailyCap: 5,
  generateImageVisible: true,
);

class _DeadEndChatModel extends TestShellModel {
  _DeadEndChatModel({this.fail = true}) {
    connectedAccountId = 'owner';
    selectedConversationId = 'conversation-1';
    online = true;
    conversations = const [
      ShellConversation(id: 'conversation-1', title: '小鲸', kind: 'direct'),
    ];
  }
  final bool fail;

  @override
  Future<ImageGenerationSettings?> imageGenerationSettingsFor(
    String conversationId,
  ) async => _imageSettings;

  @override
  Future<GeneratedImageRecord?> generateImageFor(
    String conversationId, {
    required String prompt,
    String? negativePrompt,
    String? style,
    String? aspectRatio,
    int? seed,
  }) async {
    if (fail) {
      throw const HostRequestException(
        Failure(FailureCode.notFound, 'synthetic unbound'),
      );
    }
    return GeneratedImageRecord(
      id: 'generation-1',
      ownerId: 'owner',
      aiProfileId: 'profile-1',
      requestId: 'request-1',
      status: 'completed',
      scene: 'user_request',
      usageDay: '2026-12-07',
      providerId: 'provider-1',
      model: 'image-model',
      attachmentId: 'attachment-1',
      policyCategory: null,
      generated: true,
      generatedLabel: '生成',
      createdAt: DateTime.parse('2026-12-07T00:00:00Z'),
      completedAt: DateTime.parse('2026-12-07T00:00:01Z'),
    );
  }
}
