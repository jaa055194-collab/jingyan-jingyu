import 'package:client_flutter/app/app_theme.dart';
import 'package:client_flutter/features/agent/agent_api_client.dart';
import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_switch_center_screen.dart';
import 'package:client_flutter/features/plugins/plugin_controller.dart';
import 'package:client_flutter/features/settings/settings_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_plugin_runtime/jingyu_plugin_runtime.dart';
import 'package:material_ui/material_ui.dart';

import 'plugin_test_support.dart';
import 'ui_test.dart' show TestShellModel;

final class _FakePolicyApi implements AgentPolicyApi {
  _FakePolicyApi(this.snapshot);

  AgentPolicySnapshot snapshot;
  final saved = <AgentPolicy>[];

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async => snapshot;

  @override
  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy) async {
    saved.add(policy);
    snapshot = AgentPolicySnapshot(
      aiId: aiId,
      revision: snapshot.revision + 1,
      policy: policy,
    );
    return snapshot;
  }
}

Future<void> _pumpCenter(
  WidgetTester tester,
  AgentPolicyApi api, {
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: buildAppTheme(Brightness.light),
      home: AgentSwitchCenterScreen(
        api: api,
        profiles: const [AgentAiOption(id: 'ai-1', label: '小鲸')],
      ),
    ),
  );
  await tester.pump();
  await tester.pump();
}

Future<void> _reveal(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    240,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pump();
}

