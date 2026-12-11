import 'dart:async';

import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:client_flutter/net/android_private_model_api.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

class _Fixture {
  final events = ChangeNotifier();
  bool current = true;
  Map<String, Object?>? stored;
  int plainCalls = 0;
  int agentCalls = 0;
  int agentStreamCalls = 0;
  int toolCalls = 0;
  bool agentEnabled = false;
  List<AgentToolSpec> tools = const <AgentToolSpec>[
    AgentToolSpec(name: 'mcp__local__weather'),
  ];
  AgentToolInvoker? invoker = (name, arguments) async => <String, Object?>{
    'ok': true,
  };
  String agentFailure = '';
  Completer<String>? agentGate;

  AndroidPrivateAiChatController open({bool stream = false}) =>
      AndroidPrivateAiChatController(
        aiName: 'Nora',
        session: events,
        isSessionCurrent: () => current,
        isHostOnline: () => true,
        read: () async => stored,
        write: (value) async => stored = value,
        loadProfile: () async => (
          profileId: 'nora-profile',
          personaName: 'Nora',
          personaText: 'P1: warm',
          personaVersion: 1,
          model: 'demo-chat',
          endpoint: 'https://provider.example/v1/chat/completions',
        ),
        parseEndpoint: Uri.parse,
        generate: (endpoint, model, key, persona, text, history) async {
          plainCalls++;
          return 'plain answer';
        },
        generateStream: (endpoint, model, key, persona, text, history) async* {
          plainCalls++;
          yield 'plain answer';
        },
        agentEnabled: () => agentEnabled,
        agentTools: () => tools,
        generateAgent:
            (
              endpoint,
              model,
              key,
              persona,
              text,
              history,
              agentTools,
              callTool,
            ) async {
              agentCalls++;
              expect(agentTools, hasLength(1));
              expect(agentTools.single.name, 'mcp__local__weather');
              await agentGate?.future;
              if (agentFailure.isNotEmpty) throw StateError(agentFailure);
              final value = await callTool('mcp__local__weather', const {
                'city': '上海',
              });
              return 'agent answer $value';
            },
        generateAgentStream:
            (
              endpoint,
              model,
              key,
              persona,
              text,
              history,
              agentTools,
              callTool,
            ) async* {
              agentStreamCalls++;
              await agentGate?.future;
              if (agentFailure.isNotEmpty) throw StateError(agentFailure);
              yield 'agent stream answer';
            },
        callAgentTool: (name, arguments) async {
          toolCalls++;
          return invoker!(name, arguments);
        },
        closeModel: () {},
        list: (_, after) async =>
            (items: const <PrivateAiSyncExchange>[], hasMore: false),
        push: (_, id, user, assistant) async => 1,
      );

  Future<AndroidPrivateAiChatController> setup({bool stream = false}) async {
    final chat = open(stream: stream);
    await chat.initialize();
    expect(await chat.loadHostProfile(), isTrue);
    expect(
      await chat.configure(
        endpoint: chat.endpoint!,
        model: chat.model!,
        apiKey: 'fixture-provider-secret',
      ),
      isTrue,
    );
    return chat;
  }
}

void main() {
  test('Agent 关闭时完全走现有纯文本路径', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    addTearDown(chat.dispose);

    expect(await chat.send('你好'), isTrue);
    expect(fixture.plainCalls, 1);
    expect(fixture.agentCalls, 0);
    expect(chat.exchanges.single.assistant, 'plain answer');
  });

  test('Agent 开启且已激活工具时实际调用工具并把答案写回记录', () async {
    final fixture = _Fixture()..agentEnabled = true;
    final chat = await fixture.setup();
    addTearDown(chat.dispose);

    expect(await chat.send('上海天气？'), isTrue);
    expect(fixture.agentCalls, 1);
    expect(fixture.plainCalls, 0);
    expect(chat.exchanges.single.assistant, 'agent answer {ok: true}');
  });

  test('Agent 开启但没有已激活工具时不发送 tools', () async {
    final fixture = _Fixture()
      ..agentEnabled = true
      ..tools = const <AgentToolSpec>[];
    final chat = await fixture.setup();
    addTearDown(chat.dispose);

    expect(await chat.send('上海天气？'), isTrue);
    expect(fixture.agentCalls, 0);
    expect(fixture.plainCalls, 1);
  });

  test('工具桥异常后降级为普通聊天且用户仍得到答案', () async {
    final fixture = _Fixture()
      ..agentEnabled = true
      ..agentFailure = 'tool exploded';
    final chat = await fixture.setup();
    addTearDown(chat.dispose);

    expect(await chat.send('上海天气？'), isTrue);
    expect(fixture.agentCalls, 1);
    expect(fixture.plainCalls, 1);
    expect(chat.exchanges.single.assistant, 'plain answer');
    expect(chat.notice, isNull);
  });

  test('流式私聊走 Agent 流式循环且只保存最终答案', () async {
    final fixture = _Fixture()..agentEnabled = true;
    final chat = await fixture.setup(stream: true);
    addTearDown(chat.dispose);
    await chat.setStreamEnabled(true);

    expect(await chat.send('上海天气？'), isTrue);
    expect(fixture.agentStreamCalls, 1);
    expect(fixture.agentCalls, 0);
    expect(fixture.plainCalls, 0);
    expect(chat.exchanges.single.assistant, 'agent stream answer');
  });

  test('流式 Agent 失败后回退纯文本流式路径', () async {
    final fixture = _Fixture()
      ..agentEnabled = true
      ..agentFailure = 'stream exploded';
    final chat = await fixture.setup(stream: true);
    addTearDown(chat.dispose);
    await chat.setStreamEnabled(true);

    expect(await chat.send('上海天气？'), isTrue);
    expect(fixture.agentStreamCalls, 1);
    expect(fixture.plainCalls, 1);
    expect(chat.exchanges.single.assistant, 'plain answer');
  });

  test('会话失效时迟到的 Agent 结果不落盘', () async {
    final fixture = _Fixture()
      ..agentEnabled = true
      ..agentGate = Completer<String>();
    final chat = await fixture.setup();
    addTearDown(chat.dispose);

    final pending = chat.send('上海天气？');
    await pumpEventQueue();
    fixture.current = false;
    fixture.agentGate!.complete('late');
    expect(await pending, isFalse);
    expect(chat.exchanges, isEmpty);
  });
}
