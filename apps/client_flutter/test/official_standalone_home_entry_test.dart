import 'package:client_flutter/app/shell_view_model.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'official_web_entry_test.dart' show EntryModel, EntryRig;
import 'official_web_screen_test.dart' show FakeOfficialRuntime;

class LocalOnlyEntryModel extends EntryModel {
  LocalOnlyEntryModel({this.localOwner = 'local-synthetic-owner'})
    : super(account: localOwner);

  final String localOwner;

  @override
  bool get officialLocalOnly => true;

  @override
  String get officialOwnerAccountId => localOwner;
}

OfficialRuntimeStatus standaloneStatus({
  String account = 'local-synthetic-owner',
  int generation = 7,
  int? activeGeneration = 7,
  bool supported = true,
  bool isolated = true,
}) => OfficialRuntimeStatus(
  phase: OfficialRuntimePhase.running,
  desiredEnabled: true,
  account: account,
  generation: generation,
  activeGeneration: activeGeneration,
  installedVersion: 'runtime-1',
  baseUrl: 'http://127.0.0.1:4567/',
  launchToken: 'current-test-launch-token',
  pageOpen: false,
  pageTarget: null,
  error: null,
  exitEvidence: null,
  stopTimedOut: false,
  installProgress: null,
  runningTasks: 0,
  pendingApprovals: 0,
  queuedTasks: 0,
  updatedAtMs: 7000,
  standaloneHomeSupported: supported,
  standaloneHomeDataIsolated: isolated,
);

EntryModel localModel() => LocalOnlyEntryModel()
  ..aiAccounts = const <ShellOwnedAi>[
    ShellOwnedAi(accountId: 'local-ai', displayName: '本机小鲸', disabled: false),
  ];

Future<void> flush() async {
  await pumpEventQueue();
  await pumpEventQueue();
}

void main() {
  group('standalone home entry decision', () {
    test('valid declared local-only capability opens before and without session resolution or binding publish', () async {
      // Break caught: resolving a null session before this decision recreates
      // the reported dead button; calling either host hook fabricates a host path.
      var resolveCalls = 0;
      var publishCalls = 0;
      final rig = EntryRig(
        model: localModel(),
        seedInitialStatus: false,
        sessionTargetResolver: (_) async {
          resolveCalls++;
          return null;
        },
        bindingPublisher: (_, _) async {
          publishCalls++;
          return false;
        },
      );
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      rig.runtime.emit(standaloneStatus());
      await flush();

      await rig.entry.enterOfficialUi();
      await flush();

      expect(resolveCalls, 0);
      expect(publishCalls, 0);
      expect(rig.runtime.openTargets, <String?>[null]);
      expect(
        rig.entry.pageExpectation?.entryMode,
        OfficialWebEntryMode.standaloneHome,
      );
      expect(rig.entry.pageExpectation?.sessionId, isNull);
      expect(rig.entry.pageExpectation?.runtimeGeneration, 7);
    });

    test('hostBound never uses standalone path when capability is present and resolver returns null', () async {
      // Break caught: treating any null resolver result as home permission
      // bypasses all host mapping/persona/authorization behavior.
      var resolveCalls = 0;
      var publishCalls = 0;
      final rig = EntryRig(
        seedInitialStatus: false,
        sessionTargetResolver: (_) async {
          resolveCalls++;
          return null;
        },
        bindingPublisher: (_, _) async {
          publishCalls++;
          return true;
        },
      );
      addTearDown(() async {
        rig.dispose();
        await rig.runtime.close();
      });
      await rig.entry.initialize();
      rig.runtime.emit(standaloneStatus(account: 'owner-1'));
      await flush();

      await rig.entry.enterOfficialUi();
      await flush();

      expect(resolveCalls, 1);
      expect(publishCalls, 0);
      expect(rig.runtime.openTargets, isEmpty);
      expect(rig.entry.overlayPresent, isFalse);
      expect(rig.entry.pageExpectation, isNull);
      expect(rig.entry.errorMessage, '本机会话暂不可用，请稍后重试。');
    });

    test(
      'hostBound network failure cannot switch into standalone mode',
      () async {
        // Break caught: falling back to standalone on a transport error turns a
        // network outage into an authorization bypass.
        var resolveCalls = 0;
        final runtime = FakeOfficialRuntime();
        final rig = EntryRig(
          runtime: runtime,
          seedInitialStatus: false,
          sessionTargetResolver: (_) async {
            resolveCalls++;
            return null;
          },
        );
        addTearDown(() async {
          rig.dispose();
          await rig.runtime.close();
        });
        await rig.entry.initialize();
        rig.runtime.emit(standaloneStatus(account: 'owner-1'));
        runtime.refreshError = const OfficialRuntimeException(
          'network_unavailable',
          'host offline',
        );
        await flush();

        await rig.entry.enterOfficialUi();
        await flush();

        expect(resolveCalls, 1);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.overlayPresent, isFalse);
      },
    );

    test('missing capability or isolation never opens without full session resolution', () async {
      // Break caught: inferring support from a loopback URL, or ignoring the
      // isolation declaration, opens unisolated data without a session driver.
      var resolveCalls = 0;
      final unsupported = EntryRig(
        model: localModel(),
        seedInitialStatus: false,
        sessionTargetResolver: (_) async {
          resolveCalls++;
          return null;
        },
      );
      await unsupported.entry.initialize();
      unsupported.runtime.emit(standaloneStatus(supported: false));
      await flush();
      await unsupported.entry.enterOfficialUi();
      await flush();
      expect(resolveCalls, 1);
      expect(unsupported.runtime.openTargets, isEmpty);
      unsupported.dispose();
      await unsupported.runtime.close();

      resolveCalls = 0;
      final unisolated = EntryRig(
        model: localModel(),
        seedInitialStatus: false,
        sessionTargetResolver: (_) async {
          resolveCalls++;
          return null;
        },
      );
      await unisolated.entry.initialize();
      unisolated.runtime.emit(standaloneStatus(isolated: false));
      await flush();
      await unisolated.entry.enterOfficialUi();
      await flush();
      expect(resolveCalls, 0);
      expect(unisolated.runtime.openTargets, isEmpty);
      expect(unisolated.entry.pageExpectation, isNull);
      unisolated.dispose();
      await unisolated.runtime.close();
    });

    test('owner or active generation mismatch fails closed without resolver fallback', () async {
      // Break caught: accepting the last allocated generation or a different
      // owner's running status can expose a stale/foreign local instance.
      for (final status in <OfficialRuntimeStatus>[
        standaloneStatus(account: 'another-local-owner'),
        standaloneStatus(generation: 8, activeGeneration: 7),
        standaloneStatus(activeGeneration: null),
      ]) {
        var resolveCalls = 0;
        final rig = EntryRig(
          model: localModel(),
          seedInitialStatus: false,
          sessionTargetResolver: (_) async {
            resolveCalls++;
            return null;
          },
        );
        await rig.entry.initialize();
        rig.runtime.emit(status);
        await flush();
        await rig.entry.enterOfficialUi();
        await flush();
        expect(resolveCalls, 0);
        expect(rig.runtime.openTargets, isEmpty);
        expect(rig.entry.pageExpectation, isNull);
        expect(rig.entry.overlayPresent, isFalse);
        rig.dispose();
        await rig.runtime.close();
      }
    });
  });
}
