import 'dart:async';

import 'package:jingyu_client_kit/jingyu_client_kit.dart' show PluginRuntime;
import 'package:jingyu_plugin_runtime/src/plugin_host_extension.dart';
import 'package:jingyu_plugin_runtime/src/plugin_loader.dart';
import 'package:test/test.dart';

final class _TrustedService {
  const _TrustedService(this.value);

  final String value;
}

LoadedPluginEntry _entry({
  String id = 'host.one',
  PluginRuntime runtime = PluginRuntime.dart,
  String? entry = 'main.dart',
  Set<String> permissions = const <String>{},
}) => LoadedPluginEntry(
  id: id,
  runtime: runtime,
  entry: entry,
  permissions: permissions,
);

PluginHostExtension _extension(
  FutureOr<void> Function(PluginHostExtensionContext, Map<String, Object?>)
  apply, {
  Set<String> inject = const <String>{},
}) => PluginHostExtension(inject: inject, apply: apply);

Set<String> get _allPermissions => <String>{
  PluginHostExtensionPermission.service,
  PluginHostExtensionPermission.tool,
  PluginHostExtensionPermission.systemPrompt,
  PluginHostExtensionPermission.sessionProjection,
  PluginHostExtensionPermission.event,
  PluginHostExtensionPermission.command,
};

