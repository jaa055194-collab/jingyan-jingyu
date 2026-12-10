import 'dart:convert';

import 'package:client_flutter/app/android_private_ai_chat_port.dart';
import 'package:client_flutter/features/plugins/work_mode_skills.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_client_kit/jingyu_client_kit.dart';

import 'plugin_test_support.dart';

BuiltPluginPackage _workModesPackage({Map<String, Object?>? schema}) =>
    buildPluginPackage(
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
            if (schema != null) 'configSchema': 'config.schema.json',
          },
        ],
      },
      files: <String, List<int>>{
        'index.html': utf8.encode('<html><body>demo</body></html>'),
        if (schema != null)
          'config.schema.json': utf8.encode(jsonEncode(schema)),
      },
    );

const _promptsSchema = <String, Object?>{
  'type': 'object',
  'properties': <String, Object?>{
    'workPrompt': <String, Object?>{
      'type': 'string',
      'title': '工作提示',
      'default': '默认工作提示',
    },
    'developmentPrompt': <String, Object?>{
      'type': 'string',
      'title': '开发提示',
      'default': '默认开发提示',
    },
  },
};

void main() {
  group('workModePromptFor', () {
    test('chat 模式返回空字符串，即使完全没有插件', () {
      expect(workModePromptFor(null, PrivateAiChatMode.chat), '');
    });

    test('没有插件控制器时 work/development 返回 null', () {
      expect(workModePromptFor(null, PrivateAiChatMode.work), isNull);
      expect(workModePromptFor(null, PrivateAiChatMode.development), isNull);
    });

    test('bundle 未安装时返回 null，安装并配置后分别返回两个提示', () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), isNull);
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.development),
        isNull,
      );
      await rig.install(_workModesPackage());
      final outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '办公提示',
        'developmentPrompt': '开发提示',
      });
      expect(outcome.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.chat), '');
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), '办公提示');
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.development),
        '开发提示',
      );
    });

    test('bundle 停用后返回 null，重新启用且配置有效时恢复', () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.install(_workModesPackage());
      final configured = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '办公提示',
      });
      expect(configured.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), '办公提示');
      final disabled = await rig.controller.setEnabled(
        workModesBundleId,
        false,
      );
      expect(disabled.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), isNull);
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.development),
        isNull,
      );
      final enabled = await rig.controller.setEnabled(workModesBundleId, true);
      expect(enabled.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), '办公提示');
    });

    test('用户配置覆盖 configDefaults；缺失字段回退默认值', () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.install(_workModesPackage(schema: _promptsSchema));
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.work),
        '默认工作提示',
      );
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.development),
        '默认开发提示',
      );
      final outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '自定义工作提示',
      });
      expect(outcome.ok, isTrue);
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.work),
        '自定义工作提示',
      );
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.development),
        '默认开发提示',
      );
    });

    test('空、纯空白或非字符串提示返回 null', () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.install(_workModesPackage());
      for (final value in <Object?>['', ' \n\t ', 42]) {
        final outcome = await rig.controller.setConfig(workModesBundleId, {
          'workPrompt': value,
          'developmentPrompt': '开发提示',
        });
        expect(outcome.ok, isTrue, reason: 'setConfig($value)');
        expect(
          workModePromptFor(rig.controller, PrivateAiChatMode.work),
          isNull,
          reason: 'workPrompt=$value',
        );
        expect(
          workModePromptFor(rig.controller, PrivateAiChatMode.development),
          '开发提示',
          reason: 'workPrompt=$value',
        );
      }
    });

    test('提示超过 32768（字符或 UTF-8 字节）时返回 null，边界值可用', () async {
      final rig = PluginTestRig(memory: true);
      addTearDown(rig.dispose);
      await rig.initialize();
      await rig.install(_workModesPackage());
      // 32768 个 ASCII 字符：字符与字节均在边界内。
      var outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': 'a' * 32768,
      });
      expect(outcome.ok, isTrue);
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.work),
        'a' * 32768,
      );
      // 32769 个 ASCII 字符：超过字符上限。
      outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': 'a' * 32769,
      });
      expect(outcome.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), isNull);
      // 16384 个汉字：字符数在限内，但 UTF-8 字节数为 49152，超过字节上限。
      outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '工' * 16384,
      });
      expect(outcome.ok, isTrue);
      expect(workModePromptFor(rig.controller, PrivateAiChatMode.work), isNull);
      // 10000 个汉字 = 30000 字节：两种口径都在限内。
      outcome = await rig.controller.setConfig(workModesBundleId, {
        'workPrompt': '工' * 10000,
      });
      expect(outcome.ok, isTrue);
      expect(
        workModePromptFor(rig.controller, PrivateAiChatMode.work),
        '工' * 10000,
      );
    });
  });

  group('decodeWorkModeSkill', () {
    test('imports independent UTF-8 Markdown skills for each mode', () {
      final work = decodeWorkModeSkill('SKILL.md', utf8.encode('# 工作\n只写工作技能'));
      final development = decodeWorkModeSkill(
        'skill.MD',
        utf8.encode('# 开发\n只写开发技能'),
      );
      expect(work, contains('只写工作技能'));
      expect(development, contains('只写开发技能'));
      expect(work, isNot(contains('开发')));
    });

    test('rejects non-Markdown, invalid UTF-8, blank and oversized files', () {
      expect(
        () => decodeWorkModeSkill('skill.txt', utf8.encode('x')),
        throwsFormatException,
      );
      expect(
        () => decodeWorkModeSkill('SKILL.md', [0xff]),
        throwsFormatException,
      );
      expect(
        () => decodeWorkModeSkill('SKILL.md', utf8.encode(' \n ')),
        throwsFormatException,
      );
      expect(
        () => decodeWorkModeSkill(
          'SKILL.md',
          List<int>.filled(maxWorkModePromptBytes + 1, 97),
        ),
        throwsFormatException,
      );
    });
  });
}
