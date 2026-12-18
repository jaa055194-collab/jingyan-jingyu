/// R3/G3c official Agent model binding: the selected model route + authorized
/// `(providerId, modelId)` pairs evaluated against the G3a local ledger.
///
/// Pure Dart (no Flutter / platform imports). The binding is an immutable
/// snapshot: [authGeneration] comes from the active G3a ledger binding and
/// [modelRevision] from the selected [AgentModelRoute]. A stale generation or
/// revision must be rejected before any model request and before any result is
/// reported as success.
library;

import 'package:jingyu_core/agent_model.dart';

import 'official_local_material.dart';

/// Why a model binding is (not) usable.
enum OfficialModelBindingState {
  /// No model selected yet, or the scope has no explicit authorization.
  pendingSelection,

  /// The selected route is authorized by the current scope and bound.
  ready,

  /// The selected route is not authorized, the binding is inactive/revoked,
  /// or the scope is malformed.
  denied,

  /// The selected route is authorized but cannot serve the requested kind of
  /// turn (for example a text-only model asked for tool calls).
  unsupported,
}

/// Machine-readable reasons attached to a non-ready binding.
abstract final class OfficialModelBindingReason {
  static const String noModelSelected = 'no_model_selected';
  static const String noAuthorization = 'no_authorization';
  static const String modelNotAuthorized = 'model_not_authorized';
  static const String bindingInactive = 'binding_inactive';
  static const String revoked = 'revoked';
  static const String modelUnsupported = 'model_unsupported';
}

/// Immutable view of the model binding for one `(owner, AI)` pair.
final class OfficialModelBinding {
  OfficialModelBinding({
    required this.ownerAccountId,
    required this.aiAccountId,
    required this.aiProfileId,
    required this.authGeneration,
    required this.scope,
    required this.route,
    required this.state,
    this.reason,
  }) {
    if (state == OfficialModelBindingState.ready &&
        (route == null ||
            authGeneration < 1 ||
            !agentModelScopeAuthorizes(scope, route!))) {
      throw const FormatException('invalid ready model binding');
    }
    if (state == OfficialModelBindingState.ready && reason != null) {
      throw const FormatException('ready model binding cannot have a reason');
    }
    if (state != OfficialModelBindingState.ready && reason == null) {
      throw const FormatException('unready model binding needs a reason');
    }
  }

  final String ownerAccountId;
  final String aiAccountId;
  final String aiProfileId;

  /// G3a ledger authorization generation; 0 when no active binding exists.
  final int authGeneration;

  /// Normalized authorized `(providerId, modelId)` pairs.
  final AgentModelScope scope;

  /// Currently selected route; null while selection is pending.
  final AgentModelRoute? route;

  final OfficialModelBindingState state;
  final String? reason;

  bool get isReady => state == OfficialModelBindingState.ready;

  bool get isPending => state == OfficialModelBindingState.pendingSelection;

  /// Monotonic selected-model revision; 0 when no route is selected.
  int get modelRevision => route?.modelRevision ?? 0;

  /// Evaluates the binding from a local profile and the active ledger binding.
  ///
  /// [authGeneration] is 0 and [bindingActive] is false when the ledger has no
  /// active binding for this AI. [inactiveReason] lets the caller distinguish a
  /// revoked binding from one that merely needs a new sync.
  static OfficialModelBinding evaluate({
    required LocalAgentProfile profile,
    required int authGeneration,
    required bool bindingActive,
    String? inactiveReason,
  }) {
    final scope = agentModelScopeForLocal(profile.modelScope);
    final selected = profile.modelScope?.selected;
    OfficialModelBinding result({
      required OfficialModelBindingState state,
      required String reason,
    }) => OfficialModelBinding(
      ownerAccountId: profile.ownerAccountId,
      aiAccountId: profile.aiAccountId,
      aiProfileId: profile.aiProfileId,
      authGeneration: bindingActive ? authGeneration : 0,
      scope: scope,
      route: selected,
      state: state,
      reason: reason,
    );

    if (selected == null) {
      return result(
        state: OfficialModelBindingState.pendingSelection,
        reason: agentModelScopeHasExplicitAuthorization(scope)
            ? OfficialModelBindingReason.noModelSelected
            : OfficialModelBindingReason.noAuthorization,
      );
    }
    if (!agentModelScopeHasExplicitAuthorization(scope)) {
      return result(
        state: OfficialModelBindingState.denied,
        reason: OfficialModelBindingReason.noAuthorization,
      );
    }
    if (!agentModelScopeAuthorizes(scope, selected)) {
      return result(
        state: OfficialModelBindingState.denied,
        reason: OfficialModelBindingReason.modelNotAuthorized,
      );
    }
    if (!selected.capabilities.text) {
      return result(
        state: OfficialModelBindingState.unsupported,
        reason: OfficialModelBindingReason.modelUnsupported,
      );
    }
    if (!bindingActive || authGeneration < 1) {
      return result(
        state: OfficialModelBindingState.denied,
        reason: inactiveReason ?? OfficialModelBindingReason.bindingInactive,
      );
    }
    return OfficialModelBinding(
      ownerAccountId: profile.ownerAccountId,
      aiAccountId: profile.aiAccountId,
      aiProfileId: profile.aiProfileId,
      authGeneration: authGeneration,
      scope: scope,
      route: selected,
      state: OfficialModelBindingState.ready,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'ownerAccountId': ownerAccountId,
    'aiAccountId': aiAccountId,
    'aiProfileId': aiProfileId,
    'authGeneration': authGeneration,
    'modelScope': scope.toJson(),
    if (route != null) 'route': route!.toJson(),
    'state': state.name,
    if (reason != null) 'reason': reason,
  };

  @override
  String toString() =>
      'OfficialModelBinding(${state.name}${reason == null ? '' : ':$reason'}, '
      'auth: $authGeneration, '
      'route: ${route == null ? 'none' : '${route!.backend.wire}:${route!.providerId}/${route!.modelId}@${route!.modelRevision}'})';
}

/// Resolved BYOK endpoint + credential. The [apiKey] lives only in memory and
/// is never logged, stored in binding records or included in errors.
final class OfficialModelCredential {
  OfficialModelCredential({required this.endpoint, required this.apiKey}) {
    if (apiKey.isEmpty ||
        apiKey.length > 4096 ||
        apiKey.codeUnits.any((unit) => unit < 0x21 || unit > 0x7e) ||
        endpoint.scheme != 'https' ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasQuery ||
        endpoint.hasFragment) {
      throw const FormatException('invalid model credential');
    }
  }

  final Uri endpoint;
  final String apiKey;

  @override
  String toString() => 'OfficialModelCredential(<redacted>)';
}

/// Resolves the controlled [AgentModelRoute.credentialRef] into the in-memory
/// BYOK endpoint/credential. A null result means the referenced configuration
/// is unavailable; the router then fails explicitly and never falls back to
/// another provider or to the cloud host.
abstract interface class OfficialModelCredentialResolver {
  Future<OfficialModelCredential?> resolve(AgentModelRoute route);
}

/// Default resolver for builds without a configured credential store: BYOK
/// routes report `credential_unavailable`.
final class UnavailableOfficialModelCredentialResolver
    implements OfficialModelCredentialResolver {
  const UnavailableOfficialModelCredentialResolver();

  @override
  Future<OfficialModelCredential?> resolve(AgentModelRoute route) async => null;
}
