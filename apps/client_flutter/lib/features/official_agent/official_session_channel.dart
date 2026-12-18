/// R3/G3b MethodChannel adapter for [OfficialSessionDriver] over
/// `jingyu/official_runtime` (`inspectSession`, `createSeededSession`,
/// `attachSession`, `retireSession`, `appendSeededEvents`).
///
/// The seed travels only as a JSON string inside the private MethodChannel;
/// nothing here logs history, persona text or seed contents. Receipts are
/// decoded strictly and normalized: an unknown/missing reason becomes
/// `runtime_unavailable`, and malformed native payloads or transport errors
/// never produce a fake success.
library;

import 'dart:convert';

import 'package:jingyu_core/official_session.dart';

import 'official_runtime_models.dart';
import 'official_session_driver.dart';

typedef OfficialSessionMethodInvoker =
    Future<Object?> Function(String method, Map<String, Object?>? args);

/// Channel names shared with `OfficialRuntimeClient` and Kotlin.
abstract final class OfficialSessionChannelContract {
  static const String channelName = 'jingyu/official_runtime';
  static const String inspectMethod = 'inspectSession';
  static const String createMethod = 'createSeededSession';
  static const String attachMethod = 'attachSession';
  static const String retireMethod = 'retireSession';
  static const String appendMethod = 'appendSeededEvents';
}

final class OfficialSessionChannelDriver implements OfficialSessionDriver {
  OfficialSessionChannelDriver({required this.invoke});

  final OfficialSessionMethodInvoker invoke;

  static const Set<String> _knownReasons = OfficialSessionDriverReason.all;

  String _reason(Object? raw, {String fallback = OfficialSessionDriverReason.runtimeUnavailable}) {
    if (raw is! String || raw.trim().isEmpty) return fallback;
    final value = raw.trim();
    return _knownReasons.contains(value) ? value : fallback;
  }

  Map<String, Object?> _map(Object? raw, String key) {
    if (raw is! Map) throw FormatException('invalid_field: $key');
    final out = <String, Object?>{};
    for (final entry in raw.entries) {
      if (entry.key is! String) throw FormatException('invalid_field: $key');
      out[entry.key as String] = entry.value;
    }
    return out;
  }

