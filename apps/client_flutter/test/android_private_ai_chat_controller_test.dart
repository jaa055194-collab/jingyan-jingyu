import 'dart:async';
import 'dart:convert';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/app/android_private_ai_chat_controller.dart';
import 'package:client_flutter/features/plugins/work_mode_skills.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_test_support.dart';

class _Fixture {
  final events = ChangeNotifier();
  bool current = true;
  bool online = true;
  bool loseReceipt = false;
  Map<String, Object?>? stored;
  final sent = <(String, String, String)>[];
  final histories = <List<({String user, String assistant})>>[];
  final server = <PrivateAiSyncExchange>[];
  final pushes = <(String, String, String)>[];
  Completer<String>? reply;
  int cancels = 0;
  String? Function(PrivateAiChatMode mode)? modePrompt;

  AndroidPrivateAiChatController open() => AndroidPrivateAiChatController(
    aiName: 'Nora',
    session: events,
    isSessionCurrent: () => current,
    isHostOnline: () => online,
    modePrompt: modePrompt,
    read: () async => stored,
    write: (value) async => stored = value,
    loadProfile: () async => (
      profileId: 'nora-profile',
      personaName: 'Nora (P0)',
      personaText: 'P1: be warm',
      personaVersion: 7,
      model: 'demo-chat',
      endpoint: 'https://provider.example/v1/chat/completions',
    ),
    loadBehavior: (profile) async => '社交等级：L3\n规则问候：关闭',
    parseEndpoint: Uri.parse,
    generate: (endpoint, model, key, persona, text, history) async {
      expect(key, 'fixture-provider-secret');
      sent.add((endpoint, model, persona));
      histories.add(history);
      return await reply?.future ?? 'hello back';
    },
    closeModel: () => cancels++,
    list: (_, after) async => (
      items: server.where((exchange) => exchange.seq > after).toList(),
      hasMore: false,
    ),
    push: (_, id, user, assistant) async {
      pushes.add((id, user, assistant));
      final prior = server.where((row) => row.exchangeId == id).firstOrNull;
      final seq = prior?.seq ?? server.length + 1;
      if (prior == null) {
        server.add((
          seq: seq,
          exchangeId: id,
          user: user,
          assistant: assistant,
        ));
      }
      if (loseReceipt) throw TimeoutException('fixture');
      return seq;
    },
  );

  Future<AndroidPrivateAiChatController> setup() async {
    final chat = open();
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

BuiltPluginPackage _workModesPackage() => buildPluginPackage(
  manifest: <String, Object?>{
    'id': workModesBundleId,
    'name': '工作模式技能',
    'version': '1.0.0',
    'apiVersion': 1,
    'type': 'bundle',
    'description': '测试用工作/开发模式插件包',
    'plugins': <Object?>[
      <String, Object?>{
        'id': '$workModesBundleId.main',
        'runtime': 'webview',
        'entry': 'index.html',
        'slots': const <String>['settings.section'],
        'permissions': const <String>['storage'],
      },
    ],
  },
  files: <String, List<int>>{
    'index.html': utf8.encode('<html><body>demo</body></html>'),
  },
);

Future<PluginTestRig> _workModesRig({
  String? workPrompt = '办公技能：先澄清交付物',
  String? developmentPrompt = '开发技能：先读后改',
}) async {
  final rig = PluginTestRig(memory: true);
  await rig.initialize();
  await rig.install(_workModesPackage());
  final config = <String, Object?>{
    'workPrompt': ?workPrompt,
    'developmentPrompt': ?developmentPrompt,
  };
  if (config.isNotEmpty) {
    final outcome = await rig.controller.setConfig(workModesBundleId, config);
    if (!outcome.ok) throw StateError('测试插件配置失败：${outcome.issue}');
  }
  return rig;
}

void main() {
  test(
    'after restart with host down, uses saved specific model and persona',
    () async {
      final fixture = _Fixture();
      final setup = await fixture.setup();
      setup.dispose();
      fixture.online = false;
      final reopened = fixture.open();
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.personaName, 'Nora (P0)');
      expect(reopened.personaVersion, 7);
      expect(reopened.behaviorSnapshot, '社交等级：L3\n规则问候：关闭');
      expect(await reopened.send('hello'), isTrue);
      expect(fixture.sent, [
        (
          'https://provider.example/v1/chat/completions',
          'demo-chat',
          'P1: be warm',
        ),
      ]);
      expect(reopened.exchanges.single.assistant, 'hello back');
      expect(reopened.exchanges.single.seq, isNull);
      expect(fixture.pushes, isEmpty);
    },
  );

  test(
    'offline-only chat keeps accepting turns at the bounded retention limit',
    () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      fixture.online = false;

      for (var turn = 1; turn <= 49; turn++) {
        expect(await chat.send('offline turn $turn'), isTrue);
      }

      expect(chat.exchanges, hasLength(48));
      expect(chat.exchanges.first.user, 'offline turn 2');
      expect(chat.exchanges.last.user, 'offline turn 49');
      expect(chat.notice, contains('最近 48 轮'));
      expect(fixture.pushes, isEmpty);
    },
  );

