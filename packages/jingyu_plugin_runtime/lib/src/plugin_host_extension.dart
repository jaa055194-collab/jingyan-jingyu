/// Trusted, in-process Host extensions for B4.
///
/// A [LoadedPluginEntry] is only metadata. This module deliberately has no API
/// that accepts Dart source, bytecode, package files, or a dynamic module
/// loader. The host must inject a [PluginHostExtensionResolver] that maps an
/// exact bundle/plugin/entry descriptor to an already trusted, compiled Dart
/// extension. Package validation and user permission approval remain upstream
/// responsibilities; activation and every registration recheck those scopes.
///
/// Contributions are owner-scoped and transactional. They reserve their names
/// during activation to prevent conflicts, but stay invisible until `apply`
/// succeeds. Deactivation and failed activation invalidate the context, remove
/// all registrations, and run effects in reverse order. Callback failures and
/// timeouts are isolated and diagnostics contain metadata, never payloads or
/// exception text.
library;

import 'dart:async';
import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart' show PluginRuntime;

import 'plugin_loader.dart';

/// Permission scopes understood by the Host extension boundary.
final class PluginHostExtensionPermission {
  const PluginHostExtensionPermission._();

  static const String service = 'host.service';
  static const String tool = 'agent.tool';
  static const String systemPrompt = 'agent.systemPrompt';
  static const String sessionProjection = 'agent.sessionProjection';
  static const String event = 'agent.event';
  static const String command = 'agent.command';
}

/// Finite resource limits for activation, callbacks, and JSON values.
final class PluginHostExtensionLimits {
  const PluginHostExtensionLimits({
    this.maxJsonBytes = 64 * 1024,
    this.maxJsonDepth = 16,
    this.maxJsonNodes = 512,
    this.maxPromptBytes = 32 * 1024,
    this.maxRegistrationsPerOwner = 64,
    this.maxDiagnostics = 128,
    this.callTimeout = const Duration(seconds: 10),
  }) : assert(maxJsonBytes > 0),
       assert(maxJsonDepth > 0),
       assert(maxJsonNodes > 0),
       assert(maxPromptBytes > 0),
       assert(maxRegistrationsPerOwner > 0),
       assert(maxDiagnostics > 0);

  final int maxJsonBytes;
  final int maxJsonDepth;
  final int maxJsonNodes;
  final int maxPromptBytes;

  /// Includes effects as well as visible contribution registrations.
  final int maxRegistrationsPerOwner;

  /// Oldest diagnostics are discarded once this bound is reached.
  final int maxDiagnostics;

  /// Applies to activation, tools, commands, waterfalls, projections, effects.
  final Duration callTimeout;
}

/// Structured failures; no message field can accidentally carry content.
enum PluginHostExtensionErrorCode {
  inactive,
  unsupportedRuntime,
  missingEntry,
  factoryNotFound,
  duplicateOwner,
  permissionDenied,
  missingDependency,
  invalidInput,
  invalidResult,
  duplicateRegistration,
  activationFailed,
  callbackFailed,
  timeout,
  notFound,
}

/// Diagnostic categories. Payloads and original exception text are discarded.
enum PluginHostExtensionDiagnosticCode {
  activationFailed,
  permissionDenied,
  missingDependency,
  invalidInput,
  invalidResult,
  duplicateRegistration,
  callbackFailed,
  timeout,
  cleanupFailed,
}

/// Exact trusted-entry key passed to the host-provided resolver.
final class PluginHostExtensionDescriptor {
  const PluginHostExtensionDescriptor({
    required this.bundleId,
    required this.pluginId,
    required this.entry,
  });

  final String bundleId;
  final String pluginId;
  final String entry;
}

/// A Host extension activation callback.
typedef PluginHostExtensionApply =
    FutureOr<void> Function(
      PluginHostExtensionContext context,
      Map<String, Object?> config,
    );

/// A compiled extension supplied by trusted host code.
final class PluginHostExtension {
  const PluginHostExtension({
    this.inject = const <String>{},
    required this.apply,
  });

  /// Services that must exist before [apply] starts.
  final Set<String> inject;

  final PluginHostExtensionApply apply;
}