  bool _bool(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value is! bool) throw FormatException('invalid_field: $key');
    return value;
  }

  int? _optInt(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! int || value < 0) throw FormatException('invalid_field: $key');
    return value;
  }

  String? _optString(Map<String, Object?> map, String key) {
    final value = map[key];
    if (value == null) return null;
    if (value is! String) throw FormatException('invalid_field: $key');
    final trimmed = value.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  @override
  Future<OfficialSessionInspection> inspectSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
  }) async {
    try {
      final raw = await invoke(OfficialSessionChannelContract.inspectMethod, <String, Object?>{
        'account': account,
        'sessionId': sessionId,
        'authGeneration': authGeneration,
        'sessionGeneration': sessionGeneration,
      });
      final map = _map(raw, 'inspectSession');
      final exists = _bool(map, 'exists');
      final complete = _bool(map, 'persistedComplete');
      final reason = _optString(map, 'reason');
      return OfficialSessionInspection(
        exists: exists,
        persistedComplete: complete,
        attached: _bool(map, 'attached'),
        workspaceReady: _bool(map, 'workspaceReady'),
        listed: _bool(map, 'listed'),
        followReady: _bool(map, 'followReady'),
        firstScreenReady: _bool(map, 'firstScreenReady'),
        eventCount: _optInt(map, 'eventCount'),
        boundary: _optInt(map, 'boundary'),
        seedDigest: _optString(map, 'seedDigest'),
        errorCode: reason == null ? null : _reason(reason),
      );
    } catch (_) {
      return const OfficialSessionInspection(
        exists: false,
        persistedComplete: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
  }

  @override
  Future<OfficialSessionCreateReceipt> createSeededSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required OfficialHistorySeed seed,
  }) async {
    try {
      final raw = await invoke(OfficialSessionChannelContract.createMethod, <String, Object?>{
        'account': account,
        'sessionId': sessionId,
        'authGeneration': authGeneration,
        'sessionGeneration': sessionGeneration,
        'seedJson': jsonEncode(seed.toJson()),
        'seedDigest': seed.digest,
        'eventCount': seed.events.length,
        'boundary': seed.boundary,
        'aiProfileId': seed.metadata.aiProfileId,
        'aiAccountId': seed.metadata.aiAccountId,
        'importBatchId': seed.metadata.importBatchId,
      });
      final map = _map(raw, 'createSeededSession');
      final accepted = _bool(map, 'accepted');
      final persisted = _bool(map, 'persisted');
      final reason = _optString(map, 'reason');
      return OfficialSessionCreateReceipt(
        accepted: accepted,
        persisted: persisted,
        eventCount: _optInt(map, 'eventCount'),
        boundary: _optInt(map, 'boundary'),
        seedDigest: _optString(map, 'seedDigest'),
        errorCode: accepted
            ? null
            : _reason(reason, fallback: OfficialSessionDriverReason.runtimeUnavailable),
      );
    } catch (_) {
      return const OfficialSessionCreateReceipt(
        accepted: false,
        persisted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
  }

  @override
  Future<OfficialSessionAttachReceipt> attachSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    String? workspaceId,
  }) async {
    try {
      final raw = await invoke(OfficialSessionChannelContract.attachMethod, <String, Object?>{
        'account': account,
        'sessionId': sessionId,
        'authGeneration': authGeneration,
        'sessionGeneration': sessionGeneration,
        'workspaceId': ?workspaceId,
      });
      final map = _map(raw, 'attachSession');
      final accepted = _bool(map, 'accepted');
      final reason = _optString(map, 'reason');
      return OfficialSessionAttachReceipt(
        accepted: accepted,
        workspaceReady: _bool(map, 'workspaceReady'),
        listed: _bool(map, 'listed'),
        followReady: _bool(map, 'followReady'),
        firstScreenReady: _bool(map, 'firstScreenReady'),
        errorCode: accepted
            ? null
            : _reason(reason, fallback: OfficialSessionDriverReason.attachFailed),
      );
    } catch (_) {
      return const OfficialSessionAttachReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
  }

  @override
  Future<OfficialSessionRetireReceipt> retireSession({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required String reason,
  }) async {
    try {
      final raw = await invoke(OfficialSessionChannelContract.retireMethod, <String, Object?>{
        'account': account,
        'sessionId': sessionId,
        'authGeneration': authGeneration,
        'sessionGeneration': sessionGeneration,
        'reason': reason,
      });
      final map = _map(raw, 'retireSession');
      final accepted = _bool(map, 'accepted');
      return OfficialSessionRetireReceipt(
        accepted: accepted,
        errorCode: accepted ? null : _reason(_optString(map, 'reason')),
      );
    } catch (_) {
      return const OfficialSessionRetireReceipt(
        accepted: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
  }

  @override
  Future<OfficialSessionAppendReceipt> appendSeededEvents({
    required String account,
    required String sessionId,
    required int authGeneration,
    required int sessionGeneration,
    required int expectedBoundary,
    required List<OfficialSeedEvent> events,
  }) async {
    try {
      final raw = await invoke(OfficialSessionChannelContract.appendMethod, <String, Object?>{
        'account': account,
        'sessionId': sessionId,
        'authGeneration': authGeneration,
        'sessionGeneration': sessionGeneration,
        'expectedBoundary': expectedBoundary,
        'eventsJson': jsonEncode(<Object?>[for (final event in events) event.toJson()]),
        'eventCount': events.length,
      });
      final map = _map(raw, 'appendSeededEvents');
      final accepted = _bool(map, 'accepted');
      final supported = _bool(map, 'supported');
      return OfficialSessionAppendReceipt(
        accepted: accepted,
        supported: supported,
        boundary: _optInt(map, 'boundary'),
        seedDigest: _optString(map, 'seedDigest'),
        errorCode: accepted ? null : _reason(_optString(map, 'reason')),
      );
    } catch (_) {
      return const OfficialSessionAppendReceipt(
        accepted: false,
        supported: false,
        errorCode: OfficialSessionDriverReason.runtimeUnavailable,
      );
    }
  }
}

/// Builds the channel driver from an [OfficialRuntimeClient]'s invoker. Kept
/// here as a factory so the runtime client can expose it without importing the
/// platform channel elsewhere.
OfficialSessionChannelDriver officialSessionChannelDriverFor(
  Future<Object?> Function(String method, Map<String, Object?>? args) invoke,
) => OfficialSessionChannelDriver(invoke: invoke);

/// Re-export so callers can catch transport failures uniformly.
typedef OfficialSessionRuntimeException = OfficialRuntimeException;
