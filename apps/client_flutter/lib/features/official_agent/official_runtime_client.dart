import 'dart:async';

import 'package:flutter/services.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'official_agent_binding_channel.dart';
import 'official_runtime_models.dart';
import 'official_session_channel.dart';
import 'official_session_driver.dart';
import 'official_turn_driver.dart';

/// Flutter client for the single native official-runtime coordinator.
///
/// Implements the B1 [OfficialService] contract (`setEnabled`, `states`,
/// `openOfficialUi`, `leaveOfficialUi`) on the `jingyu/official_runtime`
/// MethodChannel. Service lifecycle and page routing stay separate: opening or
/// leaving the official UI never starts or stops the engine, and closing the
/// engine always goes through [setEnabled] / [retryStop].
///
/// The native side pushes `onStatus` maps; [statuses] carries the full typed
/// status (phase, exit evidence, task counts, errors) and [states] carries only
/// settled [ServiceReceipt] changes. Call [refresh] once on mount to get the
/// current status without waiting for the next transition.
class OfficialRuntimeClient implements OfficialService {
  OfficialRuntimeClient({MethodChannel? channel, OfficialTurnDriver? turnDriver})
    : _channel = channel ?? const MethodChannel(channelName),
      _turnDriver = turnDriver ?? const UnavailableOfficialTurnDriver() {
    _channel.setMethodCallHandler(_handlePlatformCall);
  }

  static const String channelName = 'jingyu/official_runtime';

  final MethodChannel _channel;
  late final OfficialAgentBindingChannel _agentBindings =
      OfficialAgentBindingChannel(invoke: _invoke);
  late final OfficialSessionDriver _sessionDriver =
      officialSessionChannelDriverFor(_invoke);
  final OfficialTurnDriver _turnDriver;
  final StreamController<OfficialRuntimeStatus> _statuses =
      StreamController<OfficialRuntimeStatus>.broadcast();
  final StreamController<ServiceReceipt> _states =
      StreamController<ServiceReceipt>.broadcast();

  OfficialRuntimeStatus? _lastStatus;
  ServiceReceipt? _lastReceipt;
  bool _disposed = false;

  /// Full typed status stream, including launch info and exit evidence.
  Stream<OfficialRuntimeStatus> get statuses => _statuses.stream;

  @override
  Stream<ServiceReceipt> get states => _states.stream;

  OfficialRuntimeStatus? get lastStatus => _lastStatus;

  /// R3/G3b: native session-import driver over the same `jingyu/official_runtime`
  /// channel (`inspectSession` / `createSeededSession` / `attachSession` /
  /// `retireSession` / `appendSeededEvents`). The private integration injects
  /// the real DSH Host driver; the default fails honestly.
  OfficialSessionDriver get sessionDriver => _sessionDriver;

  /// R3/G4b: committed-turn driver for write-back (read committed turns, look
  /// one up by stable turn key, acknowledge after write-back). The private
  /// integration injects the real DSH implementation through the constructor;
  /// the default is [UnavailableOfficialTurnDriver] and fails honestly with
  /// `runtime_unavailable` — G2 read-only page state is never a substitute.
  OfficialTurnDriver get turnDriver => _turnDriver;

  /// Fetches the current native status and publishes it to [statuses]/[states].
  Future<OfficialRuntimeStatus> refresh() async {
    final raw = await _invoke('status');
    final status = OfficialRuntimeStatus.fromMap(_map(raw, 'status'));
    _emit(status);
    return status;
  }

  /// Persists the desired switch for [account] and resolves when settled.
  ///
  /// Optional [closeMode] is only meaningful for `desired == false`: the default
  /// saves progress before stopping; [OfficialCloseMode.cancelTasks] cancels
  /// in-flight tasks first.
  @override
  Future<ServiceReceipt> setEnabled(
    bool desired,
    String account, {
    OfficialCloseMode closeMode = OfficialCloseMode.saveProgress,
  }) async {
    final raw = await _invoke('setEnabled', <String, Object?>{
      'desired': desired,
      'account': account,
      'closeMode': closeMode.wire,
    });
    return _readReceipt(raw);
  }

  /// Opens the official page route for the running generation; never starts the
  /// engine. Returns `open: false` when no generation is running.
  @override
  Future<OpenUiReceipt> openOfficialUi([String? target]) async {
    final raw = await _invoke(
      'openOfficialUi',
      target == null ? null : <String, Object?>{'target': target},
    );
    return OpenUiReceipt(open: _readOpen(raw, 'openOfficialUi'));
  }

  /// Leaves the page route; the engine, tasks and generation keep running.
  @override
  Future<LeaveUiReceipt> leaveOfficialUi() async {
    final raw = await _invoke('leaveOfficialUi');
    return LeaveUiReceipt(open: _readOpen(raw, 'leaveOfficialUi'));
  }