/// Resolves trusted code only. Implementations should use a static host catalog.
typedef PluginHostExtensionResolver =
    PluginHostExtension? Function(PluginHostExtensionDescriptor descriptor);

typedef PluginHostToolHandler =
    FutureOr<Object?> Function(Map<String, Object?> input);
typedef PluginHostCommandHandler =
    FutureOr<Object?> Function(Map<String, Object?> input);
typedef PluginHostWaterfallHandler = FutureOr<Object?> Function(Object? value);
typedef PluginHostSessionProjectionHandler =
    FutureOr<Map<String, Object?>> Function(Map<String, Object?> session);
typedef PluginHostEffect = FutureOr<void> Function();

/// One metadata-only diagnostic. Neither input nor thrown error text is stored.
final class PluginHostExtensionDiagnostic {
  const PluginHostExtensionDiagnostic({
    required this.bundleId,
    required this.pluginId,
    required this.operation,
    required this.name,
    required this.code,
  });

  final String bundleId;
  final String pluginId;
  final String operation;

  /// Tool/event/projection/command name, or an empty string for activation.
  final String name;

  final PluginHostExtensionDiagnosticCode code;

  @override
  String toString() =>
      'PluginHostExtensionDiagnostic(bundleId: $bundleId, '
      'pluginId: $pluginId, operation: $operation, name: $name, '
      'code: ${code.name})';
}

/// Atomic activation outcome.
final class PluginHostExtensionActivationResult {
  const PluginHostExtensionActivationResult._({
    required this.bundleId,
    required this.pluginId,
    required this.errorCode,
  });

  final String bundleId;
  final String pluginId;
  final PluginHostExtensionErrorCode? errorCode;

  bool get ok => errorCode == null;

  @override
  String toString() =>
      'PluginHostExtensionActivationResult(bundleId: $bundleId, '
      'pluginId: $pluginId, errorCode: ${errorCode?.name})';
}

/// Tool/command/waterfall/projection outcome with an immutable JSON value.
final class PluginHostExtensionCallResult {
  const PluginHostExtensionCallResult._({
    required this.value,
    required this.errorCode,
  });

  final Object? value;
  final PluginHostExtensionErrorCode? errorCode;

  bool get ok => errorCode == null;

  @override
  String toString() =>
      'PluginHostExtensionCallResult(ok: $ok, errorCode: ${errorCode?.name})';
}

/// Immutable active-owner metadata.
final class PluginHostExtensionOwnerSnapshot {
  const PluginHostExtensionOwnerSnapshot._({
    required this.bundleId,
    required this.pluginId,
    required this.inject,
    required this.declaredPermissions,
    required this.grantedPermissions,
  });

  final String bundleId;
  final String pluginId;
  final Set<String> inject;
  final Set<String> declaredPermissions;
  final Set<String> grantedPermissions;
}

/// Immutable owner/name metadata shared by registration snapshots.
final class PluginHostExtensionRegistrationSnapshot {
  const PluginHostExtensionRegistrationSnapshot._({
    required this.bundleId,
    required this.pluginId,
    required this.name,
  });

  final String bundleId;
  final String pluginId;
  final String name;
}

/// A registered system prompt. Its text is a contribution, never a diagnostic.
final class PluginHostSystemPromptSnapshot {
  const PluginHostSystemPromptSnapshot._({
    required this.bundleId,
    required this.pluginId,
    required this.name,
    required this.text,
  });

  final String bundleId;
  final String pluginId;
  final String name;
  final String text;
}

/// A point-in-time, deeply immutable view of committed contributions.
final class PluginHostExtensionSnapshot {
  const PluginHostExtensionSnapshot._({
    required this.extensions,
    required this.services,
    required this.tools,
    required this.systemPrompts,
    required this.sessionProjections,
    required this.events,
    required this.commands,
  });

  final List<PluginHostExtensionOwnerSnapshot> extensions;
  final List<PluginHostExtensionRegistrationSnapshot> services;
  final List<PluginHostExtensionRegistrationSnapshot> tools;
  final List<PluginHostSystemPromptSnapshot> systemPrompts;
  final List<PluginHostExtensionRegistrationSnapshot> sessionProjections;
  final List<PluginHostExtensionRegistrationSnapshot> events;
  final List<PluginHostExtensionRegistrationSnapshot> commands;
}

