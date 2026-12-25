// R3/G7 PR1 controller settings-allowlist wiring tests.
//
// Verifies the runtime enforcement boundary added to OfficialWebController:
//  * the allowlist script is injected after every page load and re-applied
//    idempotently on a second PageFinished while locating, on re-entry and on
//    a page reload while ready;
//  * managed/unknown `/settings/...` routes are refused (both by the injected
//    rules and by the controller's bridge/report backstop) and recorded, while
//    the five allowlisted routes pass;
//  * bridge reports are stale-checked against the current request/page
//    generation and never forwarded to the runtime or page;
//  * with no policy injected the legacy behaviour is unchanged.
//
// Fake runtime/surface only: no real WebView, host HTTP or JS execution. The
// script text is audited for forbidden input/network calls; DOM-level
// behaviour of the private official page remains an unverified private-build
// item (the data attributes are the documented contract).

import 'dart:convert';

import 'package:client_flutter/features/official_agent/official_settings_policy.dart';
import 'package:client_flutter/features/official_agent/official_web_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'official_web_controller_test.dart'
    show FakeRuntime, FakeSurface, ManualScheduler, exp, kTestTimings;

/// Scripts/calls that would simulate input, submit, send or trigger a model /
/// network request. The allowlist script only hides/disables settings entries
/// and refuses navigation, so it must match none of these.
final List<RegExp> _forbidden = <RegExp>[
  RegExp(r'dispatchEvent'),
  RegExp(r'execCommand'),
  RegExp(r'insertText'),
  RegExp(r'ClipboardEvent'),
  RegExp(r'KeyboardEvent'),
  RegExp(r'InputEvent'),
  RegExp(r'keydown|keyup|keypress'),
  RegExp(r'\.click\s*\('),
  RegExp(r'\bsubmit\s*\('),
  RegExp(r'form\.submit'),
  RegExp(r'\bsend\s*\('),
  RegExp(r'fetch\s*\('),
  RegExp(r'XMLHttpRequest'),
  RegExp(r'WebSocket'),
  RegExp(r'localStorage\s*\.\s*setItem'),
  RegExp(r'sessionStorage'),
  RegExp(r'location\s*\.\s*href\s*='),
  RegExp(r'location\s*\.\s*assign'),
  RegExp(r'location\s*\.\s*replace\s*\('),
  RegExp(r'window\s*\.\s*open\s*\('),
  RegExp(r'history\s*\.\s*back\s*\('),
  RegExp(r'history\s*\.\s*go\s*\('),
];

class _PolicyHarness {
  _PolicyHarness({OfficialSettingsPolicy? policy}) {
    runtime = FakeRuntime();
    scheduler = ManualScheduler();
    controller = OfficialWebController(
      runtime: runtime,
      scheduler: scheduler,
      timings: kTestTimings,
      settingsPolicy: policy,
    );
    controller.addListener(() => states.add(controller.state));
    surface = FakeSurface();
    controller.attachSurface(surface);
  }

  late final FakeRuntime runtime;
  late final ManualScheduler scheduler;
  late final OfficialWebController controller;
  late final FakeSurface surface;
  final List<OfficialWebState> states = <OfficialWebState>[];

  List<String> get policyScripts => surface.scripts
      .where((s) => s.contains('__jingyuSettingsPolicyInstalled'))
      .toList();

  Future<void> dispose() async {
    await controller.dispose();
    await runtime.close();
  }

  Future<void> open() async {
    await controller.open(exp());
    await pumpEventQueue();
  }

  Future<void> pageFinished() async {
    surface.pageFinished();
    await pumpEventQueue();
    await pumpEventQueue();
  }

