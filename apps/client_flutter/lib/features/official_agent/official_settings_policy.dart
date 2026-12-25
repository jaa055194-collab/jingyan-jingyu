/// R3/G7 PR1 official-settings allowlist (pure policy, no UI/DOM code).
///
/// The official DSH page/settings surface may expose only the five approved
/// categories:
///
///  * appearance (theme, font, density);
///  * editor / input preferences;
///  * session navigation (list, switch, rename within the current scope);
///  * the approved workspace (read/write inside the authorized workspace only);
///  * model selection **within the models already authorized for this AI**.
///
/// Everything Jingyu manages stays hidden or disabled in the official surface
/// and is deep-linked back to the Jingyu settings:
///
///  * account, login, logout, device credentials;
///  * persona, memory scope;
///  * model credentials (BYOK), budget, usage, quota;
///  * privilege escalation / permission grants;
///  * plugin install, MCP / external connections, cloud connectors.
///
/// The policy is a query API consumed by the official web entry / trusted
/// extension. It deliberately contains no DOM selectors or UI copy: enforcing
/// the decision on the official page (hiding/disabling entries, blocking
/// navigation) is the wrapper/controller's job, and the private DOM is not
/// verifiable in this public repository. Unknown entry ids and unknown routes
/// fail closed (never "allow").
library;

/// Categories exposed in the official UI. [allowedInOfficialUi] is false for
/// categories that Jingyu manages itself.
enum OfficialSettingsCategory {
  appearance('appearance', allowedInOfficialUi: true),
  editorInput('editor_input', allowedInOfficialUi: true),
  sessionNavigation('session_navigation', allowedInOfficialUi: true),
  approvedWorkspace('approved_workspace', allowedInOfficialUi: true),
  modelSelection('model_selection', allowedInOfficialUi: true),
  accountCredentials('account_credentials', allowedInOfficialUi: false),
  personaMemory('persona_memory', allowedInOfficialUi: false),
  modelCredentialsBudget(
    'model_credentials_budget',
    allowedInOfficialUi: false,
  ),
  privilegeGrants('privilege_grants', allowedInOfficialUi: false),
  pluginsConnectors('plugins_connectors', allowedInOfficialUi: false);

  const OfficialSettingsCategory(this.wire, {required this.allowedInOfficialUi});

  final String wire;
  final bool allowedInOfficialUi;

  bool get managed => !allowedInOfficialUi;
}

/// How one entry is presented in the official surface. Managed entries are
/// either hidden or disabled (never enabled/navigable).
enum OfficialSettingsVisibility {
  enabled('enabled'),
  hidden('hidden'),
  disabled('disabled');

  const OfficialSettingsVisibility(this.wire);
  final String wire;
}

/// Kind of an allowlist decision.
enum OfficialSettingsDecisionKind {
  allowed('allowed'),
  hidden('hidden'),
  disabled('disabled'),
  unknown('unknown');

  const OfficialSettingsDecisionKind(this.wire);
  final String wire;
}

/// One settings entry in the policy table. Allowed entries are enabled with no
/// deep link; managed entries are hidden/disabled and carry a Jingyu deep
/// link. The policy table constructor enforces this invariant.
final class OfficialSettingsEntry {
  const OfficialSettingsEntry({
    required this.id,
    required this.category,
    required this.route,
    required this.visibility,
    this.deepLink,
  });

  /// Stable entry id, for example `appearance.theme` or `account.login`.
  final String id;
  final OfficialSettingsCategory category;

  /// Official settings route that renders this entry (for example
  /// `/settings/appearance`).
  final String route;
  final OfficialSettingsVisibility visibility;

  /// Jingyu settings deep link for a managed entry; null for allowed entries.
  final String? deepLink;

  bool get allowedInOfficialUi => category.allowedInOfficialUi;
  bool get managed => category.managed;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'category': category.wire,
    'route': route,
    'visibility': visibility.wire,
    if (deepLink != null) 'deepLink': deepLink,
  };
}

/// Result of evaluating one entry id.
final class OfficialSettingsDecision {
  const OfficialSettingsDecision({
    required this.id,
    required this.kind,
    this.category,
    this.deepLink,
  });

  final String id;
  final OfficialSettingsDecisionKind kind;
  final OfficialSettingsCategory? category;
  final String? deepLink;