/// Owner-bound capability surface passed to trusted extension code.
final class PluginHostExtensionContext {
  PluginHostExtensionContext._(this._runtime, this._session);

  final PluginHostExtensionRuntime _runtime;
  final _ExtensionSession _session;

  String get bundleId => _session.bundleId;
  String get pluginId => _session.pluginId;

  /// Resolves a declared inject dependency. Undeclared access is denied.
  T inject<T extends Object>(String name) {
    _ensureActive();
    _requirePermission(PluginHostExtensionPermission.service);
    if (!_session.inject.contains(name)) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.permissionDenied,
      );
    }
    return _runtime.service<T>(name);
  }

  void provideService(String name, Object service) {
    _prepareRegistration(PluginHostExtensionPermission.service, name);
    if (_runtime._hasServiceReservation(name)) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.duplicateRegistration,
      );
    }
    _session.services.add(_registration(name, service));
  }

  void registerTool(String name, PluginHostToolHandler handler) {
    _prepareRegistration(PluginHostExtensionPermission.tool, name);
    _requireUnique(name, (session) => session.tools);
    _session.tools.add(_registration(name, handler));
  }

  void registerSystemPrompt(String name, String text) {
    _prepareRegistration(PluginHostExtensionPermission.systemPrompt, name);
    _requireUnique(name, (session) => session.systemPrompts);
    if (text.isEmpty ||
        utf8.encode(text).length > _runtime.limits.maxPromptBytes) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.invalidInput,
      );
    }
    _session.systemPrompts.add(_registration(name, text));
  }

  void registerSessionProjection(
    String name,
    PluginHostSessionProjectionHandler handler,
  ) {
    _prepareRegistration(PluginHostExtensionPermission.sessionProjection, name);
    _requireUnique(name, (session) => session.sessionProjections);
    _session.sessionProjections.add(_registration(name, handler));
  }

  /// Registers one ordered waterfall stage. Multiple owners may use an event.
  void on(String name, PluginHostWaterfallHandler handler) {
    _prepareRegistration(PluginHostExtensionPermission.event, name);
    _session.events.add(_registration(name, handler));
  }

  void registerCommand(String name, PluginHostCommandHandler handler) {
    _prepareRegistration(PluginHostExtensionPermission.command, name);
    _requireUnique(name, (session) => session.commands);
    _session.commands.add(_registration(name, handler));
  }

  /// Registers cleanup. Effects run in reverse order and cannot add new work
  /// after the owner has been invalidated.
  void effect(PluginHostEffect effect) {
    _ensureActive();
    _ensureCapacity();
    _session.effects.add(effect);
  }

  _Registration<T> _registration<T>(String name, T value) =>
      _Registration<T>(_session, name, value, _runtime._nextSequence());

  void _prepareRegistration(String permission, String name) {
    _ensureActive();
    _requirePermission(permission);
    _runtime._validateName(name);
    _ensureCapacity();
  }

  void _requireUnique<T>(
    String name,
    List<_Registration<T>> Function(_ExtensionSession session) select,
  ) {
    if (_runtime._hasRegistration(name, select)) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.duplicateRegistration,
      );
    }
  }

  void _ensureCapacity() {
    if (_session.registrationCount >=
        _runtime.limits.maxRegistrationsPerOwner) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.invalidInput,
      );
    }
  }

  void _requirePermission(String permission) {
    if (!_session.declaredPermissions.contains(permission) ||
        !_session.grantedPermissions.contains(permission)) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.permissionDenied,
      );
    }
  }

  void _ensureActive() {
    if (!_session.active || _runtime._disposed) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.inactive,
      );
    }
  }
}

typedef _OwnerKey = ({String bundleId, String pluginId});

final class _ExtensionSession {
  _ExtensionSession({
    required this.bundleId,
    required this.pluginId,
    required Set<String> inject,
    required Set<String> declaredPermissions,
    required Set<String> grantedPermissions,
  }) : inject = Set<String>.unmodifiable(inject),
       declaredPermissions = Set<String>.unmodifiable(declaredPermissions),
       grantedPermissions = Set<String>.unmodifiable(grantedPermissions);