void main() {
  group('trusted activation', () {
    test('按 bundle/plugin/entry 解析受信任工厂，并在 apply 前完成 inject', () async {
      const rootService = _TrustedService('root');
      final descriptors = <PluginHostExtensionDescriptor>[];
      late Map<String, Object?> seenConfig;
      final runtime = PluginHostExtensionRuntime(
        services: const <String, Object>{'host.clock': rootService},
        factoryResolver: (descriptor) {
          descriptors.add(descriptor);
          return _extension(inject: const <String>{'host.clock'}, (
            context,
            config,
          ) {
            expect(
              context.inject<_TrustedService>('host.clock'),
              same(rootService),
            );
            seenConfig = config;
            context.provideService(
              'example.derived',
              const _TrustedService('derived'),
            );
          });
        },
      );
      final config = <String, Object?>{
        'nested': <String, Object?>{'value': 'before'},
      };

      final result = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'host.service'}),
        grantedPermissions: const <String>{'host.service'},
        config: config,
      );

      expect(result.ok, isTrue);
      expect(result.errorCode, isNull);
      expect(descriptors.single.bundleId, 'bundle.one');
      expect(descriptors.single.pluginId, 'host.one');
      expect(descriptors.single.entry, 'main.dart');
      (config['nested']! as Map<String, Object?>)['value'] = 'after';
      expect(
        (seenConfig['nested']! as Map<String, Object?>)['value'],
        'before',
      );
      expect(
        () => (seenConfig['nested']! as Map<String, Object?>)['value'] = 'bad',
        throwsUnsupportedError,
      );
      expect(
        runtime.service<_TrustedService>('example.derived').value,
        'derived',
      );
      expect(runtime.snapshot.services.single.name, 'example.derived');
      expect(runtime.snapshot.services.single.pluginId, 'host.one');
      await runtime.dispose();
    });

    test('非 Dart、缺 entry 或未登记工厂都在执行前拒绝', () async {
      var resolutions = 0;
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) {
          resolutions++;
          return null;
        },
      );

      final wrongRuntime = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(runtime: PluginRuntime.webview, entry: 'index.html'),
      );
      final missingEntry = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(entry: null),
      );
      expect(resolutions, 0);
      expect(
        wrongRuntime.errorCode,
        PluginHostExtensionErrorCode.unsupportedRuntime,
      );
      expect(missingEntry.errorCode, PluginHostExtensionErrorCode.missingEntry);

      final unknown = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(),
      );
      expect(unknown.errorCode, PluginHostExtensionErrorCode.factoryNotFound);
      expect(resolutions, 1);
      expect(runtime.snapshot.extensions, isEmpty);
      await runtime.dispose();
    });

    test('激活复核全部声明权限，缺授予时不得调用工厂', () async {
      var called = false;
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) {
          called = true;
          return _extension((_, _) {});
        },
      );
      final result = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(
          permissions: const <String>{'agent.tool', 'agent.command'},
        ),
        grantedPermissions: const <String>{'agent.tool'},
      );
      expect(result.errorCode, PluginHostExtensionErrorCode.permissionDenied);
      expect(called, isFalse);
      await runtime.dispose();
    });

    test('inject 缺服务时失败且不留下 owner', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension(
          inject: const <String>{'missing.service'},
          (_, _) => fail('apply 不应执行'),
        ),
      );
      final result = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'host.service'}),
        grantedPermissions: const <String>{'host.service'},
      );
      expect(result.errorCode, PluginHostExtensionErrorCode.missingDependency);
      expect(runtime.snapshot.extensions, isEmpty);
      await runtime.dispose();
    });
  });

  group('permission-checked registrations', () {
    final registrations = <String, void Function(PluginHostExtensionContext)>{
      PluginHostExtensionPermission.service: (context) =>
          context.provideService('example.service', Object()),
      PluginHostExtensionPermission.tool: (context) =>
          context.registerTool('example.tool', (_) => null),
      PluginHostExtensionPermission.systemPrompt: (context) =>
          context.registerSystemPrompt('example.prompt', 'Be concise.'),
      PluginHostExtensionPermission.sessionProjection: (context) =>
          context.registerSessionProjection(
            'example.projection',
            (_) => const <String, Object?>{'ready': true},
          ),
      PluginHostExtensionPermission.event: (context) =>
          context.on('example.event', (value) => value),
      PluginHostExtensionPermission.command: (context) =>
          context.registerCommand('example-command', (_) => null),
    };

    for (final item in registrations.entries) {
      test('${item.key} 注册同时复核清单声明与激活授予', () async {
        final runtime = PluginHostExtensionRuntime(
          factoryResolver: (_) =>
              _extension((context, _) => item.value(context)),
        );
        final result = await runtime.activate(
          bundleId: 'bundle.one',
          entry: _entry(
            permissions: _allPermissions.difference(<String>{item.key}),
          ),
          grantedPermissions: _allPermissions,
        );
        expect(result.errorCode, PluginHostExtensionErrorCode.permissionDenied);
        expect(runtime.snapshot.extensions, isEmpty);
        await runtime.dispose();
      });
    }

    test('快照带 owner、不可变，并覆盖六类 Host 贡献', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.provideService('example.service', Object());
          context.registerTool('example.tool', (_) => null);
          context.registerSystemPrompt('example.prompt', 'Host prompt');
          context.registerSessionProjection(
            'example.projection',
            (_) => const <String, Object?>{'ready': true},
          );
          context.on('example.event', (value) => value);
          context.registerCommand('example-command', (_) => null);
        }),
      );
      final activated = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: _allPermissions),
        grantedPermissions: _allPermissions,
      );
      expect(activated.ok, isTrue);

      final snapshot = runtime.snapshot;
      expect(snapshot.extensions.single.bundleId, 'bundle.one');
      expect(snapshot.extensions.single.pluginId, 'host.one');
      expect(snapshot.extensions.single.inject, isEmpty);
      expect(snapshot.services.single.name, 'example.service');
      expect(snapshot.tools.single.name, 'example.tool');
      expect(snapshot.systemPrompts.single.name, 'example.prompt');
      expect(snapshot.systemPrompts.single.text, 'Host prompt');
      expect(snapshot.sessionProjections.single.name, 'example.projection');
      expect(snapshot.events.single.name, 'example.event');
      expect(snapshot.commands.single.name, 'example-command');
      for (final registrations in <List<Object>>[
        snapshot.extensions,
        snapshot.services,
        snapshot.tools,
        snapshot.systemPrompts,
        snapshot.sessionProjections,
        snapshot.events,
        snapshot.commands,
      ]) {
        expect(registrations.clear, throwsUnsupportedError);
      }
      expect(
        snapshot.extensions.single.declaredPermissions.clear,
        throwsUnsupportedError,
      );
      await runtime.dispose();
    });
  });

  group('bounded JSON and isolated callbacks', () {
    test('工具输入和结果深冻结，非法输入与非法结果不泄漏正文', () async {
      var calls = 0;
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.registerTool('example.echo', (input) {
            calls++;
            expect(
              () => (input['nested']! as Map<String, Object?>)['x'] = 2,
              throwsUnsupportedError,
            );
            return <String, Object?>{
              'nested': <Object?>[true, input['value']],
            };
          });
          context.registerTool('example.bad', (_) => Object());
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );

      final result = await runtime.invokeTool('example.echo', const {
        'value': 'private input',
        'nested': <String, Object?>{'x': 1},
      });
      expect(result.ok, isTrue);
      expect(result.value, const <String, Object?>{
        'nested': <Object?>[true, 'private input'],
      });
      expect(
        () => (result.value! as Map<String, Object?>)['new'] = true,
        throwsUnsupportedError,
      );
      final badInput = await runtime.invokeTool('example.echo', const {
        'value': double.nan,
      });
      expect(badInput.errorCode, PluginHostExtensionErrorCode.invalidInput);
      expect(calls, 1);
      final badResult = await runtime.invokeTool('example.bad', const {});
      expect(badResult.errorCode, PluginHostExtensionErrorCode.invalidResult);
      expect(
        await runtime.invokeTool('example.missing', const {}),
        isA<PluginHostExtensionCallResult>().having(
          (result) => result.errorCode,
          'errorCode',
          PluginHostExtensionErrorCode.notFound,
        ),
      );
      expect(runtime.diagnostics, isEmpty);
      await runtime.dispose();
    });

    test('工具异常被隔离，诊断只含 owner/操作/错误码', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.registerTool('example.fail', (_) {
            throw StateError('tool secret body');
          });
          context.registerTool('example.ok', (_) => 'still available');
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );
      final failed = await runtime.invokeTool('example.fail', const {
        'body': 'private input body',
      });
      expect(failed.errorCode, PluginHostExtensionErrorCode.callbackFailed);
      expect(failed.value, isNull);
      expect(
        (await runtime.invokeTool('example.ok', const {})).value,
        'still available',
      );
      final diagnostic = runtime.diagnostics.single;
      expect(diagnostic.code, PluginHostExtensionDiagnosticCode.callbackFailed);
      expect(diagnostic.operation, 'tool');
      expect(diagnostic.name, 'example.fail');
      expect(diagnostic.toString(), isNot(contains('tool secret body')));
      expect(diagnostic.toString(), isNot(contains('private input body')));
      await runtime.dispose();
    });

    test('工具回调超时返回结构化错误，后续调用仍可用', () async {
      final never = Completer<Object?>();
      final runtime = PluginHostExtensionRuntime(
        limits: const PluginHostExtensionLimits(
          callTimeout: Duration(milliseconds: 20),
        ),
        factoryResolver: (_) => _extension((context, _) {
          context.registerTool('example.slow', (_) => never.future);
          context.registerTool('example.ok', (_) => 'after timeout');
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );

      final timedOut = await runtime
          .invokeTool('example.slow', const {'body': 'timeout private body'})
          .timeout(const Duration(seconds: 2));
      expect(timedOut.errorCode, PluginHostExtensionErrorCode.timeout);
      expect(timedOut.value, isNull);
      expect(
        (await runtime.invokeTool('example.ok', const {})).value,
        'after timeout',
      );
      expect(
        runtime.diagnostics.single.code,
        PluginHostExtensionDiagnosticCode.timeout,
      );
      expect(runtime.diagnostics.single.operation, 'tool');
      expect(
        runtime.diagnostics.single.toString(),
        isNot(contains('timeout private body')),
      );
      await runtime.dispose();
    });

    test('waterfall 顺序传递最后成功值，单个异常不阻断后续回调', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.on('message.prepare', (value) {
            final map = value! as Map<String, Object?>;
            return <String, Object?>{'count': (map['count']! as int) + 1};
          });
          context.on('message.prepare', (_) {
            throw Exception('event private body');
          });
          context.on('message.prepare', (value) {
            final map = value! as Map<String, Object?>;
            return <String, Object?>{'count': (map['count']! as int) + 10};
          });
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.event'}),
        grantedPermissions: const <String>{'agent.event'},
      );
      final result = await runtime.emitWaterfall('message.prepare', const {
        'count': 1,
        'body': 'chat private body',
      });
      expect(result.ok, isTrue);
      expect(result.value, const <String, Object?>{'count': 12});
      expect(result.value! as Map<String, Object?>, isNot(contains('body')));
      expect(
        runtime.diagnostics.single.code,
        PluginHostExtensionDiagnosticCode.callbackFailed,
      );
      expect(runtime.diagnostics.single.operation, 'event');
      expect(
        runtime.diagnostics.single.toString(),
        isNot(contains('event private body')),
      );
      await runtime.dispose();
    });

    test('waterfall 停用后释放的回调结果不得更新或流向后继', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      String? laterInput;
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (descriptor) => _extension((context, _) {
          if (context.pluginId == 'host.blocked') {
            context.on('example.event', (_) async {
              started.complete();
              await release.future;
              return const <String, Object?>{'value': 'deactivated'};
            });
          } else {
            context.on('example.event', (value) {
              final map = value! as Map<String, Object?>;
              laterInput = map['value']! as String;
              return <String, Object?>{'value': '$laterInput-later'};
            });
          }
        }),
      );
      addTearDown(runtime.dispose);
      for (final id in const <String>['host.blocked', 'host.later']) {
        expect(
          (await runtime.activate(
            bundleId: 'bundle.one',
            entry: _entry(id: id, permissions: const <String>{'agent.event'}),
            grantedPermissions: const <String>{'agent.event'},
          )).ok,
          isTrue,
        );
      }

      final pending = runtime.emitWaterfall('example.event', const {
        'value': 'initial',
      });
      await started.future;
      await runtime.deactivate(
        bundleId: 'bundle.one',
        pluginId: 'host.blocked',
      );
      release.complete();
      final result = await pending.timeout(const Duration(seconds: 2));

      expect(result.ok, isTrue);
      expect(laterInput, 'initial');
      expect(result.value, const <String, Object?>{'value': 'initial-later'});
    });

    test('会话投影按名称隔离异常并返回不可变合并快照', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.registerSessionProjection('good', (session) {
            expect(session['conversationId'], 'conversation.one');
            return const <String, Object?>{
              'nested': <String, Object?>{'ready': true},
            };
          });
          context.registerSessionProjection('bad', (_) {
            throw Exception('projection private body');
          });
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.sessionProjection'}),
        grantedPermissions: const <String>{'agent.sessionProjection'},
      );
      final result = await runtime.projectSession(const {
        'conversationId': 'conversation.one',
        'body': 'do not diagnose',
      });
      expect(result.ok, isTrue);
      expect(result.value, const <String, Object?>{
        'good': <String, Object?>{
          'nested': <String, Object?>{'ready': true},
        },
      });
      final projection = result.value! as Map<String, Object?>;
      expect(projection.clear, throwsUnsupportedError);
      expect(
        () =>
            ((projection['good']! as Map<String, Object?>)['nested']!
                    as Map<String, Object?>)['ready'] =
                false,
        throwsUnsupportedError,
      );
      expect(runtime.diagnostics.single.operation, 'sessionProjection');
      expect(runtime.diagnostics.single.name, 'bad');
      await runtime.dispose();
    });

    test('会话投影停用后释放的结果不得进入输出', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (descriptor) => _extension((context, _) {
          if (context.pluginId == 'host.blocked') {
            context.registerSessionProjection('blocked', (_) async {
              started.complete();
              await release.future;
              return const <String, Object?>{'value': 'deactivated'};
            });
          } else {
            context.registerSessionProjection(
              'stable',
              (_) => const <String, Object?>{'value': 'stable'},
            );
          }
        }),
      );
      addTearDown(runtime.dispose);
      for (final id in const <String>['host.blocked', 'host.stable']) {
        expect(
          (await runtime.activate(
            bundleId: 'bundle.one',
            entry: _entry(
              id: id,
              permissions: const <String>{'agent.sessionProjection'},
            ),
            grantedPermissions: const <String>{'agent.sessionProjection'},
          )).ok,
          isTrue,
        );
      }

      final pending = runtime.projectSession(const {
        'conversationId': 'conversation.one',
      });
      await started.future;
      await runtime.deactivate(
        bundleId: 'bundle.one',
        pluginId: 'host.blocked',
      );
      release.complete();
      final result = await pending.timeout(const Duration(seconds: 2));

      expect(result.ok, isTrue);
      expect(result.value, const <String, Object?>{
        'stable': <String, Object?>{'value': 'stable'},
      });
    });

    test('命令返回结构化结果，未知命令与回调异常互不混淆', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.registerCommand('echo', (input) => input['value']);
          context.registerCommand('fail', (_) async {
            throw Exception('command private body');
          });
        }),
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.command'}),
        grantedPermissions: const <String>{'agent.command'},
      );
      expect((await runtime.runCommand('echo', const {'value': 7})).value, 7);
      expect(
        (await runtime.runCommand('missing', const {})).errorCode,
        PluginHostExtensionErrorCode.notFound,
      );
      expect(
        (await runtime.runCommand('fail', const {})).errorCode,
        PluginHostExtensionErrorCode.callbackFailed,
      );
      expect(runtime.diagnostics.single.operation, 'command');
      expect(
        runtime.diagnostics.single.toString(),
        isNot(contains('command private body')),
      );
      await runtime.dispose();
    });
  });

  group('limits and rollback', () {
    test('配置 JSON 的字节、深度与节点上限均在工厂前执行', () async {
      var resolutions = 0;
      final runtime = PluginHostExtensionRuntime(
        limits: const PluginHostExtensionLimits(
          maxJsonBytes: 64,
          maxJsonDepth: 3,
          maxJsonNodes: 8,
        ),
        factoryResolver: (_) {
          resolutions++;
          return _extension((_, _) {});
        },
      );

      Future<PluginHostExtensionActivationResult> activate(
        Map<String, Object?> config,
      ) => runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(),
        config: config,
      );

      expect(
        (await activate(<String, Object?>{'secret': 'x' * 100})).errorCode,
        PluginHostExtensionErrorCode.invalidInput,
      );
      expect(
        (await activate(const <String, Object?>{
          'a': <String, Object?>{
            'b': <String, Object?>{
              'c': <String, Object?>{'d': 0},
            },
          },
        })).errorCode,
        PluginHostExtensionErrorCode.invalidInput,
      );
      expect(
        (await activate(<String, Object?>{
          'items': List<Object?>.filled(9, 0),
        })).errorCode,
        PluginHostExtensionErrorCode.invalidInput,
      );
      expect(resolutions, 0);
      expect(runtime.snapshot.extensions, isEmpty);
      expect(runtime.diagnostics, hasLength(3));
      expect(
        runtime.diagnostics.map((diagnostic) => diagnostic.toString()).join(),
        isNot(contains('xxxx')),
      );
      await runtime.dispose();
    });

    test('apply 未完成时 pending 服务与工具不可见，提交后才可用', () async {
      late PluginHostExtensionRuntime runtime;
      runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) async {
          context.provideService('pending.service', Object());
          context.registerTool('pending.tool', (_) => 'committed');
          expect(runtime.snapshot.services, isEmpty);
          expect(runtime.snapshot.tools, isEmpty);
          expect(
            () => runtime.service<Object>('pending.service'),
            throwsStateError,
          );
          expect(
            (await runtime.invokeTool('pending.tool', const {})).errorCode,
            PluginHostExtensionErrorCode.notFound,
          );
        }),
      );
      final result = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: _allPermissions),
        grantedPermissions: _allPermissions,
      );
      expect(result.ok, isTrue);
      expect(runtime.snapshot.services.single.name, 'pending.service');
      expect(runtime.snapshot.tools.single.name, 'pending.tool');
      expect(runtime.service<Object>('pending.service'), isA<Object>());
      expect(
        (await runtime.invokeTool('pending.tool', const {})).value,
        'committed',
      );
      await runtime.dispose();
    });

    test('deactivate 取消 pending activation，释放 apply 后也不得提交', () async {
      final applyStarted = Completer<void>();
      final releaseApply = Completer<void>();
      var cleanups = 0;
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) async {
          context.registerTool('pending.cancelled', (_) => 'must not run');
          context.effect(() => cleanups++);
          applyStarted.complete();
          await releaseApply.future;
        }),
      );
      addTearDown(runtime.dispose);

      final activation = runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );
      await applyStarted.future;
      final deactivation = runtime.deactivate(
        bundleId: 'bundle.one',
        pluginId: 'host.one',
      );
      releaseApply.complete();
      final result = await activation;
      await deactivation;

      expect(result.ok, isFalse);
      expect(result.errorCode, PluginHostExtensionErrorCode.inactive);
      expect(cleanups, 1);
      expect(runtime.snapshot.extensions, isEmpty);
      expect(runtime.snapshot.tools, isEmpty);
      expect(
        (await runtime.invokeTool('pending.cancelled', const {})).errorCode,
        PluginHostExtensionErrorCode.notFound,
      );
    });

    test('激活失败逆序执行 effect 并回滚注册，不影响既有 owner', () async {
      final cleanup = <String>[];
      late PluginHostExtensionRuntime runtime;
      runtime = PluginHostExtensionRuntime(
        factoryResolver: (descriptor) {
          if (descriptor.pluginId == 'host.stable') {
            return _extension((context, _) {
              context.registerTool('stable.tool', (_) => 'stable');
            });
          }
          return _extension((context, _) {
            context.registerTool('temporary.tool', (_) => 'temporary');
            context.effect(() => cleanup.add('first'));
            context.effect(() => cleanup.add('second'));
            throw Exception('activation private body');
          });
        },
      );
      await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(
          id: 'host.stable',
          permissions: const <String>{'agent.tool'},
        ),
        grantedPermissions: const <String>{'agent.tool'},
      );
      final failed = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );
      expect(failed.errorCode, PluginHostExtensionErrorCode.activationFailed);
      expect(cleanup, <String>['second', 'first']);
      expect(runtime.snapshot.tools.map((tool) => tool.name), ['stable.tool']);
      expect(runtime.snapshot.extensions.single.pluginId, 'host.stable');
      expect(
        (await runtime.invokeTool('temporary.tool', const {})).errorCode,
        PluginHostExtensionErrorCode.notFound,
      );
      expect(
        (await runtime.invokeTool('stable.tool', const {})).value,
        'stable',
      );
      expect(
        runtime.diagnostics.single.toString(),
        isNot(contains('activation private body')),
      );
      await runtime.dispose();
    });

    test('deactivate 只清理指定 owner，effect 异常不阻断其余清理', () async {
      final cleanup = <String>[];
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (descriptor) => _extension((context, _) {
          context.registerTool(
            '${context.pluginId}.tool',
            (_) => context.pluginId,
          );
          if (context.pluginId == 'host.one') {
            context.effect(() async {
              await Future<void>.delayed(Duration.zero);
              cleanup.add('first');
            });
            context.effect(() => cleanup.add('second'));
            context.effect(() => throw Exception('cleanup private body'));
          }
        }),
      );
      for (final id in const <String>['host.one', 'host.two']) {
        final result = await runtime.activate(
          bundleId: 'bundle.one',
          entry: _entry(id: id, permissions: const <String>{'agent.tool'}),
          grantedPermissions: const <String>{'agent.tool'},
        );
        expect(result.ok, isTrue);
      }

      await runtime.deactivate(bundleId: 'bundle.one', pluginId: 'host.one');
      expect(cleanup, <String>['second', 'first']);
      expect(runtime.snapshot.tools.single.pluginId, 'host.two');
      expect(
        (await runtime.invokeTool('host.one.tool', const {})).errorCode,
        PluginHostExtensionErrorCode.notFound,
      );
      expect(
        (await runtime.invokeTool('host.two.tool', const {})).value,
        'host.two',
      );
      expect(
        runtime.diagnostics.single.code,
        PluginHostExtensionDiagnosticCode.cleanupFailed,
      );
      expect(
        runtime.diagnostics.single.toString(),
        isNot(contains('cleanup private body')),
      );

      await runtime.deactivate(bundleId: 'bundle.one', pluginId: 'host.one');
      expect(cleanup, <String>['second', 'first']);
      await runtime.dispose();
      expect(runtime.snapshot.tools, isEmpty);
      expect(runtime.snapshot.extensions, isEmpty);
    });

    test('重复 owner 和重复注册都 fail-closed', () async {
      final runtime = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((context, _) {
          context.registerTool('duplicate.tool', (_) => null);
          context.registerTool('duplicate.tool', (_) => null);
        }),
      );
      final duplicate = await runtime.activate(
        bundleId: 'bundle.one',
        entry: _entry(permissions: const <String>{'agent.tool'}),
        grantedPermissions: const <String>{'agent.tool'},
      );
      expect(
        duplicate.errorCode,
        PluginHostExtensionErrorCode.duplicateRegistration,
      );
      expect(runtime.snapshot.tools, isEmpty);
      await runtime.dispose();

      final owners = PluginHostExtensionRuntime(
        factoryResolver: (_) => _extension((_, _) {}),
      );
      expect(
        (await owners.activate(bundleId: 'bundle.one', entry: _entry())).ok,
        isTrue,
      );
      expect(
        (await owners.activate(
          bundleId: 'bundle.one',
          entry: _entry(),
        )).errorCode,
        PluginHostExtensionErrorCode.duplicateOwner,
      );
      await owners.dispose();
    });
  });
}