  /// Retries a stopping request whose exit was not verified within the deadline.
  Future<ServiceReceipt> retryStop() async {
    final raw = await _invoke('retryStop');
    return _readReceipt(raw);
  }

  /// Seals [account]: stops only that account's runtime with cancelTasks;
  /// another account's runtime is untouched.
  Future<ServiceReceipt> revokeAccount(String account) async {
    final raw = await _invoke('revokeAccount', <String, Object?>{
      'account': account,
    });
    return _readReceipt(raw);
  }

  /// R3/G3a: delivers validated agent material (the `jingyu-persona` binding,
  /// whitelist-projected persona prompt, T1 time snapshot and memory-source
  /// annotation) to the running runtime instance and returns the strict
  /// receipt.
  ///
  /// The material is encoded to the wire JSON string and travels only through
  /// this private `MethodChannel`; it is never logged or emitted on [statuses]
  /// / [states]. A malformed or invalid material throws [FormatException]
  /// before any native call. A missing channel surfaces as
  /// [OfficialRuntimeException] with code `runtime_unavailable`; a malformed
  /// native payload (`bad_args`) surfaces as [OfficialRuntimeException] with
  /// code `bad_args`. Engine-state, account, preset, generation and driver
  /// rejections are returned as a receipt with `accepted == false` and a stable
  /// reason code (see [OfficialAgentBindingReason]) — never as a fake success.
  Future<OfficialAgentBindingReceipt> bindAgentMaterial(
    OfficialAgentMaterial material,
  ) => _agentBindings.bindAgentMaterial(material);

  /// R3/G3a: withdraws agent bindings for [account]; when [aiId] is given only
  /// that AI's bindings are revoked (the native side matches `aiProfileId` or
  /// `aiAccountId`). Revocation is idempotent, safe while the engine is not
  /// running, and clears derived credentials even when no private driver is
  /// injected. Returns the strict receipt (echoing [account] and the current
  /// run generation).
  Future<OfficialAgentBindingReceipt> revokeAgentBinding({
    required String account,
    String? aiId,
  }) => _agentBindings.revokeAgentBinding(account: account, aiId: aiId);

  /// DshService "停止操作": stops exactly this phone task; the engine and the
  /// desired switch are untouched.
  Future<bool> stopPhoneTask(int taskId) async {
    final raw = await _invoke('stopPhoneTask', <String, Object?>{'taskId': taskId});
    if (raw is! bool) {
      throw const FormatException('stopPhoneTask must return a boolean');
    }
    return raw;
  }

  /// Lets native report an external state change (exit completed, task counts).
  Future<void> notifyNativeChanged() async {
    await _invoke('notifyNativeChanged');
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _channel.setMethodCallHandler(null);
    await _statuses.close();
    await _states.close();
  }

  Future<Object?> _invoke(String method, [Map<String, Object?>? args]) async {
    try {
      return await _channel.invokeMethod<Object?>(method, args);
    } on PlatformException catch (error) {
      throw OfficialRuntimeException(
        error.code,
        error.message ?? '官方运行时调用失败',
      );
    } on MissingPluginException {
      throw const OfficialRuntimeException(
        'runtime_unavailable',
        '本机官方运行时通道不可用',
      );
    }
  }

  Future<Object?> _handlePlatformCall(MethodCall call) async {
    if (_disposed) return null;
    if (call.method == 'onStatus') {
      try {
        _emit(
          OfficialRuntimeStatus.fromMap(_map(call.arguments, 'onStatus')),
        );
      } on FormatException catch (error, stack) {
        if (!_statuses.isClosed) _statuses.addError(error, stack);
      }
    }
    return null;
  }

  void _emit(OfficialRuntimeStatus status) {
    if (_disposed) return;
    _lastStatus = status;
    if (!_statuses.isClosed) _statuses.add(status);
    final receipt = status.receipt;
    final previous = _lastReceipt;
    if (previous == null ||
        previous.generation != receipt.generation ||
        previous.enabled != receipt.enabled) {
      _lastReceipt = receipt;
      if (!_states.isClosed) _states.add(receipt);
    }
  }

  ServiceReceipt _readReceipt(Object? raw) {
    final map = _map(raw, 'receipt');
    final generation = map['generation'];
    final enabled = map['enabled'];
    if (generation is! int || enabled is! bool) {
      throw const FormatException('receipt must carry int generation and bool enabled');
    }
    return ServiceReceipt(generation: generation, enabled: enabled);
  }

  bool _readOpen(Object? raw, String method) {
    final map = _map(raw, method);
    final open = map['open'];
    if (open is! bool) throw FormatException('$method must return bool open');
    return open;
  }

  Map<String, Object?> _map(Object? value, String name) {
    if (value is! Map) throw FormatException('$name must be an object');
    final result = <String, Object?>{};
    for (final entry in value.entries) {
      final key = entry.key;
      if (key is! String) throw FormatException('$name keys must be strings');
      result[key] = entry.value;
    }
    return result;
  }
}
