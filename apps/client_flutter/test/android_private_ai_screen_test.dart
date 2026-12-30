import 'dart:async';
import 'dart:typed_data';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/features/chat/android_private_ai_screen.dart';
import 'package:client_flutter/features/plugins/plugin_document.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _endpoint = 'https://model.example.test/v1/chat/completions';
const _otherEndpoint = 'https://other.example.test/api/chat/completions';
const _keyDraft = 'sk-test-phone-only-123';

// The widget is real; the route port stands in for the host, vault and provider.
class _Chat extends AndroidPrivateAiChatPort {
  _Chat({bool configured = true}) {
    if (configured) {
      model = 'reef/chat-v3';
      endpoint = _endpoint;
      keyConfigured = true;
      personaName = '潮汐';
      personaText = '温和地倾听，回答保持简短。';
      personaVersion = 7;
    }
  }

  @override
  String get aiName => '琉璃鲸';
  @override
  bool isCurrent = true;
  @override
  bool busy = false;
  @override
  bool online = true;
  @override
  bool initialized = true;
  @override
  bool localConfigured = false;
  @override
  String? model;
  @override
  String? endpoint;
  @override
  String? personaName;
  @override
  String? personaText;
  @override
  int? personaVersion;
  @override
  String? behaviorSnapshot;
  @override
  String? notice;
  @override
  bool keyConfigured = false;
  @override
  bool syncEnabled = false;
  @override
  List<PrivateAiExchange> exchanges = [];
  @override
  String? pendingUserText;
  PrivateAiChatMode activeMode = PrivateAiChatMode.chat;
  bool modesAvailable = false;
  @override
  PrivateAiChatMode get mode => activeMode;
  @override
  bool setMode(PrivateAiChatMode next) {
    if (next != PrivateAiChatMode.chat && !modesAvailable) {
      notice = '请先安装并启用模式与文档插件。';
      changed();
      return false;
    }
    activeMode = next;
    notice = null;
    changed();
    return true;
  }

  int? pendingCount;
  final localIndexes = <int>{};
  @override
  int get hostPendingCount => pendingCount ?? super.hostPendingCount;
  @override
  bool localOnlyAt(int index) => localIndexes.contains(index);

  int profileReads = 0;
  final settings = <({String endpoint, String model, String? apiKey})>[];
  final sends = <String>[];
  final syncChoices = <bool>[];
  int syncCalls = 0;
  int contextTurnsValue = 0;
  final contextTurnsChoices = <int>[];
  bool rejectContextTurns = false;
  @override
  int get contextTurns => contextTurnsValue;
  @override
  String? lastContextNotice;
  @override
  Future<bool> setContextTurns(int turns) async {
    contextTurnsChoices.add(turns);
    if (rejectContextTurns) {
      notice = '无法保存上下文轮数设置。';
      changed();
      return false;
    }
    contextTurnsValue = turns;
    notice = null;
    changed();
    return true;
  }

  bool rejectSave = false;
  Completer<bool>? sendResult;

  void changed() => notifyListeners();

  @override
  Future<bool> loadHostProfile() async {
    ++profileReads;
    personaName = '从宿主读取的人格';
    personaText = '倾听。';
    personaVersion = 8;
    changed();
    return true;
  }

  @override
  Future<bool> configure({
    required String endpoint,
    required String model,
    String? apiKey,
  }) async {
    settings.add((endpoint: endpoint, model: model, apiKey: apiKey));
    if (rejectSave ||
        (apiKey == null && (!keyConfigured || endpoint != this.endpoint))) {
      notice = '请检查地址并为此地址输入密钥。';
      changed();
      return false;
    }
    this.model = model;
    this.endpoint = endpoint;
    keyConfigured = true;
    notice = null;
    changed();
    return true;
  }

  @override
  Future<bool> send(String text) async {
    sends.add(text);
    final sent = await (sendResult?.future ?? Future.value(true));
    if (!sent) notice = '待同步记录已满，请先同步。';
    changed();
    return sent;
  }

  @override
  Future<void> setSyncEnabled(bool enabled) async {
    syncChoices.add(enabled);
    syncEnabled = enabled;
    changed();
  }

  @override
  Future<void> sync() async => ++syncCalls;
}

Finder _key(String name) => find.byKey(ValueKey('private-ai-$name'));