  bool get allowed => kind == OfficialSettingsDecisionKind.allowed;
  bool get hidden => kind == OfficialSettingsDecisionKind.hidden;
  bool get disabled => kind == OfficialSettingsDecisionKind.disabled;
  bool get known => kind != OfficialSettingsDecisionKind.unknown;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'kind': kind.wire,
    if (category != null) 'category': category!.wire,
    if (deepLink != null) 'deepLink': deepLink,
  };
}

/// Result of evaluating a navigation route.
final class OfficialSettingsRouteDecision {
  const OfficialSettingsRouteDecision({
    required this.route,
    required this.kind,
    this.category,
    this.deepLink,
  });

  final String route;
  final OfficialSettingsDecisionKind kind;
  final OfficialSettingsCategory? category;
  final String? deepLink;

  bool get allowed => kind == OfficialSettingsDecisionKind.allowed;
  bool get denied => !allowed;

  Map<String, Object?> toJson() => <String, Object?>{
    'route': route,
    'kind': kind.wire,
    if (category != null) 'category': category!.wire,
    if (deepLink != null) 'deepLink': deepLink,
  };
}

/// Result of a model-selection check ("within authorized models").
enum OfficialSettingsModelDecisionKind {
  allowed('allowed'),
  notAuthorized('model_not_authorized'),
  invalidModel('invalid_model');

  const OfficialSettingsModelDecisionKind(this.wire);
  final String wire;
}

final class OfficialSettingsModelDecision {
  const OfficialSettingsModelDecision({
    required this.modelId,
    required this.kind,
  });

  final String modelId;
  final OfficialSettingsModelDecisionKind kind;

  bool get allowed => kind == OfficialSettingsModelDecisionKind.allowed;

  Map<String, Object?> toJson() => <String, Object?>{
    'modelId': modelId,
    'kind': kind.wire,
  };
}

/// Allowlist policy table + query API.
final class OfficialSettingsPolicy {
  OfficialSettingsPolicy._(List<OfficialSettingsEntry> entries)
    : entries = List<OfficialSettingsEntry>.unmodifiable(entries),
      _byId = <String, OfficialSettingsEntry>{
        for (final entry in entries) entry.id: entry,
      },
      _byRoute = _groupByRoute(entries) {
    for (final entry in entries) {
      if (entry.allowedInOfficialUi) {
        if (entry.visibility != OfficialSettingsVisibility.enabled ||
            entry.deepLink != null) {
          throw StateError('allowed settings entry is not enabled: ${entry.id}');
        }
      } else if (entry.visibility == OfficialSettingsVisibility.enabled ||
          entry.deepLink == null) {
        throw StateError('managed settings entry is not managed: ${entry.id}');
      }
    }
  }

  static Map<String, List<OfficialSettingsEntry>> _groupByRoute(
    List<OfficialSettingsEntry> entries,
  ) {
    final byRoute = <String, List<OfficialSettingsEntry>>{};
    for (final entry in entries) {
      byRoute.putIfAbsent(entry.route, () => <OfficialSettingsEntry>[]).add(entry);
    }
    return byRoute;
  }

  /// The standard allowlist. Allowed routes are `/settings/appearance`,
  /// `/settings/editor`, `/settings/sessions`, `/settings/workspace` and
  /// `/settings/models`; managed routes are `/settings/account`,
  /// `/settings/persona`, `/settings/model-credentials`, `/settings/permissions`
  /// and `/settings/connectors`.
  static final OfficialSettingsPolicy standard = OfficialSettingsPolicy._(
    _standardEntries,
  );