  test(
    'turning sync off never evicts exchanges that still await the host',
    () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      await chat.setSyncEnabled(true);
      fixture.online = false;
      expect(await chat.send('must reach the host later'), isTrue);
      await chat.setSyncEnabled(false);

      for (var turn = 1; turn <= 48; turn++) {
        expect(await chat.send('local turn $turn'), isTrue);
      }

      final pending = chat.exchanges.singleWhere(
        (row) => row.user == 'must reach the host later',
      );
      expect(pending.seq, isNull);
      await chat.setSyncEnabled(true);
      fixture.online = true;
      await chat.sync();
      expect(
        fixture.server
            .singleWhere((row) => row.user == 'must reach the host later')
            .seq,
        1,
      );
    },
  );

  test('ambiguous sync retains the same exchange ID and never shares key or profile contents', () async {
    final fixture = _Fixture();
    final chat = await fixture.setup();
    addTearDown(chat.dispose);
    await chat.send('hello');
    expect(fixture.pushes, isEmpty);
    fixture.loseReceipt = true;
    await chat.setSyncEnabled(true);
    await chat.sync();
    expect(chat.exchanges.single.seq, isNull);
    expect(fixture.pushes, isNotEmpty);
    final first = fixture.pushes.first;
    expect(first.$2, 'hello');
    expect(first.$3, 'hello back');
    fixture.loseReceipt = false;
    await chat.sync();
    expect(fixture.pushes.last, first);
    expect(fixture.server.length, 1);
    expect(chat.exchanges.single.seq, 1);
    expect(chat.exchanges.length, 1);
  });

  test(
    'changing provider URL cannot reuse the previous provider key',
    () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(
        await chat.configure(
          endpoint: 'https://other.example/v1/chat/completions',
          model: 'other',
        ),
        isFalse,
      );
      expect(chat.model, 'demo-chat');
      expect(chat.endpoint, 'https://provider.example/v1/chat/completions');
    },
  );

  test('lock or account change discards a late provider result', () async {
    final fixture = _Fixture()..reply = Completer();
    final chat = await fixture.setup();
    addTearDown(chat.dispose);
    final response = chat.send('secret text');
    fixture.current = false;
    fixture.events.notifyListeners();
    fixture.reply!.complete('late reply');
    expect(await response, isFalse);
    expect(chat.exchanges, isEmpty);
    expect(fixture.cancels, greaterThan(0));
    expect(fixture.stored.toString(), isNot(contains('late reply')));
  });

  test(
    'an opted-in second device can retrieve history without obtaining a key',
    () async {
      final fixture = _Fixture();
      fixture.server.add((
        seq: 1,
        exchangeId: 'existing',
        user: 'hello',
        assistant: 'reply',
      ));
      final chat = fixture.open();
      addTearDown(chat.dispose);
      await chat.initialize();
      await chat.loadHostProfile();
      expect(chat.keyConfigured, isFalse);
      await chat.setSyncEnabled(true);
      await chat.sync();
      expect(chat.exchanges.single.assistant, 'reply');
      expect(chat.keyConfigured, isFalse);
      expect(fixture.pushes, isEmpty);
    },
  );

  group('会话级 chat/work/development 模式', () {
    test('默认对话模式人格字节不变，模式不写入本机记录', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(await chat.send('hello'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm');
      expect(fixture.stored, isNot(contains('mode')));
    });

    test('工作模式在人格之后追加 workPrompt，且不改写人格记录', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(chat.mode, PrivateAiChatMode.work);
      expect(await chat.send('帮我做周报'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm\n办公技能：先澄清交付物');
      // 人格本身与持久化记录都保持原样，附加提示只存在于发送快照。
      expect(chat.personaText, 'P1: be warm');
      expect(fixture.stored?['personaText'], 'P1: be warm');
      expect(fixture.stored, isNot(contains('mode')));
    });

    test('开发模式追加 developmentPrompt 而不是 workPrompt', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.development), isTrue);
      expect(chat.mode, PrivateAiChatMode.development);
      expect(await chat.send('修一个 bug'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm\n开发技能：先读后改');
    });

    test('切回对话模式后追加提示被移除', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(await chat.send('带技能'), isTrue);
      expect(fixture.sent.last.$3, 'P1: be warm\n办公技能：先澄清交付物');
      expect(chat.setMode(PrivateAiChatMode.chat), isTrue);
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(await chat.send('不带技能'), isTrue);
      expect(fixture.sent.last.$3, 'P1: be warm');
    });

    test('没有插件时无法进入工作/开发模式，请求不附加提示', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isFalse);
      expect(chat.notice, contains('工作模式'));
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(chat.setMode(PrivateAiChatMode.development), isFalse);
      expect(chat.notice, contains('开发模式'));
      expect(chat.mode, PrivateAiChatMode.chat);
      // 对话模式永远可选。
      expect(chat.setMode(PrivateAiChatMode.chat), isTrue);
      expect(await chat.send('hello'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm');
    });

    test('目标模式不可用时 setMode 失败并保持原模式', () async {
      final rig = await _workModesRig(developmentPrompt: null);
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(chat.setMode(PrivateAiChatMode.development), isFalse);
      expect(chat.notice, contains('开发模式'));
      // 失败不清除已生效的工作模式。
      expect(chat.mode, PrivateAiChatMode.work);
      expect(await chat.send('继续用工作模式'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm\n办公技能：先澄清交付物');
    });

    test('插件停用后模式投影回 chat，发送被拒绝且不泄露提示', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(await chat.send('带技能'), isTrue);
      expect(fixture.sent.last.$3, 'P1: be warm\n办公技能：先澄清交付物');
      final disabled = await rig.controller.setEnabled(
        workModesBundleId,
        false,
      );
      expect(disabled.ok, isTrue);
      // getter 动态投影回 chat；原始选择仍是工作模式，发送必须被拒绝而不是静默按 chat 发出。
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(await chat.send('停用之后'), isFalse);
      expect(fixture.sent, hasLength(1));
      expect(chat.notice, isNotNull);
      expect(chat.notice, contains('工作模式'));
      // 拒绝后已恢复对话模式；重新启用不会复活旧模式。
      expect(chat.mode, PrivateAiChatMode.chat);
      final enabled = await rig.controller.setEnabled(workModesBundleId, true);
      expect(enabled.ok, isTrue);
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(await chat.send('重新发送'), isTrue);
      expect(fixture.sent.last.$3, 'P1: be warm');
    });

    test('提示配置失效时发送被拒绝且不泄露提示', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(chat.mode, PrivateAiChatMode.work);
      final cleared = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '',
        'developmentPrompt': '',
      });
      expect(cleared.ok, isTrue);
      expect(chat.mode, PrivateAiChatMode.chat);
      expect(await chat.send('配置失效之后'), isFalse);
      expect(fixture.sent, isEmpty);
      expect(chat.notice, isNotNull);
      expect(chat.notice, contains('工作模式'));
      // 已恢复对话模式，重试发送不带提示。
      expect(await chat.send('再次发送'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm');
    });

    test('会话失效后模式回到 chat', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(chat.mode, PrivateAiChatMode.work);
      fixture.current = false;
      fixture.events.notifyListeners();
      expect(chat.mode, PrivateAiChatMode.chat);
    });

    test('模式不持久化：重开控制器回到 chat', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      final chat = await fixture.setup();
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      expect(await chat.send('带技能'), isTrue);
      expect(fixture.sent.single.$3, 'P1: be warm\n办公技能：先澄清交付物');
      chat.dispose();
      final reopened = fixture.open();
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.mode, PrivateAiChatMode.chat);
      expect(reopened.personaText, 'P1: be warm');
      expect(fixture.stored, isNot(contains('mode')));
    });

    test('生成中的请求固定使用发送时的模式快照，切换不改写它', () async {
      final rig = await _workModesRig();
      addTearDown(rig.dispose);
      final fixture = _Fixture()
        ..modePrompt = (mode) => workModePromptFor(rig.controller, mode);
      fixture.reply = Completer<String>();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(chat.setMode(PrivateAiChatMode.work), isTrue);
      final inFlight = chat.send('slow turn');
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (fixture.sent.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(fixture.sent, hasLength(1));
      expect(fixture.sent.single.$3, 'P1: be warm\n办公技能：先澄清交付物');
      expect(chat.setMode(PrivateAiChatMode.chat), isTrue);
      fixture.reply!.complete('late answer');
      expect(await inFlight, isTrue);
      expect(fixture.sent, hasLength(1));
      expect(chat.exchanges.single.assistant, 'late answer');
    });
  });

  group('上下文轮数（用户自选，0=不限制）', () {
    test('默认不限制：超过 5 轮的历史全部进入远程请求', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      for (var turn = 1; turn <= 7; turn++) {
        expect(await chat.send('turn $turn'), isTrue);
      }
      expect(await chat.send('turn 8'), isTrue);
      final history = fixture.histories.last;
      expect(history, hasLength(7));
      expect(history.first.user, 'turn 1');
      expect(history.last.user, 'turn 7');
    });

    test('设为 2 只发送最近 2 轮', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      for (var turn = 1; turn <= 7; turn++) {
        expect(await chat.send('turn $turn'), isTrue);
      }
      expect(await chat.setContextTurns(2), isTrue);
      expect(chat.contextTurns, 2);
      expect(await chat.send('turn 8'), isTrue);
      final history = fixture.histories.last;
      expect(history, hasLength(2));
      expect(history.first.user, 'turn 6');
      expect(history.last.user, 'turn 7');
    });

    test('设为 0 发送完整可用历史（覆盖先前的 2）', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      for (var turn = 1; turn <= 7; turn++) {
        expect(await chat.send('turn $turn'), isTrue);
      }
      expect(await chat.setContextTurns(2), isTrue);
      expect(await chat.send('turn 8'), isTrue);
      expect(fixture.histories.last, hasLength(2));
      expect(await chat.setContextTurns(0), isTrue);
      expect(chat.contextTurns, 0);
      expect(await chat.send('turn 9'), isTrue);
      final history = fixture.histories.last;
      expect(history, hasLength(8));
      expect(history.first.user, 'turn 1');
      expect(history.last.user, 'turn 8');
      // 未发生协议收敛，不显示截断提示。
      expect(chat.lastContextNotice, isNull);
    });

    test('设定持久化到本机记录，重开后仍按所选发送', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      for (var turn = 1; turn <= 7; turn++) {
        expect(await chat.send('turn $turn'), isTrue);
      }
      expect(await chat.setContextTurns(2), isTrue);
      expect(fixture.stored?['contextTurns'], 2);
      chat.dispose();
      final reopened = fixture.open();
      addTearDown(reopened.dispose);
      await reopened.initialize();
      expect(reopened.contextTurns, 2);
      expect(await reopened.send('after reopen'), isTrue);
      final history = fixture.histories.last;
      expect(history, hasLength(2));
      expect(history.first.user, 'turn 6');
      expect(history.last.user, 'turn 7');
    });

    test('旧快照没有上下文轮数字段时默认不限制', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      for (var turn = 1; turn <= 7; turn++) {
        expect(await chat.send('turn $turn'), isTrue);
      }
      chat.dispose();
      fixture.stored!.remove('contextTurns');
      final legacy = fixture.open();
      addTearDown(legacy.dispose);
      await legacy.initialize();
      expect(legacy.contextTurns, 0);
      expect(await legacy.send('legacy send'), isTrue);
      expect(fixture.histories.last, hasLength(7));
    });

    test('非法设定被拒绝且不改变已保存值', () async {
      final fixture = _Fixture();
      final chat = await fixture.setup();
      addTearDown(chat.dispose);
      expect(await chat.setContextTurns(3), isTrue);
      expect(await chat.setContextTurns(-1), isFalse);
      expect(chat.notice, contains('上下文轮数'));
      expect(chat.contextTurns, 3);
      expect(await chat.setContextTurns(1000000), isFalse);
      expect(chat.contextTurns, 3);
    });

    test('内容单位超出协议预算时按最新优先截断并如实提示', () async {
      final fixture = _Fixture();
      fixture.stored = _seededRecord(24);
      final chat = fixture.open();
      addTearDown(chat.dispose);
      await chat.initialize();
      expect(chat.contextTurns, 0);
      expect(await chat.send('继续'), isTrue);
      final history = fixture.histories.last;
      // 24 轮长文本 > 256KiB 内容单位预算，只能携带最近 21 轮。
      expect(history, hasLength(21));
      expect(history.first.user, endsWith('第4轮'));
      expect(history.last.user, endsWith('第24轮'));
      expect(chat.lastContextNotice, isNotNull);
      expect(chat.lastContextNotice, contains('协议上限'));
      expect(chat.lastContextNotice, contains('21'));
    });

    test('64 轮协议硬上限：窗口最多 64 轮且保留最新', () {
      final available = [
        for (var turn = 1; turn <= 80; turn++)
          (user: 'u$turn', assistant: 'a$turn'),
      ];
      final unlimited = AndroidPrivateAiChatController.contextWindowFor(
        available: available,
        requested: 0,
        persona: 'p',
        text: 't',
      );
      expect(unlimited.turns, hasLength(64));
      expect(unlimited.turns.first.user, 'u17');
      expect(unlimited.turns.last.user, 'u80');
      expect(unlimited.trimmed, isTrue);
      final over = AndroidPrivateAiChatController.contextWindowFor(
        available: available,
        requested: 100,
        persona: 'p',
        text: 't',
      );
      expect(over.turns, hasLength(64));
      expect(over.trimmed, isTrue);
      final five = AndroidPrivateAiChatController.contextWindowFor(
        available: available,
        requested: 5,
        persona: 'p',
        text: 't',
      );
      expect(five.turns, hasLength(5));
      expect(five.turns.first.user, 'u76');
      expect(five.turns.last.user, 'u80');
      expect(five.trimmed, isFalse);
      final few = AndroidPrivateAiChatController.contextWindowFor(
        available: available.take(3).toList(),
        requested: 0,
        persona: 'p',
        text: 't',
      );
      expect(few.turns, hasLength(3));
      expect(few.trimmed, isFalse);
    });
  });
}

/// 构造一份带 [count] 轮已同步长文本历史的本机快照，用于触发协议内容预算收敛。
Map<String, Object?> _seededRecord(int count) => {
  'version': 1,
  'profileId': 'nora-profile',
  'personaName': 'Nora (P0)',
  'personaText': 'P1: be warm',
  'personaVersion': 7,
  'model': 'demo-chat',
  'endpoint': 'https://provider.example/v1/chat/completions',
  'key': 'fixture-provider-secret',
  'after': count,
  'syncEnabled': false,
  'exchanges': [
    for (var index = 1; index <= count; index++)
      {
        'id': 'row-$index',
        'user': '${'问' * 3990}第$index轮',
        'assistant': '答' * 8000,
        'seq': index,
      },
  ],
};