  final String bundleId;
  final String pluginId;
  final Set<String> inject;
  final Set<String> declaredPermissions;
  final Set<String> grantedPermissions;

  final List<_Registration<Object>> services = <_Registration<Object>>[];
  final List<_Registration<PluginHostToolHandler>> tools =
      <_Registration<PluginHostToolHandler>>[];
  final List<_Registration<String>> systemPrompts = <_Registration<String>>[];
  final List<_Registration<PluginHostSessionProjectionHandler>>
  sessionProjections = <_Registration<PluginHostSessionProjectionHandler>>[];
  final List<_Registration<PluginHostWaterfallHandler>> events =
      <_Registration<PluginHostWaterfallHandler>>[];
  final List<_Registration<PluginHostCommandHandler>> commands =
      <_Registration<PluginHostCommandHandler>>[];
  final List<PluginHostEffect> effects = <PluginHostEffect>[];

  bool active = true;
  bool committed = false;

  int get registrationCount =>
      services.length +
      tools.length +
      systemPrompts.length +
      sessionProjections.length +
      events.length +
      commands.length +
      effects.length;

  bool get visible => active && committed;

  void clearRegistrations() {
    services.clear();
    tools.clear();
    systemPrompts.clear();
    sessionProjections.clear();
    events.clear();
    commands.clear();
  }
}

final class _Registration<T> {
  const _Registration(this.owner, this.name, this.value, this.sequence);

  final _ExtensionSession owner;
  final String name;
  final T value;
  final int sequence;
}

final class _HostExtensionException implements Exception {
  const _HostExtensionException(this.code);

  final PluginHostExtensionErrorCode code;

  @override
  String toString() => 'Host extension rejected: ${code.name}';
}

/// Trusted Host extension registry and lifecycle owner.
final class PluginHostExtensionRuntime {
  PluginHostExtensionRuntime({
    required PluginHostExtensionResolver factoryResolver,
    Map<String, Object> services = const <String, Object>{},
    this.limits = const PluginHostExtensionLimits(),
    void Function(PluginHostExtensionDiagnostic diagnostic)? onDiagnostic,
  }) : _factoryResolver = factoryResolver,
       _hostServices = Map<String, Object>.unmodifiable(services),
       _onDiagnostic = onDiagnostic;

  final PluginHostExtensionResolver _factoryResolver;
  final Map<String, Object> _hostServices;
  final void Function(PluginHostExtensionDiagnostic diagnostic)? _onDiagnostic;

  final PluginHostExtensionLimits limits;
  final Map<_OwnerKey, _ExtensionSession> _sessions =
      <_OwnerKey, _ExtensionSession>{};
  final List<_ExtensionSession> _activeOrder = <_ExtensionSession>[];
  final List<PluginHostExtensionDiagnostic> _diagnostics =
      <PluginHostExtensionDiagnostic>[];

  int _sequence = 0;
  bool _disposed = false;

  List<PluginHostExtensionDiagnostic> get diagnostics =>
      List<PluginHostExtensionDiagnostic>.unmodifiable(_diagnostics);

  PluginHostExtensionSnapshot get snapshot {
    final owners = _activeOrder.where((session) => session.visible).toList();
    return PluginHostExtensionSnapshot._(
      extensions: List<PluginHostExtensionOwnerSnapshot>.unmodifiable(
        owners.map(
          (session) => PluginHostExtensionOwnerSnapshot._(
            bundleId: session.bundleId,
            pluginId: session.pluginId,
            inject: session.inject,
            declaredPermissions: session.declaredPermissions,
            grantedPermissions: session.grantedPermissions,
          ),
        ),
      ),
      services: _metadata(_visible((session) => session.services)),
      tools: _metadata(_visible((session) => session.tools)),
      systemPrompts: List<PluginHostSystemPromptSnapshot>.unmodifiable(
        _visible((session) => session.systemPrompts).map(
          (registration) => PluginHostSystemPromptSnapshot._(
            bundleId: registration.owner.bundleId,
            pluginId: registration.owner.pluginId,
            name: registration.name,
            text: registration.value,
          ),
        ),
      ),
      sessionProjections: _metadata(
        _visible((session) => session.sessionProjections),
      ),
      events: _metadata(_visible((session) => session.events)),
      commands: _metadata(_visible((session) => session.commands)),
    );
  }