Future<void> _open(
  WidgetTester tester,
  _Chat chat, {
  Size size = const Size(375, 812),
  double textScale = 1,
  VoidCallback? onOpenVoiceCall,
  VoidCallback? onOpenWorkbench,
  Future<void> Function(BuildContext)? onOpenDshAssistant,
  PluginDocumentPayload? document,
  VoidCallback? onDismissDocument,
  Future<PrivateAiHostChatConfig> Function()? readHostConfig,
}) async {
  addTearDown(chat.dispose);
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetViewInsets);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xff16776e)),
      ),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: AndroidPrivateAiScreen(
        chat: chat,
        onOpenVoiceCall: onOpenVoiceCall,
        onOpenWorkbench: onOpenWorkbench,
        onOpenDshAssistant: onOpenDshAssistant,
        document: document,
        onDismissDocument: onDismissDocument,
        readHostConfig: readHostConfig,
      ),
    ),
  );
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, String name) async {
  await tester.ensureVisible(_key(name));
  await tester.tap(_key(name));
  await tester.pumpAndSettle();
}

Future<void> _menu(WidgetTester tester, String item) async {
  await _tap(tester, 'menu');
  await _tap(tester, item);
}

Future<void> _enter(WidgetTester tester, String name, String text) async {
  await tester.ensureVisible(_key(name));
  await tester.enterText(_key(name), text);
  await tester.pumpAndSettle();
}

TextField _field(WidgetTester tester, String name) =>
    tester.widget<TextField>(_key(name));