void main() {
  testWidgets('L0 default off renders only the safe master gate', (
    tester,
  ) async {
    final api = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 0,
        policy: AgentPolicy.initial(),
      ),
    );
    await _pumpCenter(tester, api);

    final master = find.byKey(const Key('agent-master-switch'));
    expect(master, findsOneWidget);
    expect(tester.widget<SwitchListTile>(master).value, isFalse);
    for (final label in ['场景', '能力', '工具授权', '预算', '审计详细度']) {
      expect(find.text(label), findsNothing, reason: label);
    }
    expect(find.text('并行子代理（永久关闭）'), findsNothing);
  });

  testWidgets(
    'L0 on reveals constrained scenario, capability and budget controls',
    (tester) async {
      final api = _FakePolicyApi(
        AgentPolicySnapshot(
          aiId: 'ai-1',
          revision: 2,
          policy: AgentPolicy.initial().copyWith(
            masterEnabled: true,
            privateChatEnabled: true,
          ),
        ),
      );
      await _pumpCenter(tester, api);

      for (final key in [
        'agent-private-chat',
        'agent-group-chat',
        'agent-capability-planning',
        'agent-parallel-subagents',
        'agent-grant-bash',
        'agent-budget-maxSteps',
        'agent-audit-detail',
      ]) {
        final finder = find.byKey(Key(key));
        await _reveal(tester, finder);
        expect(finder, findsOneWidget, reason: key);
        if (key == 'agent-private-chat') {
          expect(tester.widget<SwitchListTile>(finder).value, isTrue);
        } else if (key == 'agent-group-chat' ||
            key == 'agent-parallel-subagents') {
          expect(tester.widget<SwitchListTile>(finder).onChanged, isNull);
        } else if (key == 'agent-grant-bash') {
          expect(
            tester
                .widget<DropdownButtonFormField<AgentGrant>>(finder)
                .initialValue,
            AgentGrant.ask,
          );
        }
      }
    },
  );

  testWidgets('write and external grants cannot be session or always allow', (
    tester,
  ) async {
    final api = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 0,
        policy: AgentPolicy.initial().copyWith(masterEnabled: true),
      ),
    );
    await _pumpCenter(tester, api);

    for (final tool in ['write', 'web_fetch', 'bash']) {
      final dropdown = find.byKey(Key('agent-grant-$tool'));
      await _reveal(tester, dropdown);
      await tester.tap(dropdown);
      await tester.pumpAndSettle();
      expect(find.text('禁止'), findsWidgets);
      expect(find.text('每次询问'), findsWidgets);
      expect(find.text('本会话允许'), findsNothing, reason: tool);
      expect(find.text('始终允许'), findsNothing, reason: tool);
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
    }

    final read = find.byKey(const Key('agent-grant-read'));
    await _reveal(tester, read);
    await tester.tap(read);
    await tester.pumpAndSettle();
    expect(find.text('本会话允许'), findsOneWidget);
    expect(find.text('始终允许'), findsOneWidget);
  });

  testWidgets('master switch is saved through PUT policy API', (tester) async {
    final api = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 0,
        policy: AgentPolicy.initial(),
      ),
    );
    await _pumpCenter(tester, api);

    await tester.tap(find.byKey(const Key('agent-master-switch')));
    await tester.pump();
    await tester.tap(find.byKey(const Key('agent-policy-save')));
    await tester.pump();
    await tester.pump();

    expect(api.saved, hasLength(1));
    expect(api.saved.single.masterEnabled, isTrue);
    expect(api.saved.single.parallelSubagentsEnabled, isFalse);
  });

  testWidgets('settings entry is absent while existing Agent switch is off', (
    tester,
  ) async {
    final plugins = PluginController(
      manager: PluginManager(
        store: InMemoryPluginManagerStore(),
        platform: 'android',
      ),
      market: PrivatePluginMarket(
        store: InMemoryPrivatePluginMarketStore(),
        platform: 'android',
      ),
      packages: InMemoryMarketPackageRepository(),
      platform: 'android',
    );
    addTearDown(plugins.dispose);
    await plugins.initialize();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SettingsScreen(
            model: TestShellModel(),
            onBack: () {},
            plugins: plugins,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byKey(const Key('open-agent-switch-center')), findsNothing);

    await plugins.setAgentEnabled(true);
    await tester.pump();
    final entry = find.byKey(const Key('open-agent-switch-center'));
    await tester.scrollUntilVisible(
      entry,
      280,
      scrollable: find.byType(Scrollable).first,
    );
    expect(entry, findsOneWidget);
  });

  testWidgets(
    'extended policy renders nine real-tool family switches and saves them',
    (tester) async {
      final api = _FakePolicyApi(
        AgentPolicySnapshot(
          aiId: 'ai-1',
          revision: 2,
          policy: _extendedPolicy(),
        ),
      );
      await _pumpCenter(tester, api);

      for (final family in AgentPolicy.additiveFamilies) {
        final finder = find.byKey(Key('agent-capability-${family.capability}'));
        await _reveal(tester, finder);
        expect(finder, findsOneWidget, reason: family.capability);
        // The label carries the real host tool id, not a synthetic alias.
        expect(find.text(family.toolId), findsOneWidget, reason: family.toolId);
      }

      // The server-armed family reads back as on.
      final conversations = find.byKey(
        const Key('agent-capability-appReadConversations'),
      );
      await _reveal(tester, conversations);
      expect(tester.widget<SwitchListTile>(conversations).value, isTrue);

      // Toggle an independent family and save it through the PUT API.
      final messages = find.byKey(
        const Key('agent-capability-appReadMessages'),
      );
      await _reveal(tester, messages);
      await tester.tap(messages);
      await tester.pump();
      expect(tester.widget<SwitchListTile>(messages).value, isTrue);

      await tester.scrollUntilVisible(
        find.byKey(const Key('agent-policy-save')),
        -240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('agent-policy-save')));
      await tester.pump();
      await tester.pump();

      expect(api.saved, hasLength(1));
      expect(api.saved.single.appReadMessagesEnabled, isTrue);
      expect(api.saved.single.appReadConversationsEnabled, isTrue);
      expect(api.saved.single.knowsAdditiveCapabilities, isTrue);
    },
  );

  testWidgets('v1 policy hides the additive family switches', (tester) async {
    final api = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 0,
        policy: AgentPolicy.initial().copyWith(
          masterEnabled: true,
          privateChatEnabled: true,
        ),
      ),
    );
    await _pumpCenter(tester, api);

    // Scroll to the end of the capability group so any family rows would have
    // been built; on an old host they must not exist at all.
    await _reveal(tester, find.byKey(const Key('agent-parallel-subagents')));
    expect(find.byKey(const Key('agent-capability-planning')), findsOneWidget);
    for (final family in AgentPolicy.additiveFamilies) {
      expect(
        find.byKey(Key('agent-capability-${family.capability}')),
        findsNothing,
        reason: family.capability,
      );
    }
  });

  testWidgets(
    'write projection renders three real-tool write switches and saves them',
    (tester) async {
      final api = _FakePolicyApi(
        AgentPolicySnapshot(
          aiId: 'ai-1',
          revision: 2,
          policy: _writePolicy(),
        ),
      );
      await _pumpCenter(tester, api);

      for (final family in const [
        ('appWriteMessage', 'send_message'),
        ('appWriteSchedule', 'create_scheduled_message'),
        ('appWriteMoment', 'publish_moment'),
      ]) {
        final finder = find.byKey(Key('agent-capability-${family.$1}'));
        await _reveal(tester, finder);
        expect(finder, findsOneWidget, reason: family.$1);
        // The subtitle carries the real host tool id, not a synthetic alias.
        expect(find.text(family.$2), findsOneWidget, reason: family.$2);
      }

      // The nine additive read families stay visible next to them.
      final conversations = find.byKey(
        const Key('agent-capability-appReadConversations'),
      );
      await _reveal(tester, conversations);
      expect(tester.widget<SwitchListTile>(conversations).value, isTrue);

      final message = find.byKey(
        const Key('agent-capability-appWriteMessage'),
      );
      await _reveal(tester, message);
      expect(tester.widget<SwitchListTile>(message).value, isTrue);
      final moment = find.byKey(const Key('agent-capability-appWriteMoment'));
      await _reveal(tester, moment);
      expect(tester.widget<SwitchListTile>(moment).value, isFalse);

      await tester.tap(moment);
      await tester.pump();
      expect(tester.widget<SwitchListTile>(moment).value, isTrue);

      await tester.scrollUntilVisible(
        find.byKey(const Key('agent-policy-save')),
        -240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.byKey(const Key('agent-policy-save')));
      await tester.pump();
      await tester.pump();

      expect(api.saved, hasLength(1));
      final caps = api.saved.single.toWriteJson()['capabilities']! as Map;
      expect(caps, hasLength(24));
      expect(caps['appWriteMessage'], isTrue);
      expect(caps['appWriteSchedule'], isTrue);
      expect(caps['appWriteMoment'], isTrue);
    },
  );

  testWidgets('a 21-key snapshot hides the write switches', (tester) async {
    final api = _FakePolicyApi(
      AgentPolicySnapshot(
        aiId: 'ai-1',
        revision: 2,
        policy: _extendedPolicy(),
      ),
    );
    await _pumpCenter(tester, api);

    await _reveal(tester, find.byKey(const Key('agent-parallel-subagents')));
    expect(
      find.byKey(const Key('agent-capability-appReadConversations')),
      findsOneWidget,
    );
    for (final name in const [
      'appWriteMessage',
      'appWriteSchedule',
      'appWriteMoment',
    ]) {
      expect(
        find.byKey(Key('agent-capability-$name')),
        findsNothing,
        reason: name,
      );
    }
  });
}