  /// Resolves and activates one trusted Dart entry.
  Future<PluginHostExtensionActivationResult> activate({
    required String bundleId,
    required LoadedPluginEntry entry,
    Set<String> grantedPermissions = const <String>{},
    Map<String, Object?> config = const <String, Object?>{},
  }) async {
    final pluginId = entry.id;
    final key = (bundleId: bundleId, pluginId: pluginId);
    if (_disposed) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.inactive,
      );
    }
    if (bundleId.isEmpty || pluginId.isEmpty) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.invalidInput,
      );
    }
    if (_sessions.containsKey(key)) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.duplicateOwner,
      );
    }
    if (entry.runtime != PluginRuntime.dart) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.unsupportedRuntime,
      );
    }
    final entryName = entry.entry;
    if (entryName == null || entryName.isEmpty) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.missingEntry,
      );
    }
    if (!grantedPermissions.containsAll(entry.permissions)) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.permissionDenied,
      );
    }

    final Object? frozenConfig;
    try {
      frozenConfig = _freezeJson(config, limits);
    } on Object {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.invalidInput,
        operation: 'config',
      );
    }

    final PluginHostExtension? extension;
    try {
      extension = _factoryResolver(
        PluginHostExtensionDescriptor(
          bundleId: bundleId,
          pluginId: pluginId,
          entry: entryName,
        ),
      );
    } on Object {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.activationFailed,
      );
    }
    if (extension == null) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.factoryNotFound,
      );
    }

    final injected = Set<String>.unmodifiable(extension.inject);
    if (injected.isNotEmpty &&
        (!entry.permissions.contains(PluginHostExtensionPermission.service) ||
            !grantedPermissions.contains(
              PluginHostExtensionPermission.service,
            ))) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.permissionDenied,
      );
    }
    if (injected.any((name) => _findService(name) == null)) {
      return _rejectActivation(
        bundleId,
        pluginId,
        PluginHostExtensionErrorCode.missingDependency,
      );
    }

    final session = _ExtensionSession(
      bundleId: bundleId,
      pluginId: pluginId,
      inject: injected,
      declaredPermissions: entry.permissions,
      grantedPermissions: grantedPermissions,
    );
    final context = PluginHostExtensionContext._(this, session);
    _sessions[key] = session;
    try {
      await Future<void>.sync(
        () => extension!.apply(context, frozenConfig! as Map<String, Object?>),
      ).timeout(limits.callTimeout);
      if (!session.active || _disposed || !identical(_sessions[key], session)) {
        throw const _HostExtensionException(
          PluginHostExtensionErrorCode.inactive,
        );
      }
      session.committed = true;
      _activeOrder.add(session);
      return PluginHostExtensionActivationResult._(
        bundleId: bundleId,
        pluginId: pluginId,
        errorCode: null,
      );
    } on TimeoutException {
      return _failActivation(session, PluginHostExtensionErrorCode.timeout);
    } on _HostExtensionException catch (error) {
      return _failActivation(session, error.code);
    } on Object {
      return _failActivation(
        session,
        PluginHostExtensionErrorCode.activationFailed,
      );
    }
  }

  /// Invokes a committed tool with bounded, detached JSON input and output.
  Future<PluginHostExtensionCallResult> invokeTool(
    String name,
    Map<String, Object?> input,
  ) => _invokeMapCallback(
    name,
    input,
    _visible((session) => session.tools),
    'tool',
  );

  /// Invokes a committed command with bounded, detached JSON input and output.
  Future<PluginHostExtensionCallResult> runCommand(
    String name,
    Map<String, Object?> input,
  ) => _invokeMapCallback(
    name,
    input,
    _visible((session) => session.commands),
    'command',
  );

  /// Runs ordered event stages. A failed/timed-out stage preserves the last
  /// successful value and does not prevent later stages from running.
  Future<PluginHostExtensionCallResult> emitWaterfall(
    String name,
    Object? input,
  ) async {
    final Object? initial;
    try {
      initial = _freezeJson(input, limits);
    } on Object {
      return _callFailure(PluginHostExtensionErrorCode.invalidInput);
    }
    var current = initial;
    final handlers = _visible(
      (session) => session.events,
    ).where((registration) => registration.name == name).toList();
    for (final registration in handlers) {
      if (!registration.owner.visible) continue;
      final Object? next;
      try {
        next = await Future<Object?>.sync(
          () => registration.value(current),
        ).timeout(limits.callTimeout);
      } on TimeoutException {
        _recordFor(
          registration.owner,
          PluginHostExtensionDiagnosticCode.timeout,
          'event',
          name,
        );
        continue;
      } on Object {
        _recordFor(
          registration.owner,
          PluginHostExtensionDiagnosticCode.callbackFailed,
          'event',
          name,
        );
        continue;
      }
      if (!registration.owner.visible) continue;
      try {
        current = _freezeJson(next, limits);
      } on Object {
        _recordFor(
          registration.owner,
          PluginHostExtensionDiagnosticCode.invalidResult,
          'event',
          name,
        );
      }
    }
    return _callSuccess(current);
  }

  /// Produces `{projectionName: projectionJson}` and skips failed projections.
  Future<PluginHostExtensionCallResult> projectSession(
    Map<String, Object?> session,
  ) async {
    final Object? frozenInput;
    try {
      frozenInput = _freezeJson(session, limits);
    } on Object {
      return _callFailure(PluginHostExtensionErrorCode.invalidInput);
    }
    final inputMap = frozenInput! as Map<String, Object?>;
    final output = <String, Object?>{};
    final projections = _visible((owner) => owner.sessionProjections);
    for (final registration in projections) {
      if (!registration.owner.visible) continue;
      try {
        final projected = await Future<Map<String, Object?>>.sync(
          () => registration.value(inputMap),
        ).timeout(limits.callTimeout);
        if (!registration.owner.visible) continue;
        output[registration.name] = _freezeJson(projected, limits);
      } on TimeoutException {
        _recordFor(
          registration.owner,
          PluginHostExtensionDiagnosticCode.timeout,
          'sessionProjection',
          registration.name,
        );
      } on Object {
        _recordFor(
          registration.owner,
          PluginHostExtensionDiagnosticCode.callbackFailed,
          'sessionProjection',
          registration.name,
        );
      }
    }
    try {
      return _callSuccess(_freezeJson(output, limits));
    } on Object {
      return _callFailure(PluginHostExtensionErrorCode.invalidResult);
    }
  }

  /// Gets a host or committed plugin service. Pending services are invisible.
  T service<T extends Object>(String name) {
    final service = _findService(name);
    if (service == null) throw StateError('Host service is unavailable: $name');
    if (service is! T) throw StateError('Host service has another type: $name');
    return service;
  }

  /// Removes only this owner's contributions and runs all of its effects.
  Future<void> deactivate({
    required String bundleId,
    required String pluginId,
  }) async {
    final key = (bundleId: bundleId, pluginId: pluginId);
    final session = _sessions[key];
    if (session == null) return;
    await _cleanupSession(session);
  }

  /// Invalidates all contexts synchronously and cleans active owners in reverse
  /// activation order. A pending activation cleans itself when it settles.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final session in _sessions.values) {
      session.active = false;
    }
    final active = _activeOrder.reversed.toList();
    for (final session in active) {
      await _cleanupSession(session);
    }
  }

  Future<PluginHostExtensionCallResult> _invokeMapCallback<T>(
    String name,
    Map<String, Object?> input,
    List<_Registration<T>> registrations,
    String operation,
  ) async {
    _Registration<T>? selected;
    for (final registration in registrations) {
      if (registration.name == name) {
        selected = registration;
        break;
      }
    }
    if (selected == null || !selected.owner.visible) {
      return _callFailure(PluginHostExtensionErrorCode.notFound);
    }
    final Object? frozenInput;
    try {
      frozenInput = _freezeJson(input, limits);
    } on Object {
      return _callFailure(PluginHostExtensionErrorCode.invalidInput);
    }

    final Object? result;
    try {
      final callback = selected.value;
      final inputMap = frozenInput! as Map<String, Object?>;
      if (callback is PluginHostToolHandler) {
        result = await Future<Object?>.sync(
          () => callback(inputMap),
        ).timeout(limits.callTimeout);
      } else if (callback is PluginHostCommandHandler) {
        result = await Future<Object?>.sync(
          () => callback(inputMap),
        ).timeout(limits.callTimeout);
      } else {
        return _callFailure(PluginHostExtensionErrorCode.notFound);
      }
    } on TimeoutException {
      _recordFor(
        selected.owner,
        PluginHostExtensionDiagnosticCode.timeout,
        operation,
        name,
      );
      return _callFailure(PluginHostExtensionErrorCode.timeout);
    } on Object {
      _recordFor(
        selected.owner,
        PluginHostExtensionDiagnosticCode.callbackFailed,
        operation,
        name,
      );
      return _callFailure(PluginHostExtensionErrorCode.callbackFailed);
    }
    if (!selected.owner.visible) {
      return _callFailure(PluginHostExtensionErrorCode.inactive);
    }
    try {
      return _callSuccess(_freezeJson(result, limits));
    } on Object {
      return _callFailure(PluginHostExtensionErrorCode.invalidResult);
    }
  }

  Future<PluginHostExtensionActivationResult> _failActivation(
    _ExtensionSession session,
    PluginHostExtensionErrorCode code,
  ) async {
    _recordFor(session, _activationDiagnostic(code), 'activate', '');
    await _cleanupSession(session);
    return PluginHostExtensionActivationResult._(
      bundleId: session.bundleId,
      pluginId: session.pluginId,
      errorCode: code,
    );
  }

  PluginHostExtensionActivationResult _rejectActivation(
    String bundleId,
    String pluginId,
    PluginHostExtensionErrorCode code, {
    String operation = 'activate',
  }) {
    _record(
      PluginHostExtensionDiagnostic(
        bundleId: bundleId,
        pluginId: pluginId,
        operation: operation,
        name: '',
        code: _activationDiagnostic(code),
      ),
    );
    return PluginHostExtensionActivationResult._(
      bundleId: bundleId,
      pluginId: pluginId,
      errorCode: code,
    );
  }

  Future<void> _cleanupSession(_ExtensionSession session) async {
    session.active = false;
    session.committed = false;
    _activeOrder.remove(session);
    final key = (bundleId: session.bundleId, pluginId: session.pluginId);
    if (identical(_sessions[key], session)) _sessions.remove(key);
    session.clearRegistrations();

    final effects = session.effects.reversed.toList();
    session.effects.clear();
    for (final effect in effects) {
      try {
        await Future<void>.sync(effect).timeout(limits.callTimeout);
      } on TimeoutException {
        _recordFor(
          session,
          PluginHostExtensionDiagnosticCode.timeout,
          'effect',
          '',
        );
      } on Object {
        _recordFor(
          session,
          PluginHostExtensionDiagnosticCode.cleanupFailed,
          'effect',
          '',
        );
      }
    }
  }

  Object? _findService(String name) {
    final root = _hostServices[name];
    if (root != null) return root;
    for (final registration in _visible((session) => session.services)) {
      if (registration.name == name) return registration.value;
    }
    return null;
  }

  bool _hasServiceReservation(String name) =>
      _hostServices.containsKey(name) ||
      _hasRegistration(name, (session) => session.services);

  bool _hasRegistration<T>(
    String name,
    List<_Registration<T>> Function(_ExtensionSession session) select,
  ) {
    for (final session in _sessions.values) {
      if (!session.active) continue;
      for (final registration in select(session)) {
        if (registration.name == name) return true;
      }
    }
    return false;
  }

  List<_Registration<T>> _visible<T>(
    List<_Registration<T>> Function(_ExtensionSession session) select,
  ) {
    final result = <_Registration<T>>[
      for (final session in _activeOrder)
        if (session.visible) ...select(session),
    ];
    result.sort((a, b) => a.sequence.compareTo(b.sequence));
    return result;
  }

  List<PluginHostExtensionRegistrationSnapshot> _metadata<T>(
    Iterable<_Registration<T>> registrations,
  ) => List<PluginHostExtensionRegistrationSnapshot>.unmodifiable(
    registrations.map(
      (registration) => PluginHostExtensionRegistrationSnapshot._(
        bundleId: registration.owner.bundleId,
        pluginId: registration.owner.pluginId,
        name: registration.name,
      ),
    ),
  );

  int _nextSequence() => ++_sequence;

  void _validateName(String name) {
    if (name.length > 80 || !_namePattern.hasMatch(name)) {
      throw const _HostExtensionException(
        PluginHostExtensionErrorCode.invalidInput,
      );
    }
  }

  void _recordFor(
    _ExtensionSession session,
    PluginHostExtensionDiagnosticCode code,
    String operation,
    String name,
  ) {
    _record(
      PluginHostExtensionDiagnostic(
        bundleId: session.bundleId,
        pluginId: session.pluginId,
        operation: operation,
        name: name,
        code: code,
      ),
    );
  }

  void _record(PluginHostExtensionDiagnostic diagnostic) {
    if (_diagnostics.length >= limits.maxDiagnostics) {
      _diagnostics.removeAt(0);
    }
    _diagnostics.add(diagnostic);
    try {
      _onDiagnostic?.call(diagnostic);
    } on Object {
      // Diagnostics observers are isolated from the runtime as well.
    }
  }

  static final RegExp _namePattern = RegExp(
    r'^[a-z][a-z0-9]*(?:[._-][a-z0-9]+)*$',
  );
}