void main() {
  testWidgets('the chat names the current model and persona before any reply', (
    tester,
  ) async {
    final chat = _Chat();
    await _open(tester, chat);
    expect(find.text('私聊我的 AI'), findsOneWidget);
    expect(find.textContaining('琉璃鲸').hitTestable(), findsWidgets);
    expect(find.text('模型：reef/chat-v3').hitTestable(), findsOneWidget);
    expect(find.textContaining('人格：潮汐').hitTestable(), findsOneWidget);
    expect(find.textContaining('本机不运行大模型'), findsWidgets);
    expect(chat.profileReads, 0);
    await _menu(tester, 'persona');
    expect(find.textContaining('版本 7').hitTestable(), findsWidgets);
    expect(find.text('温和地倾听，回答保持简短。'), findsOneWidget);
  });

  testWidgets(
    'voice entry is an explicit action without opening the microphone',
    (tester) async {
      final chat = _Chat();
      var opened = 0;
      await _open(tester, chat, onOpenVoiceCall: () => opened++);

      await tester.tap(_key('voice-call'));

      expect(opened, 1);
      expect(chat.sends, isEmpty);
      expect(chat.profileReads, 0);
    },
  );

  testWidgets(
    'cached host behavior is visible offline without implying local execution',
    (tester) async {
      final chat = _Chat()
        ..online = false
        ..behaviorSnapshot = '社交等级：L3\n规则问候：关闭';
      await _open(tester, chat);
      await _menu(tester, 'persona');
      expect(find.text('宿主活人感设置 · 上次读取'), findsOneWidget);
      expect(find.textContaining('社交等级：L3'), findsOneWidget);
      expect(find.text('本机直连不运行宿主的问候或主动联系。'), findsOneWidget);
      expect(chat.profileReads, 0);
    },
  );

  testWidgets(
    'saved remote model plus local selection keeps header and welcome local',
    (tester) async {
      final chat = _Chat()..localConfigured = true;
      await _open(tester, chat);
      expect(find.textContaining('手机本机模型'), findsWidgets);
      expect(find.textContaining('reef/chat-v3'), findsNothing);

      await _menu(tester, 'welcome');
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('只在手机内置 llama.cpp'),
        ),
        findsOneWidget,
      );
      expect(find.textContaining('本机不运行大模型'), findsNothing);
    },
  );

  testWidgets(
    'missing configuration disables send and profile lookup requires a disclosed action',
    (tester) async {
      final chat = _Chat(configured: false);
      await _open(tester, chat);
      expect(chat.profileReads, 0);
      expect(find.text('模型：未配置'), findsOneWidget);
      expect(find.text('人格：未加载'), findsOneWidget);
      expect(find.textContaining('已就绪'), findsNothing);
      expect(tester.widget<IconButton>(_key('send')).onPressed, isNull);
      expect(find.textContaining('未登记时会建立档案'), findsWidgets);
      expect(find.textContaining('不会开启宿主私聊授权'), findsWidgets);
      await _tap(tester, 'load-profile');
      expect(chat.profileReads, 1);
      expect(find.textContaining('人格：从宿主读取的人格'), findsOneWidget);
      expect(tester.widget<IconButton>(_key('send')).onPressed, isNull);
    },
  );

  testWidgets(
    'the secondary menu welcome explains private scope and key handling',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _tap(tester, 'menu');
      for (final item in ['欢迎与说明', '模型设置', '查看人格', '会话同步']) {
        expect(find.text(item), findsOneWidget);
      }
      await _tap(tester, 'welcome');
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('只与你自己已登记的 AI 对话'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('密钥只在本机加密保存'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('不会开启宿主私聊授权'),
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'models disclose provider egress and use a masked credential field',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final chat = _Chat(configured: false);
      await _open(tester, chat);
      await _menu(tester, 'model-settings');
      final dialog = find.byType(AlertDialog);
      for (final disclosure in ['上下文轮数', '不含群聊或与他人的消息', '宿主离线', '仍需网络']) {
        expect(
          find.descendant(
            of: dialog,
            matching: find.textContaining(disclosure),
          ),
          findsWidgets,
        );
      }
      // 旧的固定五轮口径已从所有可见文案中移除。
      expect(find.textContaining('最近最多 5 轮'), findsNothing);
      await _enter(tester, 'endpoint', _endpoint);
      await _enter(tester, 'model', '实际模型');
      await _enter(tester, 'api-key', _keyDraft);
      expect(_field(tester, 'api-key').obscureText, isTrue);
      final editable = find.descendant(
        of: _key('api-key'),
        matching: find.byType(EditableText),
      );
      final node = tester.semantics.find(editable);
      expect(node.flagsCollection.isObscured, isTrue);
      expect(node.value, isNot(contains(_keyDraft)));
      expect(node.label, isNot(contains(_keyDraft)));
      semantics.dispose();
      expect(chat.settings, isEmpty);
      await _tap(tester, 'configure');
      expect(chat.settings, [
        (endpoint: _endpoint, model: '实际模型', apiKey: _keyDraft),
      ]);
      expect(_key('api-key'), findsNothing);
      expect(find.text('模型：实际模型'), findsOneWidget);
    },
  );

  testWidgets(
    'host provider, model and address are echoed read-only with an http warning',
    (tester) async {
      final chat = _Chat(configured: false);
      await _open(
        tester,
        chat,
        readHostConfig: () async => const PrivateAiHostChatConfig(
          status: PrivateAiHostChatStatus.configured,
          providerName: '宿主供应商 A',
          model: 'host/chat-v1',
          baseUrl: 'http://host.example.test/v1',
          phoneEndpoint: null,
        ),
      );
      await _menu(tester, 'model-settings');
      expect(find.text('宿主模型配置（只读）'), findsOneWidget);
      expect(find.text('宿主 Provider：宿主供应商 A'), findsOneWidget);
      expect(find.text('宿主模型：host/chat-v1'), findsOneWidget);
      expect(
        find.text('宿主 API 地址：http://host.example.test/v1'),
        findsOneWidget,
      );
      expect(find.text('宿主地址为 http，手机直连需 https，请手动填写'), findsOneWidget);
      expect(
        find.widgetWithText(TextField, 'http://host.example.test/v1'),
        findsNothing,
      );
    },
  );

  testWidgets(
    'host configuration read failures are explained instead of hidden',
    (tester) async {
      final chat = _Chat(configured: false);
      await _open(
        tester,
        chat,
        readHostConfig: () async =>
            const PrivateAiHostChatConfig.unavailable('宿主离线，无法读取宿主模型配置。'),
      );
      await _menu(tester, 'model-settings');
      expect(find.text('读取失败：宿主离线，无法读取宿主模型配置。'), findsOneWidget);
    },
  );

  testWidgets(
    'a missing host chat binding is stated when returning host configuration',
    (tester) async {
      final chat = _Chat(configured: false);
      await _open(
        tester,
        chat,
        readHostConfig: () async =>
            const PrivateAiHostChatConfig.notConfigured('宿主尚未为该 AI 绑定聊天模型。'),
      );
      await _menu(tester, 'model-settings');
      expect(find.text('宿主模型配置（只读）'), findsOneWidget);
      expect(find.text('宿主尚未为该 AI 绑定聊天模型。'), findsOneWidget);
    },
  );

  testWidgets(
    'insecure, incomplete or credential-bearing addresses are not submitted',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _menu(tester, 'model-settings');
      await _enter(tester, 'api-key', _keyDraft);
      for (final invalid in [
        'http://model.example.test/v1/chat/completions',
        'https://model.example.test/v1',
        'https://model.example.test/v1/chat/completions?debug=1',
        'https://model.example.test/v1/chat/completions#fragment',
        'https://login@model.example.test/v1/chat/completions',
      ]) {
        await _enter(tester, 'endpoint', invalid);
        await _tap(tester, 'configure');
        expect(_field(tester, 'endpoint').decoration!.errorText, isNotEmpty);
        expect(chat.settings, isEmpty);
      }
    },
  );

  testWidgets(
    'only the controller can reuse the saved key, and rejected changes retain the draft',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _menu(tester, 'model-settings');
      expect(_field(tester, 'endpoint').controller!.text, _endpoint);
      expect(_field(tester, 'model').controller!.text, 'reef/chat-v3');
      expect(_field(tester, 'api-key').controller!.text, isEmpty);
      await _enter(tester, 'model', '模型改名');
      await _tap(tester, 'configure');
      expect(chat.settings.single, (
        endpoint: _endpoint,
        model: '模型改名',
        apiKey: null,
      ));
      expect(_key('api-key'), findsNothing);

      await _menu(tester, 'model-settings');
      await _enter(tester, 'endpoint', _otherEndpoint);
      await _enter(tester, 'model', '另一模型');
      await _tap(tester, 'configure');
      expect(chat.settings.last, (
        endpoint: _otherEndpoint,
        model: '另一模型',
        apiKey: null,
      ));
      expect(_field(tester, 'endpoint').controller!.text, _otherEndpoint);
      expect(_field(tester, 'model').controller!.text, '另一模型');
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('请检查地址并为此地址输入密钥。'),
        ),
        findsOneWidget,
      );

      await _enter(tester, 'api-key', _keyDraft);
      chat.rejectSave = true;
      await _tap(tester, 'configure');
      expect(_field(tester, 'api-key').controller!.text, _keyDraft);
      chat.rejectSave = false;
      await _tap(tester, 'configure');
      expect(chat.settings.last, (
        endpoint: _otherEndpoint,
        model: '另一模型',
        apiKey: _keyDraft,
      ));
      expect(_key('api-key'), findsNothing);
    },
  );

  testWidgets(
    'host offline sends directly, one at a time, and only success clears the draft',
    (tester) async {
      final chat = _Chat()..online = false;
      await _open(tester, chat);
      expect(find.textContaining('宿主离线'), findsWidgets);
      await _enter(tester, 'draft', '  可以听到吗？  ');
      final result = chat.sendResult = Completer<bool>();
      await tester.tap(_key('send'));
      await tester.pump();
      expect(tester.widget<IconButton>(_key('send')).onPressed, isNull);
      await tester.tap(_key('send'));
      expect(chat.sends, ['可以听到吗？']);
      result.complete(false);
      await tester.pumpAndSettle();
      expect(_field(tester, 'draft').controller!.text, '  可以听到吗？  ');
      expect(find.text('待同步记录已满，请先同步。'), findsOneWidget);
      chat.sendResult = null;
      await _tap(tester, 'send');
      expect(chat.sends, ['可以听到吗？', '可以听到吗？']);
      expect(_field(tester, 'draft').controller!.text, isEmpty);
    },
  );

  testWidgets(
    'pending local and server-confirmed exchanges have distinct status',
    (tester) async {
      final chat = _Chat()
        ..exchanges = [
          (user: '服务器已收录', assistant: '第一条回复', seq: 7),
          (user: '仍在本机', assistant: '第二条回复', seq: null),
        ];
      await _open(tester, chat);
      expect(find.text('第一条回复'), findsOneWidget);
      expect(find.text('第二条回复'), findsOneWidget);
      expect(find.text('已同步 #7'), findsOneWidget);
      expect(find.text('待同步（仅本机）'), findsOneWidget);
    },
  );

  testWidgets(
    'a full local-only window stays sendable and discloses rolling retention',
    (tester) async {
      final chat = _Chat()
        ..pendingCount = 0
        ..localIndexes.addAll(List.generate(48, (index) => index))
        ..exchanges = List.generate(
          48,
          (index) =>
              (user: 'local $index', assistant: 'answer $index', seq: null),
        );
      await _open(tester, chat);
      await _enter(tester, 'draft', 'continue offline');

      expect(tester.widget<IconButton>(_key('send')).onPressed, isNotNull);
      expect(find.text('仅本机（不自动上传）'), findsWidgets);
      await _menu(tester, 'sync-settings');
      expect(find.textContaining('较早的仅本机记录会移除'), findsWidgets);
      expect(find.textContaining('不会移除待同步记录'), findsWidgets);
    },
  );

  testWidgets(
    'sync is opt-in and manual upload requires both consent and an online host',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _menu(tester, 'sync-settings');
      expect(tester.widget<SwitchListTile>(_key('sync-switch')).value, isFalse);
      expect(tester.widget<FilledButton>(_key('sync-now')).onPressed, isNull);
      expect(find.textContaining('不上传 API 密钥'), findsWidgets);
      expect(find.textContaining('48 轮'), findsWidgets);
      await _tap(tester, 'sync-switch');
      expect(chat.syncChoices, [true]);
      expect(chat.syncCalls, 0);
      chat.online = false;
      chat.changed();
      await tester.pump();
      expect(tester.widget<FilledButton>(_key('sync-now')).onPressed, isNull);
      chat.online = true;
      chat.busy = true;
      chat.changed();
      await tester.pump();
      expect(
        tester.widget<SwitchListTile>(_key('sync-switch')).onChanged,
        isNull,
      );
      expect(tester.widget<FilledButton>(_key('sync-now')).onPressed, isNull);
      chat.busy = false;
      chat.changed();
      await tester.pump();
      await _tap(tester, 'sync-now');
      expect(chat.syncCalls, 1);
    },
  );

  testWidgets(
    'invalidating the session retires an already open credential dialog',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _menu(tester, 'model-settings');
      await _enter(tester, 'api-key', _keyDraft);
      chat.isCurrent = false;
      chat.changed();
      await tester.pumpAndSettle();
      expect(_key('api-key'), findsNothing);
      expect(_key('configure'), findsNothing);
      expect(find.textContaining('会话已失效'), findsWidgets);
      expect(chat.settings, isEmpty);
      // A transiently restored guard cannot resurrect sensitive drafts.
      chat.isCurrent = true;
      chat.changed();
      await tester.pumpAndSettle();
      expect(_key('api-key'), findsNothing);
      expect(_key('draft'), findsNothing);
    },
  );

  testWidgets(
    'the chat and setup actions fit a narrow viewport above the keyboard',
    (tester) async {
      final chat = _Chat();
      await _open(tester, chat, size: const Size(320, 568), textScale: 1.2);
      await _enter(tester, 'draft', '你好');
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
      expect(_key('send').hitTestable(), findsOneWidget);
      expect(tester.getBottomLeft(_key('send')).dy, lessThanOrEqualTo(268));
      expect(tester.takeException(), isNull);
      await _menu(tester, 'model-settings');
      expect(_key('configure').hitTestable(), findsOneWidget);
      await _enter(tester, 'api-key', _keyDraft);
      await _tap(tester, 'configure');
      expect(chat.settings.single.apiKey, _keyDraft);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the local pending cap blocks new sends and keeps every pending turn',
    (tester) async {
      final chat = _Chat()
        ..exchanges = [
          for (var index = 0; index < 48; index++)
            (user: '待同步问题$index', assistant: '待同步回复$index', seq: null),
        ];
      await _open(tester, chat);
      expect(find.textContaining('本机待同步 48 轮（上限约 48）'), findsOneWidget);
      expect(find.textContaining('本机待同步记录已满'), findsWidgets);
      await _enter(tester, 'draft', '不应发出');
      expect(tester.widget<IconButton>(_key('send')).onPressed, isNull);
      expect(chat.sends, isEmpty);
      expect(chat.exchanges, hasLength(48));
    },
  );

  testWidgets('the route-owned port is not disposed with the screen', (
    tester,
  ) async {
    final chat = _Chat();
    await _open(tester, chat);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: Text('其他页面'))),
    );
    await tester.pump();
    expect(() => chat.changed(), returnsNormally);
  });

  group('composer hint', () {
    const fullReason = '本机待同步记录已满（约 48 轮），请先开启同步并同步';
    const keyReason = '请先设置模型、地址与本机密钥';
    List<PrivateAiExchange> pendingFull() => [
      for (var index = 0; index < 48; index++)
        (user: '待同步问题$index', assistant: '待同步回复$index', seq: null),
    ];
    Finder hint() => _key('composer-hint');
    Finder toggle() => _key('composer-hint-toggle');
    Text hintText(WidgetTester tester) => tester.widget<Text>(hint());

    // A small phone with large text and the keyboard up keeps one hint line.
    Future<void> openTyping(WidgetTester tester, _Chat chat) async {
      await _open(tester, chat, size: const Size(320, 640), textScale: 1.5);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      await tester.pumpAndSettle();
    }

    testWidgets('a long disabled reason expands in place and collapses again', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final chat = _Chat()..exchanges = pendingFull();
      await openTyping(tester, chat);
      expect(hintText(tester).data, fullReason);
      expect(hintText(tester).maxLines, 1);
      final collapsedHeight = tester.getSize(hint()).height;
      expect(toggle(), findsOneWidget);
      expect(
        tester.getSemantics(toggle()),
        isSemantics(
          isButton: true,
          hasTapAction: true,
          hasExpandedState: true,
          isExpanded: false,
        ),
      );
      expect(
        tester.getSize(toggle()).height,
        greaterThanOrEqualTo(kMinInteractiveDimension),
      );
      // The ripple is painted on the composer's own surface, not under it.
      final surface = tester.widget<Material>(
        find.ancestor(of: toggle(), matching: find.byType(Material)).first,
      );
      expect(
        surface.color,
        Theme.of(tester.element(toggle())).colorScheme.surfaceContainerLow,
      );

      await tester.tap(toggle());
      await tester.pumpAndSettle();
      expect(hintText(tester).data, fullReason);
      expect(hintText(tester).maxLines, isNull);
      expect(hintText(tester).overflow, isNull);
      expect(tester.getSize(hint()).height, greaterThan(collapsedHeight));
      expect(
        tester.getSemantics(toggle()),
        isSemantics(hasExpandedState: true, isExpanded: true),
      );
      expect(tester.takeException(), isNull);

      await tester.tap(toggle());
      await tester.pumpAndSettle();
      expect(hintText(tester).maxLines, 1);
      expect(tester.getSize(hint()).height, collapsedHeight);
      expect(
        tester.getSemantics(toggle()),
        isSemantics(hasExpandedState: true, isExpanded: false),
      );
      expect(chat.sends, isEmpty);
      semantics.dispose();
    });

    testWidgets('a hint that fits has no expand affordance', (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      expect(hintText(tester).data, '直连模型服务 · 不在本机运行大模型');
      expect(toggle(), findsNothing);
      chat
        ..keyConfigured = false
        ..changed();
      await tester.pumpAndSettle();
      expect(hintText(tester).data, keyReason);
      expect(hintText(tester).maxLines, 2);
      expect(toggle(), findsNothing);
    });

    testWidgets('a changed reason starts collapsed again', (tester) async {
      final semantics = tester.ensureSemantics();
      final chat = _Chat()..exchanges = pendingFull();
      await openTyping(tester, chat);
      await tester.tap(toggle());
      await tester.pumpAndSettle();
      expect(hintText(tester).maxLines, isNull);

      // A reason that fits drops the affordance rather than keeping the
      // previous reason's expanded state.
      chat
        ..exchanges = []
        ..keyConfigured = false
        ..changed();
      await tester.pumpAndSettle();
      expect(hintText(tester).data, keyReason);
      expect(hintText(tester).maxLines, 1);
      expect(toggle(), findsNothing);

      // The long reason returns cut off, with the affordance collapsed.
      chat
        ..keyConfigured = true
        ..exchanges = pendingFull()
        ..changed();
      await tester.pumpAndSettle();
      expect(hintText(tester).data, fullReason);
      expect(hintText(tester).maxLines, 1);
      expect(
        tester.getSemantics(toggle()),
        isSemantics(hasExpandedState: true, isExpanded: false),
      );
      expect(tester.takeException(), isNull);
      semantics.dispose();
    });
  });

  group('work modes', () {
    testWidgets(
      'DSH preserves the private draft, plugin mode and pending reply without sending',
      (tester) async {
        final chat = _Chat()
          ..activeMode = PrivateAiChatMode.development
          ..modesAvailable = true
          ..pendingUserText = '上一条';
        final gate = Completer<void>();
        var opened = 0;
        await _open(
          tester,
          chat,
          onOpenDshAssistant: (context) {
            opened++;
            return gate.future;
          },
        );
        await tester.enterText(_key('draft'), '还没写完');
        await tester.pump();
        final controller = tester.widget<TextField>(_key('draft')).controller!;
        final previousSend = tester.widget<IconButton>(_key('send')).onPressed!;
        await tester.tap(find.text('助手'));
        await tester.tap(find.text('助手'));
        previousSend();
        await tester.pumpAndSettle();
        expect(opened, 1);
        expect(find.byKey(const Key('chat-dsh-opening')), findsOneWidget);
        expect(tester.widget<IconButton>(_key('send')).onPressed, isNull);
        expect(chat.sends, isEmpty);
        expect(chat.mode, PrivateAiChatMode.development);
        gate.complete();
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('chat-dsh-opening')), findsNothing);
        expect(find.textContaining('下一条生效'), findsNothing);
        expect(find.text('上一条'), findsOneWidget);
        expect(
          tester.widget<TextField>(_key('draft')).controller,
          same(controller),
        );
        expect(controller.text, '还没写完');
        expect(chat.mode, PrivateAiChatMode.development);
        expect(chat.sends, isEmpty);
      },
    );

    testWidgets('missing DSH cannot fall back to a work plugin', (
      tester,
    ) async {
      final chat = _Chat()..modesAvailable = true;
      await _open(tester, chat);
      await tester.enterText(_key('draft'), '还没写完');
      await tester.tap(find.text('助手'));
      await tester.pumpAndSettle();
      expect(find.textContaining('暂无法使用本机 DSH 助手'), findsOneWidget);
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(chat.sends, isEmpty);
      expect(tester.widget<TextField>(_key('draft')).controller!.text, '还没写完');
    });

    testWidgets('expired private session ignores a late DSH failure', (
      tester,
    ) async {
      final chat = _Chat();
      final gate = Completer<void>();
      await _open(tester, chat, onOpenDshAssistant: (_) => gate.future);
      await tester.enterText(_key('draft'), '旧账号草稿');
      await tester.tap(find.text('助手'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('chat-dsh-opening')), findsOneWidget);
      chat.isCurrent = false;
      chat.changed();
      await tester.pumpAndSettle();
      gate.completeError(StateError('old workspace'));
      await tester.pumpAndSettle();
      expect(find.textContaining('会话已失效'), findsOneWidget);
      expect(find.textContaining('暂无法使用本机 DSH 助手'), findsNothing);
      expect(find.text('旧账号草稿'), findsNothing);
      expect(chat.sends, isEmpty);
    });

    testWidgets('only the explicit plugin selector changes the next turn', (
      tester,
    ) async {
      final chat = _Chat()
        ..modesAvailable = true
        ..pendingUserText = '上一条';
      await _open(tester, chat);
      await tester.enterText(_key('draft'), '还没写完');
      await _tap(tester, 'mode-selector');
      await _tap(tester, 'mode-work');
      await tester.pumpAndSettle();
      expect(chat.mode, PrivateAiChatMode.work);
      expect(find.textContaining('下一条生效'), findsOneWidget);
      expect(find.text('上一条'), findsOneWidget);
      expect(tester.widget<TextField>(_key('draft')).controller!.text, '还没写完');
      chat.pendingUserText = null;
      chat.changed();
      await tester.pumpAndSettle();
      expect(find.textContaining('下一条生效'), findsNothing);
      await _tap(tester, 'mode-selector');
      await _tap(tester, 'mode-chat');
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(chat.sends, isEmpty);
    });

    testWidgets('capsule switches the session mode and opens the workbench', (
      tester,
    ) async {
      final chat = _Chat()..modesAvailable = true;
      var opened = 0;
      await _open(tester, chat, onOpenWorkbench: () => opened++);
      expect(find.byKey(const Key('private-ai-mode-selector')), findsOneWidget);
      expect(find.text('对话模式'), findsOneWidget);

      await tester.tap(find.byKey(const Key('private-ai-mode-selector')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('private-ai-mode-work')));
      await tester.tap(find.byKey(const Key('private-ai-mode-work')));
      await tester.pumpAndSettle();
      expect(chat.mode, PrivateAiChatMode.work);
      expect(find.text('工作模式'), findsOneWidget);

      await tester.tap(find.byKey(const Key('private-ai-workbench')));
      await tester.pumpAndSettle();
      expect(opened, 1);
      expect(chat.sends, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('missing plugin keeps chat mode and explains the refusal', (
      tester,
    ) async {
      final chat = _Chat();
      await _open(tester, chat);
      await tester.tap(find.byKey(const Key('private-ai-mode-selector')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(
        find.byKey(const Key('private-ai-mode-development')),
      );
      await tester.tap(find.byKey(const Key('private-ai-mode-development')));
      await tester.pumpAndSettle();
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(find.textContaining('安装并启用'), findsOneWidget);
      expect(find.text('对话模式'), findsOneWidget);
    });

    testWidgets('local document preview stays labelled and can be dismissed', (
      tester,
    ) async {
      final chat = _Chat();
      var dismissed = 0;
      final document = PluginDocumentPayload(
        name: '项目汇报.docx',
        mime: 'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        bytes: Uint8List.fromList(const [80, 75, 3, 4]),
        previewTitle: '项目汇报',
        previewLines: const ['目标：安卓本地文档', '进展：生成与预览'],
      );
      await _open(
        tester,
        chat,
        document: document,
        onDismissDocument: () => dismissed++,
      );
      expect(
        find.byKey(const Key('private-ai-document-preview')),
        findsOneWidget,
      );
      expect(find.text('项目汇报.docx'), findsOneWidget);
      expect(find.textContaining('未写入聊天记录'), findsOneWidget);
      expect(find.text('目标：安卓本地文档'), findsOneWidget);
      expect(find.text('进展：生成与预览'), findsOneWidget);

      await tester.tap(find.byKey(const Key('private-ai-document-dismiss')));
      await tester.pumpAndSettle();
      expect(dismissed, 1);
      expect(chat.sends, isEmpty);
      expect(tester.takeException(), isNull);
    });
  });

  group('上下文轮数设置', () {
    testWidgets('可保存 0/正整数并拒绝非法输入', (tester) async {
      final chat = _Chat();
      await _open(tester, chat);
      await _menu(tester, 'context-turns');
      final dialog = find.byType(AlertDialog);
      expect(
        find.descendant(of: dialog, matching: find.textContaining('0 表示不限制')),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: dialog,
          matching: find.textContaining('协议硬上限 64 轮'),
        ),
        findsOneWidget,
      );
      // 默认 0（不限制）。
      expect(_field(tester, 'context-turns-field').controller!.text, '0');

      await _enter(tester, 'context-turns-field', '2');
      await _tap(tester, 'context-turns-save');
      expect(chat.contextTurnsChoices, [2]);
      expect(chat.contextTurns, 2);

      // 重新打开显示已保存值。
      await _menu(tester, 'context-turns');
      expect(_field(tester, 'context-turns-field').controller!.text, '2');

      // 非法输入不保存。
      await _enter(tester, 'context-turns-field', 'abc');
      await _tap(tester, 'context-turns-save');
      expect(chat.contextTurnsChoices, [2]);
      expect(
        _field(tester, 'context-turns-field').decoration!.errorText,
        isNotEmpty,
      );
      await _enter(tester, 'context-turns-field', '-1');
      await _tap(tester, 'context-turns-save');
      expect(chat.contextTurnsChoices, [2]);

      // 0 合法。
      await _enter(tester, 'context-turns-field', '0');
      await _tap(tester, 'context-turns-save');
      expect(chat.contextTurnsChoices, [2, 0]);
      expect(chat.contextTurns, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('保存失败显示提示且不声称已保存', (tester) async {
      final chat = _Chat()..rejectContextTurns = true;
      await _open(tester, chat);
      await _menu(tester, 'context-turns');
      await _enter(tester, 'context-turns-field', '5');
      await _tap(tester, 'context-turns-save');
      expect(chat.contextTurnsChoices, [5]);
      expect(chat.contextTurns, 0);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.textContaining('无法保存上下文轮数设置'),
        ),
        findsWidgets,
      );
    });

    testWidgets('协议截断提示如实显示在对话页', (tester) async {
      final chat = _Chat()
        ..lastContextNotice = '上下文超出模型协议上限：本次发送最近 21 轮（本机保存 24 轮，设定 不限制）。';
      await _open(tester, chat);
      expect(
        find.byKey(const Key('private-ai-context-notice')),
        findsOneWidget,
      );
      expect(find.textContaining('上下文超出模型协议上限'), findsOneWidget);
    });

    testWidgets('欢迎说明展示当前上下文轮数设定', (tester) async {
      final chat = _Chat()..contextTurnsValue = 3;
      await _open(tester, chat);
      await _menu(tester, 'welcome');
      expect(find.textContaining('当前上下文轮数：最近 3 轮'), findsOneWidget);
    });
  });
}
