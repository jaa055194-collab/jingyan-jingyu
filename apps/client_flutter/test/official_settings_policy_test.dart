// R3/G7 PR1 official settings allowlist tests: exactly five allowed
// categories, every managed entry hidden/disabled with a Jingyu deep link,
// no navigation to managed/unknown routes, model selection only inside the
// authorized set, and a machine-readable policy snapshot. Pure Dart; no UI/DOM
// and no network.

import 'package:client_flutter/features/official_agent/official_settings_policy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final policy = OfficialSettingsPolicy.standard;

  group('allowed categories', () {
    test('exactly the five approved categories are reachable', () {
      expect(
        policy.allowedCategories,
        <OfficialSettingsCategory>[
          OfficialSettingsCategory.appearance,
          OfficialSettingsCategory.editorInput,
          OfficialSettingsCategory.sessionNavigation,
          OfficialSettingsCategory.approvedWorkspace,
          OfficialSettingsCategory.modelSelection,
        ],
      );
      expect(policy.allowedCategories, hasLength(5));
      expect(
        policy.allowedCategories.map((category) => category.wire),
        <String>[
          'appearance',
          'editor_input',
          'session_navigation',
          'approved_workspace',
          'model_selection',
        ],
      );
    });

    test('every allowed category has at least one allowed entry', () {
      for (final category in policy.allowedCategories) {
        final entries = policy.entries
            .where((entry) => entry.category == category)
            .toList();
        expect(entries, isNotEmpty, reason: category.wire);
        for (final entry in entries) {
          expect(entry.allowedInOfficialUi, isTrue);
          expect(entry.visibility, OfficialSettingsVisibility.enabled);
          expect(entry.deepLink, isNull);
          expect(entry.managed, isFalse);
          final decision = policy.evaluate(entry.id);
          expect(decision.allowed, isTrue, reason: entry.id);
          expect(decision.kind, OfficialSettingsDecisionKind.allowed);
          expect(decision.category, category);
          expect(policy.isAllowed(entry.id), isTrue);
          expect(policy.isManaged(entry.id), isFalse);
        }
      }
    });

    test('all allowed entries and their routes are navigable', () {
      const allowedRoutes = <String>[
        '/settings/appearance',
        '/settings/editor',
        '/settings/sessions',
        '/settings/workspace',
        '/settings/models',
      ];
      for (final route in allowedRoutes) {
        final decision = policy.evaluateRoute(route);
        expect(decision.allowed, isTrue, reason: route);
        expect(decision.kind, OfficialSettingsDecisionKind.allowed);
        expect(decision.category, isNotNull);
        expect(decision.category!.allowedInOfficialUi, isTrue);
        expect(decision.deepLink, isNull);
        expect(policy.canNavigate(route), isTrue);
        // Trailing slashes normalize to the same route.
        expect(policy.canNavigate('$route/'), isTrue);
      }
      for (final entry in policy.allowedEntries) {
        expect(
          allowedRoutes,
          contains(entry.route),
          reason: 'allowed entry ${entry.id} must use an approved route',
        );
        expect(policy.canNavigate(entry.route), isTrue);
      }
    });

    test('the approved workspace can only be used read/write as a category; no privilege grant entry is allowed', () {
      expect(policy.isAllowed('workspace.approved'), isTrue);
      for (final forbidden in <String>[
        'privilege.grants',
        'privilege.escalation',
        'permission.grants',
        'model.credentials',
        'model.budget',
        'model.usage',
        'model.quota',
        'account.login',
        'account.deviceCredentials',
        'persona.scope',
        'memory.scope',
        'plugin.install',
        'mcp.connections',
        'cloud.connectors',
      ]) {
        expect(policy.isAllowed(forbidden), isFalse, reason: forbidden);
        expect(policy.isManaged(forbidden), isTrue, reason: forbidden);
      }
    });
  });

  group('managed entries', () {
    test('every Jingyu-managed entry is hidden or disabled with a deep link', () {
      expect(policy.managedCategories, hasLength(5));
      expect(policy.managedEntries, isNotEmpty);
      for (final entry in policy.managedEntries) {
        expect(entry.allowedInOfficialUi, isFalse, reason: entry.id);
        expect(entry.managed, isTrue);
        expect(
          entry.visibility,
          isNot(OfficialSettingsVisibility.enabled),
          reason: entry.id,
        );
        expect(entry.deepLink, isNotNull, reason: entry.id);
        expect(
          entry.deepLink!.startsWith('jingyu://settings/'),
          isTrue,
          reason: entry.id,
        );
        final decision = policy.evaluate(entry.id);
        expect(decision.allowed, isFalse, reason: entry.id);
        expect(
          <OfficialSettingsDecisionKind>[
            OfficialSettingsDecisionKind.hidden,
            OfficialSettingsDecisionKind.disabled,
          ],
          contains(decision.kind),
          reason: entry.id,
        );
        expect(decision.known, isTrue);
        expect(decision.category!.managed, isTrue);
        expect(decision.deepLink, entry.deepLink);
        expect(policy.isAllowed(entry.id), isFalse);
        expect(policy.isManaged(entry.id), isTrue);
      }
    });

    test('all managed groups from the design are present and covered', () {
      final requiredIds = <String>[
        // account / login / device credentials
        'account.profile',
        'account.login',
        'account.logout',
        'account.deviceCredentials',
        // persona / memory scope
        'persona.scope',
        'persona.edit',
        'memory.scope',
        // model credentials / budget / usage / quota
        'model.credentials',
        'model.budget',
        'model.usage',
        'model.quota',
        // privilege escalation / permission grants
        'privilege.grants',
        'privilege.escalation',
        'permission.grants',
        // plugins / MCP / cloud connectors
        'plugin.install',
        'mcp.connections',
        'cloud.connectors',
      ];
      for (final id in requiredIds) {
        final decision = policy.evaluate(id);
        expect(decision.known, isTrue, reason: id);
        expect(decision.allowed, isFalse, reason: id);
        expect(policy.isManaged(id), isTrue, reason: id);
        expect(decision.deepLink, isNotNull, reason: id);
      }
    });

    test('managed routes are not navigable and unknown routes/entries fail closed', () {
      for (final route in <String>[
        '/settings/account',
        '/settings/persona',
        '/settings/model-credentials',
        '/settings/permissions',
        '/settings/connectors',
      ]) {
        final decision = policy.evaluateRoute(route);
        expect(decision.allowed, isFalse, reason: route);
        expect(
          <OfficialSettingsDecisionKind>[
            OfficialSettingsDecisionKind.hidden,
            OfficialSettingsDecisionKind.disabled,
          ],
          contains(decision.kind),
          reason: route,
        );
        expect(decision.deepLink, isNotNull, reason: route);
        expect(decision.category!.managed, isTrue);
        expect(policy.canNavigate(route), isFalse, reason: route);
        expect(policy.canNavigate('$route/'), isFalse, reason: route);
      }

      for (final route in <String>[
        '',
        '/settings/unknown',
        '/settings',
        '/',
        '/settings/appearance?tab=theme',
        'settings/appearance',
        '/settings/account/device',
      ]) {
        final decision = policy.evaluateRoute(route);
        expect(decision.allowed, isFalse, reason: route);
        expect(decision.kind, OfficialSettingsDecisionKind.unknown, reason: route);
        expect(policy.canNavigate(route), isFalse, reason: route);
      }

      for (final id in <String>['', 'unknown.entry', 'appearance.THEME']) {
        final decision = policy.evaluate(id);
        expect(decision.allowed, isFalse, reason: id);
        expect(decision.kind, OfficialSettingsDecisionKind.unknown, reason: id);
        expect(decision.known, isFalse, reason: id);
        expect(policy.isAllowed(id), isFalse, reason: id);
        expect(policy.isManaged(id), isFalse, reason: id);
      }
    });

    test('no route mixes an allowed entry with a managed entry', () {
      final byRoute = <String, List<OfficialSettingsEntry>>{};
      for (final entry in policy.entries) {
        byRoute.putIfAbsent(entry.route, () => <OfficialSettingsEntry>[]).add(entry);
      }
      for (final group in byRoute.entries) {
        final allAllowed = group.value.every((entry) => entry.allowedInOfficialUi);
        final allManaged = group.value.every((entry) => entry.managed);
        expect(
          allAllowed || allManaged,
          isTrue,
          reason: 'route ${group.key} mixes allowed and managed entries',
        );
        expect(
          policy.canNavigate(group.key),
          allAllowed,
          reason: group.key,
        );
      }
    });
  });

  group('model selection within authorized models', () {
    test('only an authorized non-empty model id is selectable', () {
      final allowed = policy.evaluateModelSelection(
        modelId: 'qwen2.5-0.5b-q4km',
        authorizedModelIds: <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      expect(allowed.allowed, isTrue);
      expect(allowed.kind, OfficialSettingsModelDecisionKind.allowed);
      expect(allowed.modelId, 'qwen2.5-0.5b-q4km');

      final denied = policy.evaluateModelSelection(
        modelId: 'gpt-5-unauthorized',
        authorizedModelIds: <String>['qwen2.5-0.5b-q4km', 'gpt-4o-mini'],
      );
      expect(denied.allowed, isFalse);
      expect(denied.kind, OfficialSettingsModelDecisionKind.notAuthorized);
      expect(denied.modelId, 'gpt-5-unauthorized');

      final emptyAuthorized = policy.evaluateModelSelection(
        modelId: 'anything',
        authorizedModelIds: const <String>[],
      );
      expect(emptyAuthorized.allowed, isFalse);
      expect(emptyAuthorized.kind, OfficialSettingsModelDecisionKind.notAuthorized);

      final invalid = policy.evaluateModelSelection(
        modelId: '   ',
        authorizedModelIds: <String>['m1'],
      );
      expect(invalid.allowed, isFalse);
      expect(invalid.kind, OfficialSettingsModelDecisionKind.invalidModel);
    });

    test('whitespace is normalized and empty authorized ids never match', () {
      final decision = policy.evaluateModelSelection(
        modelId: '  m1  ',
        authorizedModelIds: <String>[' m1 ', '', '   ', 'm2'],
      );
      expect(decision.allowed, isTrue);
      expect(decision.modelId, 'm1');
      expect(policy.evaluateModelSelection(modelId: '', authorizedModelIds: <String>['']).allowed, isFalse);
    });
  });

  group('bridge snapshot', () {
    test('toJson exposes the five allowed categories, managed entries and route decisions', () {
      final json = policy.toJson();
      expect(json['schemaVersion'], 1);
      expect(
        (json['allowedCategories']! as List<Object?>).cast<String>(),
        <String>[
          'appearance',
          'editor_input',
          'session_navigation',
          'approved_workspace',
          'model_selection',
        ],
      );
      expect(json['managedCategories'], hasLength(5));
      final entries = (json['entries']! as List<Object?>)
          .cast<Map<String, Object?>>();
      expect(entries, hasLength(policy.entries.length));
      final routes = json['routes']! as Map<String, Object?>;
      expect(routes.keys, contains('/settings/appearance'));
      expect(routes.keys, contains('/settings/account'));
      for (final route in routes.keys) {
        final decision = routes[route]! as Map<String, Object?>;
        expect(
          policy.canNavigate(route),
          decision['kind'] == 'allowed',
          reason: route,
        );
        if (policy.canNavigate(route)) {
          expect(decision['deepLink'], isNull, reason: route);
        } else {
          expect(decision['deepLink'], isNotNull, reason: route);
        }
      }
    });
  });
}