PluginHostExtensionDiagnosticCode _activationDiagnostic(
  PluginHostExtensionErrorCode code,
) => switch (code) {
  PluginHostExtensionErrorCode.permissionDenied =>
    PluginHostExtensionDiagnosticCode.permissionDenied,
  PluginHostExtensionErrorCode.missingDependency =>
    PluginHostExtensionDiagnosticCode.missingDependency,
  PluginHostExtensionErrorCode.invalidInput =>
    PluginHostExtensionDiagnosticCode.invalidInput,
  PluginHostExtensionErrorCode.invalidResult =>
    PluginHostExtensionDiagnosticCode.invalidResult,
  PluginHostExtensionErrorCode.duplicateRegistration =>
    PluginHostExtensionDiagnosticCode.duplicateRegistration,
  PluginHostExtensionErrorCode.timeout =>
    PluginHostExtensionDiagnosticCode.timeout,
  _ => PluginHostExtensionDiagnosticCode.activationFailed,
};

PluginHostExtensionCallResult _callSuccess(Object? value) =>
    PluginHostExtensionCallResult._(value: value, errorCode: null);

PluginHostExtensionCallResult _callFailure(PluginHostExtensionErrorCode code) =>
    PluginHostExtensionCallResult._(value: null, errorCode: code);

Object? _freezeJson(Object? value, PluginHostExtensionLimits limits) {
  var nodes = 0;
  Object? freeze(Object? current, int depth) {
    if (depth > limits.maxJsonDepth || ++nodes > limits.maxJsonNodes) {
      throw const FormatException('JSON value exceeds its finite bounds');
    }
    if (current == null || current is String || current is bool) return current;
    if (current is num) {
      if (!current.isFinite) {
        throw const FormatException('JSON numbers must be finite');
      }
      return current;
    }
    if (current is Map) {
      final result = <String, Object?>{};
      for (final entry in current.entries) {
        final key = entry.key;
        if (key is! String) {
          throw const FormatException('JSON object keys must be strings');
        }
        result[key] = freeze(entry.value, depth + 1);
      }
      return Map<String, Object?>.unmodifiable(result);
    }
    if (current is List) {
      return List<Object?>.unmodifiable(
        current.map((item) => freeze(item, depth + 1)),
      );
    }
    throw const FormatException('Value is not JSON');
  }

  final frozen = freeze(value, 0);
  if (utf8.encode(jsonEncode(frozen)).length > limits.maxJsonBytes) {
    throw const FormatException('JSON value exceeds its byte bound');
  }
  return frozen;
}