  Future<void> sendCaps(OfficialUiExpectation current) async {
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'capabilities',
      'openSession': true,
      'goBridge': false,
      'requestId': current.requestId,
      'pageGeneration': current.pageGeneration,
    });
    await pumpEventQueue();
    await pumpEventQueue();
  }

  Future<void> sendState(
    OfficialUiExpectation current, {
    required String actualSessionId,
  }) async {
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      'kind': 'state',
      'requestId': current.requestId,
      'pageGeneration': current.pageGeneration,
      'actualSessionId': actualSessionId,
      'sessionGeneration': 1,
      'workspaceReady': true,
      'historyReady': true,
      'observedBoundary': 0,
    });
    await pumpEventQueue();
    await pumpEventQueue();
  }

  Future<void> reachReady() async {
    await open();
    await pageFinished();
    final OfficialUiExpectation current = controller.state.expectation;
    await sendCaps(current);
    await sendState(current, actualSessionId: 's1');
    expect(controller.state.phase, OfficialWebPhase.ready);
  }

  Future<void> sendPolicy(
    Map<String, Object?> fields, {
    String? requestId,
    int? pageGeneration,
    bool withContext = true,
  }) async {
    final OfficialUiExpectation current = controller.state.expectation;
    surface.bridge('JingyuOfficialWebState', <String, Object?>{
      ...fields,
      if (withContext) 'requestId': requestId ?? current.requestId,
      if (withContext) 'pageGeneration': pageGeneration ?? current.pageGeneration,
    });
    await pumpEventQueue();
    await pumpEventQueue();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('allowlist script injection', () {
    test('a page load injects the self-contained allowlist script with the standard policy', () async {
      final h = _PolicyHarness(policy: OfficialSettingsPolicy.standard);
      addTearDown(h.dispose);
      await h.open();
      await h.pageFinished();

      final List<String> scripts = h.policyScripts;
      expect(scripts, hasLength(1));
      final String script = scripts.single;
      expect(script.trimLeft(), startsWith('(function(){'));
      expect(script.trimRight(), endsWith('})();'));

      // Idempotent install + re-apply hooks.
      expect(script, contains('root.__jingyuOfficialSettingsPolicy'));
      expect(script, contains('root.__jingyuSettingsPolicyInstalled !== true'));
      expect(script, contains('root.__jyApplySettingsPolicy'));
      expect(script, contains('root.__jySettingsPolicyObserver'));
      expect(script, contains('MutationObserver'));

      // Hiding/disabling managed entries and blocking managed/unknown routes.
      expect(script, contains('data-settings-id'));
      expect(script, contains('data-settings-entry'));
      expect(script, contains('data-settings-route'));
      expect(script, contains('data-jingyu-settings-blocked'));
      expect(script, contains("report('settingsBlocked'"));
      expect(script, contains("report('settingsApplied'"));
      expect(script, contains('root.history.pushState = function'));
      expect(script, contains('root.history.replaceState = function'));
      expect(script, contains("addEventListener('click', onClick, true)"));
      expect(script, contains('__jyPageContext'));

      // The full policy snapshot is embedded, including all managed groups and
      // the five allowlisted routes.
      final String encoded = jsonEncode(
        OfficialSettingsPolicy.standard.toJson(),
      );
      expect(script, contains(encoded));
      for (final String id in <String>[
        'account.login',
        'account.deviceCredentials',
        'persona.scope',
        'memory.scope',
        'model.credentials',
        'model.budget',
        'model.usage',
        'model.quota',
        'privilege.grants',
        'permission.grants',
        'plugin.install',
        'mcp.connections',
        'cloud.connectors',
      ]) {
        expect(script, contains('"$id"'), reason: id);
      }
      for (final String route in <String>[
        '/settings/appearance',
        '/settings/editor',
        '/settings/sessions',
        '/settings/workspace',
        '/settings/models',
        '/settings/account',
        '/settings/persona',
        '/settings/model-credentials',
        '/settings/permissions',
        '/settings/connectors',
      ]) {
        expect(script, contains('"$route"'), reason: route);
      }
      // Allowed entries are enabled; managed entries hidden/disabled.
      expect(script, contains('"kind":"allowed"'));
      expect(script, contains('"kind":"hidden"'));
      expect(script, contains('"kind":"disabled"'));
      // Never the removed old channel name.
      expect(
        RegExp(r'JingyuOfficialWeb(?!State)').hasMatch(script),
        isFalse,
      );
    });

    test('the allowlist script contains no input, send or network call', () {
      const OfficialWebScripts scripts = OfficialWebScripts();
      final String script = scripts.settingsPolicyScript(
        OfficialSettingsPolicy.standard.toJson(),
      );
      for (final RegExp pattern in _forbidden) {
        expect(
          script.contains(pattern),
          isFalse,
          reason: 'allowlist script matched forbidden ${pattern.pattern}',
        );
      }
      // Policy keys/values embedded as JSON (quotes escaped safely).
      final String hostile = scripts.settingsPolicyScript(
        const <String, Object?>{
          'entries': <Object?>[],
          'routes': <String, Object?>{
            '/settings/x': <String, Object?>{'kind': 'allowed'},
          },
          'note': 'a"b\\c\n</script>',
        },
      );
      expect(hostile, contains(r'a\"b\\c\n'));
      expect(hostile.trimRight(), endsWith('})();'));
    });

    test('a second PageFinished while locating, re-entry and a reload while ready re-apply idempotently', () async {
      final h = _PolicyHarness(policy: OfficialSettingsPolicy.standard);
      addTearDown(h.dispose);
      await h.open();
      await h.pageFinished();
      expect(h.policyScripts, hasLength(1));

      // Another main-frame finish while locating (Go hop / reload) re-injects
      // the bridge + policy script; the script's own install guard prevents
      // duplicate listeners.
      await h.pageFinished();
      expect(h.policyScripts, hasLength(2));
      expect(h.policyScripts[0], h.policyScripts[1]);
      expect(h.controller.state.phase, OfficialWebPhase.locating);

      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendCaps(current);
      await h.sendState(current, actualSessionId: 's1');
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.policyScripts, hasLength(2));

      // A reload of the already-ready page re-applies context, bridge watcher
      // and policy script; the shell stays ready and nothing is re-located.
      final int scriptsBefore = h.surface.scripts.length;
      final int loadsBefore = h.surface.loads.length;
      await h.pageFinished();
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.surface.loads, hasLength(loadsBefore));
      expect(h.policyScripts, hasLength(3));
      final List<String> injected = h.surface.scripts.sublist(scriptsBefore);
      expect(
        injected.any((s) => s.contains('window.__jingyuPage = {')),
        isTrue,
        reason: 'page context must be restored before policy reports',
      );
      expect(
        injected.any((s) => s.contains('window.__jyBridgeWatchInstalled')),
        isTrue,
      );
      expect(
        injected.any((s) => s.contains('__jingyuSettingsPolicyInstalled')),
        isTrue,
      );
    });

    test('re-entry after returning to 鲸言 re-applies the allowlist script', () async {
      final h = _PolicyHarness(policy: OfficialSettingsPolicy.standard);
      addTearDown(h.dispose);
      await h.reachReady();
      expect(h.policyScripts, hasLength(1));

      // Return to 鲸言 (page kept alive), then re-enter the same page.
      await h.controller.returnToJingyan();
      await pumpEventQueue();
      expect(h.controller.state.phase, OfficialWebPhase.returned);
      await h.controller.reenter();
      await pumpEventQueue();
      await pumpEventQueue();
      expect(h.controller.state.phase, OfficialWebPhase.locating);
      expect(h.policyScripts, hasLength(2));
      expect(
        h.policyScripts.last,
        contains('root.__jingyuSettingsPolicyInstalled !== true'),
      );
      // The same page was resumed, not reloaded.
      expect(h.surface.loads, hasLength(1));
      expect(h.surface.resumeCount, 1);
    });
  });

  group('policy bridge reports and route requests', () {
    test('reports are stale-checked, policy-checked, recorded and never forwarded', () async {
      final h = _PolicyHarness(policy: OfficialSettingsPolicy.standard);
      addTearDown(h.dispose);
      await h.reachReady();
      expect(h.controller.state.policyEvents, isEmpty);
      final int scriptsAfterReady = h.surface.scripts.length;
      final int runtimeCallsAfterReady = h.runtime.calls.length;

      // Applied report with current page context is recorded.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsApplied',
        'reason': 'reapply',
      });
      expect(h.controller.state.policyEvents, hasLength(1));
      expect(h.controller.state.policyEvents.single.kind, 'applied');
      expect(h.controller.state.policyEvents.single.reason, 'reapply');

      // Managed route blocked report: recorded; page/runtime untouched.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsBlocked',
        'route': '/settings/account',
        'entryId': 'account.login',
        'reason': 'click',
      });
      expect(h.controller.state.policyEvents, hasLength(2));
      final OfficialWebPolicyEvent blocked =
          h.controller.state.policyEvents.last;
      expect(blocked.kind, 'blocked');
      expect(blocked.route, '/settings/account');
      expect(blocked.entryId, 'account.login');
      expect(blocked.reason, 'click');
      expect(h.controller.state.phase, OfficialWebPhase.ready);
      expect(h.surface.scripts.length, scriptsAfterReady);
      expect(h.runtime.calls.length, runtimeCallsAfterReady);

      // A block report for an allowlisted route is not accepted as evidence.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsBlocked',
        'route': '/settings/appearance',
        'reason': 'click',
      });
      expect(h.controller.state.policyEvents, hasLength(2));

      // A block report with neither route nor entry is ignored.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsBlocked',
        'reason': 'click',
      });
      expect(h.controller.state.policyEvents, hasLength(2));

      // Unknown route is refused (fail closed).
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsBlocked',
        'route': '/settings/unknown',
      });
      expect(h.controller.state.policyEvents, hasLength(3));
      expect(
        h.controller.state.policyEvents.last.route,
        '/settings/unknown',
      );

      // Stale reports (old request id / page generation) are dropped.
      final OfficialUiExpectation current = h.controller.state.expectation;
      await h.sendPolicy(
        <String, Object?>{'kind': 'settingsBlocked', 'route': '/settings/account'},
        requestId: 'stale-request',
      );
      await h.sendPolicy(
        <String, Object?>{'kind': 'settingsBlocked', 'route': '/settings/account'},
        pageGeneration: current.pageGeneration + 7,
      );
      await h.sendPolicy(
        <String, Object?>{'kind': 'settingsApplied'},
        withContext: false,
      );
      expect(h.controller.state.policyEvents, hasLength(3));

      // settingsNavigate: managed and unknown routes are refused at the
      // controller boundary and recorded with source `controller`.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': '/settings/account',
      });
      expect(h.controller.state.policyEvents, hasLength(4));
      expect(h.controller.state.policyEvents.last.kind, 'blocked');
      expect(
        h.controller.state.policyEvents.last.route,
        '/settings/account',
      );
      expect(h.controller.state.policyEvents.last.reason, 'controller');

      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': '/settings/unknown',
      });
      expect(h.controller.state.policyEvents, hasLength(5));

      // Allowlisted routes pass; stale navigate requests are ignored.
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': '/settings/appearance',
      });
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': '/settings/models',
      });
      expect(h.controller.state.policyEvents, hasLength(5));
      await h.sendPolicy(
        <String, Object?>{
          'kind': 'settingsNavigate',
          'route': '/settings/account',
        },
        requestId: 'old-request',
      );
      expect(h.controller.state.policyEvents, hasLength(5));

      expect(h.surface.scripts.length, scriptsAfterReady);
      expect(h.runtime.calls.length, runtimeCallsAfterReady);
    });

    test('with no policy injected the legacy page behaviour is unchanged', () async {
      final h = _PolicyHarness(policy: null);
      addTearDown(h.dispose);
      expect(h.controller.settingsPolicyActive, isFalse);
      await h.reachReady();
      expect(h.policyScripts, isEmpty);
      final int scriptsBefore = h.surface.scripts.length;
      final int runtimeBefore = h.runtime.calls.length;

      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsApplied',
        'reason': 'install',
      });
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsBlocked',
        'route': '/settings/account',
      });
      await h.sendPolicy(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': '/settings/account',
      });
      expect(h.controller.state.policyEvents, isEmpty);
      expect(h.surface.scripts.length, scriptsBefore);
      expect(h.runtime.calls.length, runtimeBefore);

      // Controller-side queries fail closed without a policy.
      expect(
        h.controller.settingsEntryDecision('appearance.theme').kind,
        OfficialSettingsDecisionKind.unknown,
      );
      expect(h.controller.isSettingsRouteAllowed('/settings/appearance'), isFalse);
    });
  });

  group('controller policy queries and script helpers', () {
    test('allowed entries/routes pass; managed and unknown fail closed', () async {
      final h = _PolicyHarness(policy: OfficialSettingsPolicy.standard);
      addTearDown(h.dispose);
      expect(h.controller.settingsPolicyActive, isTrue);

      for (final String id in <String>[
        'appearance.theme',
        'appearance.font',
        'appearance.density',
        'editor.input',
        'session.list',
        'session.switch',
        'session.rename',
        'workspace.approved',
        'model.selection',
      ]) {
        final OfficialSettingsDecision d = h.controller.settingsEntryDecision(id);
        expect(d.allowed, isTrue, reason: id);
        expect(d.kind, OfficialSettingsDecisionKind.allowed, reason: id);
      }
      for (final String id in <String>[
        'account.profile',
        'account.login',
        'account.logout',
        'account.deviceCredentials',
        'persona.scope',
        'persona.edit',
        'memory.scope',
        'model.credentials',
        'model.budget',
        'model.usage',
        'model.quota',
        'privilege.grants',
        'privilege.escalation',
        'permission.grants',
        'plugin.install',
        'mcp.connections',
        'cloud.connectors',
      ]) {
        final OfficialSettingsDecision d = h.controller.settingsEntryDecision(id);
        expect(d.allowed, isFalse, reason: id);
        expect(
          <OfficialSettingsDecisionKind>[
            OfficialSettingsDecisionKind.hidden,
            OfficialSettingsDecisionKind.disabled,
          ],
          contains(d.kind),
          reason: id,
        );
        expect(d.deepLink, isNotNull, reason: id);
      }
      expect(
        h.controller.settingsEntryDecision('no.such.entry').kind,
        OfficialSettingsDecisionKind.unknown,
      );

      for (final String route in <String>[
        '/settings/appearance',
        '/settings/editor',
        '/settings/sessions',
        '/settings/workspace',
        '/settings/models',
        '/settings/appearance/',
      ]) {
        expect(
          h.controller.isSettingsRouteAllowed(route),
          isTrue,
          reason: route,
        );
      }
      for (final String route in <String>[
        '/settings/account',
        '/settings/persona',
        '/settings/model-credentials',
        '/settings/permissions',
        '/settings/connectors',
        '/settings/unknown',
        '/settings',
        'settings/appearance',
        '',
      ]) {
        expect(
          h.controller.isSettingsRouteAllowed(route),
          isFalse,
          reason: route,
        );
      }
    });

    test('settingsRouteIsAllowed / normalizeSettingsRoute are strict and query-aware', () {
      final Map<String, Object?> policyJson =
          OfficialSettingsPolicy.standard.toJson();
      for (final String route in <String>[
        '/settings/appearance',
        '/settings/appearance/',
        '/settings/appearance?tab=theme',
        '/settings/editor#input',
        '/settings/sessions',
        '/settings/workspace',
        '/settings/models',
        'http://127.0.0.1:43210/settings/models',
      ]) {
        expect(
          OfficialWebScripts.settingsRouteIsAllowed(policyJson, route),
          isTrue,
          reason: route,
        );
      }
      for (final String route in <String>[
        '/settings/account',
        '/settings/account/',
        '/settings/persona',
        '/settings/model-credentials',
        '/settings/permissions',
        '/settings/connectors',
        '/settings/unknown',
        '/settings',
        '/settings/',
        'settings/models',
        'account',
        '',
        '   ',
      ]) {
        expect(
          OfficialWebScripts.settingsRouteIsAllowed(policyJson, route),
          isFalse,
          reason: route,
        );
      }

      expect(
        OfficialWebScripts.normalizeSettingsRoute('/settings/appearance/'),
        '/settings/appearance',
      );
      expect(
        OfficialWebScripts.normalizeSettingsRoute(
          ' https://host.example/settings/models?x=1 ',
        ),
        '/settings/models',
      );
      expect(OfficialWebScripts.normalizeSettingsRoute('/'), isNull);
      expect(OfficialWebScripts.normalizeSettingsRoute('/other'), isNull);
      expect(OfficialWebScripts.normalizeSettingsRoute(''), isNull);
      // A malformed policy map fails closed.
      expect(
        OfficialWebScripts.settingsRouteIsAllowed(
          const <String, Object?>{'routes': 'nope'},
          '/settings/appearance',
        ),
        isFalse,
      );
      expect(
        OfficialWebScripts.settingsRouteIsAllowed(
          const <String, Object?>{},
          '/settings/appearance',
        ),
        isFalse,
      );
    });

    test('settings bridge payloads decode strictly and malformed ones are null', () {
      OfficialWebPageMessage? decode(Map<String, Object?> payload) =>
          decodeOfficialWebMessage('JingyuOfficialWebState', jsonEncode(payload));

      final blocked = decode(<String, Object?>{
        'kind': 'settingsBlocked',
        'route': ' /settings/account ',
        'entryId': 'account.login',
        'reason': 'click',
        'requestId': 'req-1',
        'pageGeneration': 2,
      });
      expect(blocked, isA<OfficialWebSettingsPolicyMessage>());
      final OfficialWebSettingsPolicyMessage b =
          blocked! as OfficialWebSettingsPolicyMessage;
      expect(b.blocked, isTrue);
      expect(b.route, '/settings/account');
      expect(b.entryId, 'account.login');
      expect(b.reason, 'click');
      expect(b.requestId, 'req-1');
      expect(b.pageGeneration, 2);

      final applied = decode(<String, Object?>{
        'kind': 'settingsApplied',
        'reason': 'install',
      });
      expect(applied, isA<OfficialWebSettingsPolicyMessage>());
      final OfficialWebSettingsPolicyMessage a =
          applied! as OfficialWebSettingsPolicyMessage;
      expect(a.blocked, isFalse);
      expect(a.route, isNull);

      final navigate = decode(<String, Object?>{
        'kind': 'settingsNavigate',
        'route': ' /settings/models ',
        'requestId': 'req-1',
        'pageGeneration': 3,
      });
      expect(navigate, isA<OfficialWebSettingsNavigateRequest>());
      final n = navigate! as OfficialWebSettingsNavigateRequest;
      expect(n.route, '/settings/models');
      expect(n.requestId, 'req-1');
      expect(n.pageGeneration, 3);

      // Malformed payloads are rejected (not trusted).
      for (final Map<String, Object?> bad in <Map<String, Object?>>[
        <String, Object?>{'kind': 'settingsBlocked', 'route': 12},
        <String, Object?>{'kind': 'settingsBlocked', 'entryId': 7},
        <String, Object?>{
          'kind': 'settingsBlocked',
          'route': '/settings/account',
          'requestId': 5,
        },
        <String, Object?>{
          'kind': 'settingsApplied',
          'pageGeneration': 'two',
        },
        <String, Object?>{'kind': 'settingsNavigate'},
        <String, Object?>{'kind': 'settingsNavigate', 'route': '  '},
        <String, Object?>{
          'kind': 'settingsNavigate',
          'route': '/settings/models',
          'requestId': 4,
        },
        <String, Object?>{
          'kind': 'settingsNavigate',
          'route': '/settings/models',
          'pageGeneration': '2',
        },
      ]) {
        expect(decode(bad), isNull, reason: jsonEncode(bad));
      }
    });
  });

  group('identity-guard result script', () {
    test('is a self-contained IIFE echoing guardId and page context', () {
      const OfficialWebScripts scripts = OfficialWebScripts();
      final String script = scripts.identityGuardResultScript(
        const <String, Object?>{
          'kind': 'identityGuardResult',
          'guardId': 'g-1',
          'operation': 'export',
          'allowed': false,
          'code': 'approval_required',
          'recovery': <Object?>['reapprove'],
        },
      );
      expect(script.trimLeft(), startsWith('(function(){'));
      expect(script.trimRight(), endsWith('})();'));
      expect(script, contains('"guardId":"g-1"'));
      expect(script, contains('"code":"approval_required"'));
      expect(script, contains('window.JingyuOfficialWebState'));
      expect(script, contains('__jyPageContext'));
      expect(script, contains('result.requestId'));
      expect(script, contains('result.pageGeneration'));
      for (final RegExp pattern in _forbidden) {
        expect(
          script.contains(pattern),
          isFalse,
          reason: 'guard-result script matched forbidden ${pattern.pattern}',
        );
      }
    });
  });
}