AgentPolicy _extendedPolicy() => AgentPolicy.fromJson({
  'version': 1,
  'revision': 2,
  'enabled': true,
  'scenarios': const {
    'privateChat': true,
    'groupChat': false,
    'voice': false,
    'proactive': false,
    'schedule': false,
  },
  'capabilities': const {
    'planning': false,
    'subagents': false,
    'skills': false,
    'memoryRead': false,
    'memoryWrite': false,
    'fileRead': false,
    'fileWrite': false,
    'shell': true,
    'web': false,
    'appRead': false,
    'appWrite': false,
    'externalMcp': false,
    'appReadConversations': true,
    'appReadMessages': false,
    'appReadGroups': false,
    'appReadProfile': false,
    'appReadSearch': false,
    'appReadFavorites': false,
    'appReadSchedule': false,
    'appReadMoments': false,
    'appReadPersona': false,
  },
  'toolGrants': const {'bash': 'ask'},
  'budgets': const {
    'maxSteps': 8,
    'maxToolCalls': 8,
    'maxTokens': 32768,
    'maxCostMicros': 1000000,
    'maxDurationSeconds': 600,
    'dailyTokens': 100000,
    'dailyCostMicros': 5000000,
    'toolCountCap': 16,
  },
});

/// The 24-key `caps=additive-write` document: the closed v1 set, the nine
/// additive P2 read families and the three P3 write families.
AgentPolicy _writePolicy() => AgentPolicy.fromJson({
  'version': 1,
  'revision': 2,
  'enabled': true,
  'scenarios': const {
    'privateChat': true,
    'groupChat': false,
    'voice': false,
    'proactive': false,
    'schedule': false,
  },
  'capabilities': const {
    'planning': false,
    'subagents': false,
    'skills': false,
    'memoryRead': false,
    'memoryWrite': false,
    'fileRead': false,
    'fileWrite': false,
    'shell': true,
    'web': false,
    'appRead': false,
    'appWrite': false,
    'externalMcp': false,
    'appReadConversations': true,
    'appReadMessages': false,
    'appReadGroups': false,
    'appReadProfile': false,
    'appReadSearch': false,
    'appReadFavorites': false,
    'appReadSchedule': false,
    'appReadMoments': false,
    'appReadPersona': false,
    'appWriteMessage': true,
    'appWriteSchedule': true,
    'appWriteMoment': false,
  },
  'toolGrants': const {'bash': 'ask'},
  'budgets': const {
    'maxSteps': 8,
    'maxToolCalls': 8,
    'maxTokens': 32768,
    'maxCostMicros': 1000000,
    'maxDurationSeconds': 600,
    'dailyTokens': 100000,
    'dailyCostMicros': 5000000,
    'toolCountCap': 16,
  },
});