  static const List<OfficialSettingsEntry> _standardEntries =
      <OfficialSettingsEntry>[
        // ---------------------------------------------------------- allowed
        OfficialSettingsEntry(
          id: 'appearance.theme',
          category: OfficialSettingsCategory.appearance,
          route: '/settings/appearance',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'appearance.font',
          category: OfficialSettingsCategory.appearance,
          route: '/settings/appearance',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'appearance.density',
          category: OfficialSettingsCategory.appearance,
          route: '/settings/appearance',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'editor.input',
          category: OfficialSettingsCategory.editorInput,
          route: '/settings/editor',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'session.list',
          category: OfficialSettingsCategory.sessionNavigation,
          route: '/settings/sessions',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'session.switch',
          category: OfficialSettingsCategory.sessionNavigation,
          route: '/settings/sessions',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'session.rename',
          category: OfficialSettingsCategory.sessionNavigation,
          route: '/settings/sessions',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'workspace.approved',
          category: OfficialSettingsCategory.approvedWorkspace,
          route: '/settings/workspace',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        OfficialSettingsEntry(
          id: 'model.selection',
          category: OfficialSettingsCategory.modelSelection,
          route: '/settings/models',
          visibility: OfficialSettingsVisibility.enabled,
        ),
        // ---------------------------------------------------- managed (hidden)
        OfficialSettingsEntry(
          id: 'account.profile',
          category: OfficialSettingsCategory.accountCredentials,
          route: '/settings/account',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/account',
        ),
        OfficialSettingsEntry(
          id: 'account.login',
          category: OfficialSettingsCategory.accountCredentials,
          route: '/settings/account',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/account',
        ),
        OfficialSettingsEntry(
          id: 'account.logout',
          category: OfficialSettingsCategory.accountCredentials,
          route: '/settings/account',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/account',
        ),
        OfficialSettingsEntry(
          id: 'account.deviceCredentials',
          category: OfficialSettingsCategory.accountCredentials,
          route: '/settings/account',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/account',
        ),
        // --------------------------------------------------- managed (disabled)
        OfficialSettingsEntry(
          id: 'persona.scope',
          category: OfficialSettingsCategory.personaMemory,
          route: '/settings/persona',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/persona',
        ),
        OfficialSettingsEntry(
          id: 'persona.edit',
          category: OfficialSettingsCategory.personaMemory,
          route: '/settings/persona',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/persona',
        ),
        OfficialSettingsEntry(
          id: 'memory.scope',
          category: OfficialSettingsCategory.personaMemory,
          route: '/settings/persona',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/persona',
        ),
        OfficialSettingsEntry(
          id: 'model.credentials',
          category: OfficialSettingsCategory.modelCredentialsBudget,
          route: '/settings/model-credentials',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/model-credentials',
        ),
        OfficialSettingsEntry(
          id: 'model.budget',
          category: OfficialSettingsCategory.modelCredentialsBudget,
          route: '/settings/model-credentials',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/model-credentials',
        ),
        OfficialSettingsEntry(
          id: 'model.usage',
          category: OfficialSettingsCategory.modelCredentialsBudget,
          route: '/settings/model-credentials',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/model-credentials',
        ),
        OfficialSettingsEntry(
          id: 'model.quota',
          category: OfficialSettingsCategory.modelCredentialsBudget,
          route: '/settings/model-credentials',
          visibility: OfficialSettingsVisibility.disabled,
          deepLink: 'jingyu://settings/model-credentials',
        ),
        // ---------------------------------------------------- managed (hidden)
        OfficialSettingsEntry(
          id: 'privilege.grants',
          category: OfficialSettingsCategory.privilegeGrants,
          route: '/settings/permissions',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/permissions',
        ),
        OfficialSettingsEntry(
          id: 'privilege.escalation',
          category: OfficialSettingsCategory.privilegeGrants,
          route: '/settings/permissions',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/permissions',
        ),
        OfficialSettingsEntry(
          id: 'permission.grants',
          category: OfficialSettingsCategory.privilegeGrants,
          route: '/settings/permissions',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/permissions',
        ),
        OfficialSettingsEntry(
          id: 'plugin.install',
          category: OfficialSettingsCategory.pluginsConnectors,
          route: '/settings/connectors',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/connectors',
        ),
        OfficialSettingsEntry(
          id: 'mcp.connections',
          category: OfficialSettingsCategory.pluginsConnectors,
          route: '/settings/connectors',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/connectors',
        ),
        OfficialSettingsEntry(
          id: 'cloud.connectors',
          category: OfficialSettingsCategory.pluginsConnectors,
          route: '/settings/connectors',
          visibility: OfficialSettingsVisibility.hidden,
          deepLink: 'jingyu://settings/connectors',
        ),
      ];

  final List<OfficialSettingsEntry> entries;
  final Map<String, OfficialSettingsEntry> _byId;
  final Map<String, List<OfficialSettingsEntry>> _byRoute;

  /// All allowed entries (the five approved categories).
  List<OfficialSettingsEntry> get allowedEntries =>
      List<OfficialSettingsEntry>.unmodifiable(
        entries.where((entry) => entry.allowedInOfficialUi),
      );

  /// All managed entries (hidden/disabled, deep-linked back to Jingyu).
  List<OfficialSettingsEntry> get managedEntries =>
      List<OfficialSettingsEntry>.unmodifiable(
        entries.where((entry) => entry.managed),
      );

  List<OfficialSettingsCategory> get allowedCategories =>
      OfficialSettingsCategory.values
          .where((category) => category.allowedInOfficialUi)
          .toList(growable: false);

  List<OfficialSettingsCategory> get managedCategories =>
      OfficialSettingsCategory.values
          .where((category) => category.managed)
          .toList(growable: false);

  OfficialSettingsEntry? entryFor(String id) => _byId[id];

  /// Evaluates one entry id. Unknown ids fail closed.
  OfficialSettingsDecision evaluate(String id) {
    final entry = _byId[id];
    if (entry == null) {
      return OfficialSettingsDecision(
        id: id,
        kind: OfficialSettingsDecisionKind.unknown,
      );
    }
    final kind = switch (entry.visibility) {
      OfficialSettingsVisibility.enabled => OfficialSettingsDecisionKind.allowed,
      OfficialSettingsVisibility.hidden => OfficialSettingsDecisionKind.hidden,
      OfficialSettingsVisibility.disabled =>
        OfficialSettingsDecisionKind.disabled,
    };
    return OfficialSettingsDecision(
      id: entry.id,
      kind: kind,
      category: entry.category,
      deepLink: entry.deepLink,
    );
  }

  bool isAllowed(String id) => evaluate(id).allowed;

  /// True only for a known managed entry (unknown ids are not "managed" and
  /// still fail closed through [evaluate]).
  bool isManaged(String id) {
    final kind = evaluate(id).kind;
    return kind == OfficialSettingsDecisionKind.hidden ||
        kind == OfficialSettingsDecisionKind.disabled;
  }

  /// Evaluates navigation to an official settings [route]. A route is allowed
  /// only when every entry on it is allowed; managed and unknown routes fail
  /// closed.
  OfficialSettingsRouteDecision evaluateRoute(String route) {
    final normalized = _normalizeRoute(route);
    final matches = _byRoute[normalized];
    if (matches == null || matches.isEmpty) {
      return OfficialSettingsRouteDecision(
        route: normalized,
        kind: OfficialSettingsDecisionKind.unknown,
      );
    }
    final first = matches.first;
    final kind = switch (first.visibility) {
      OfficialSettingsVisibility.enabled => OfficialSettingsDecisionKind.allowed,
      OfficialSettingsVisibility.hidden => OfficialSettingsDecisionKind.hidden,
      OfficialSettingsVisibility.disabled =>
        OfficialSettingsDecisionKind.disabled,
    };
    return OfficialSettingsRouteDecision(
      route: normalized,
      kind: kind,
      category: first.category,
      deepLink: first.deepLink,
    );
  }

  bool canNavigate(String route) => evaluateRoute(route).allowed;

  /// Model selection is allowed only for a non-empty model id that is already
  /// in the AI's authorized model set; the policy never authorizes a new model.
  OfficialSettingsModelDecision evaluateModelSelection({
    required String modelId,
    required Iterable<String> authorizedModelIds,
  }) {
    final model = modelId.trim();
    if (model.isEmpty) {
      return const OfficialSettingsModelDecision(
        modelId: '',
        kind: OfficialSettingsModelDecisionKind.invalidModel,
      );
    }
    final authorized = authorizedModelIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    if (!authorized.contains(model)) {
      return OfficialSettingsModelDecision(
        modelId: model,
        kind: OfficialSettingsModelDecisionKind.notAuthorized,
      );
    }
    return OfficialSettingsModelDecision(
      modelId: model,
      kind: OfficialSettingsModelDecisionKind.allowed,
    );
  }

  /// Machine-readable snapshot for the trusted extension / web bridge.
  Map<String, Object?> toJson() => <String, Object?>{
    'schemaVersion': 1,
    'allowedCategories': <Object?>[
      for (final category in allowedCategories) category.wire,
    ],
    'managedCategories': <Object?>[
      for (final category in managedCategories) category.wire,
    ],
    'entries': <Object?>[
      for (final entry in entries) entry.toJson(),
    ],
    'routes': <String, Object?>{
      for (final route in _byRoute.keys)
        route: evaluateRoute(route).toJson(),
    },
  };

  static String _normalizeRoute(String route) {
    var value = route.trim();
    while (value.length > 1 && value.endsWith('/')) {
      value = value.substring(0, value.length - 1);
    }
    return value;
  }
}
