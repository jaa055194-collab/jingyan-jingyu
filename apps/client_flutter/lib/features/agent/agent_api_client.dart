import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import 'agent_policy.dart';
import 'agent_run_models.dart';

abstract interface class AgentRunsApi {
  Future<AgentRunState> getRun(String runId);

  Stream<AgentRunEvent> events(String runId, {required int after});

  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  );

  Future<void> cancelRun(String runId);

  Future<void> steer(String runId, String text);
}

abstract interface class AgentPolicyApi {
  Future<AgentPolicySnapshot> getPolicy(String aiId);

  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy);
}

final class AgentPolicySnapshot {
  const AgentPolicySnapshot({
    required this.aiId,
    required this.revision,
    required this.policy,
  });

  final String aiId;
  final int revision;
  final AgentPolicy policy;

  factory AgentPolicySnapshot.fromJson(
    Map<String, Object?> json, {
    required String expectedAiId,
  }) {
    validateId(expectedAiId, kind: 'ai');
    final policy = AgentPolicy.fromJson(json);
    return AgentPolicySnapshot(
      aiId: expectedAiId,
      revision: policy.revision,
      policy: policy,
    );
  }
}

/// Typed client for the host-owned complete-Agent protocol.
///
/// Runs live on the host. [events] is only a subscription: cancelling its
/// subscription closes the SSE response and never calls [cancelRun]. A caller
/// reconnects with the last applied sequence number in `after`.
final class AgentApiClient implements AgentRunsApi, AgentPolicyApi {
  AgentApiClient(this.connection);

  final HostConnection connection;

  static const _maxJsonBytes = 128 * 1024;

  static String _id(String value, String kind) => validateId(value, kind: kind);

  @override
  Future<AgentRunState> getRun(String runId) async {
    final id = _id(runId, 'run');
    final response = await connection.requestBoundedObject(
      'GET',
      '/api/v1/agent-runs/$id',
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    final state = AgentRunState.fromJson(response);
    if (state.runId != id) throw const FormatException('Agent run id mismatch');
    return state;
  }

  @override
  Stream<AgentRunEvent> events(String runId, {required int after}) async* {
    final id = _id(runId, 'run');
    if (after < 0) throw ArgumentError.value(after, 'after');
    final text = await connection.openTextEventStream(
      '/api/v1/agent-runs/$id/events',
      query: {'after': '$after'},
    );
    var previous = after;
    final data = <String>[];

    AgentRunEvent decode() {
      if (data.isEmpty) throw const FormatException('Empty SSE event');
      final raw = jsonDecode(data.join('\n'));
      if (raw is! Map || raw.keys.any((key) => key is! String)) {
        throw const FormatException('Agent event is invalid');
      }
      final event = AgentRunEvent.fromJson(raw.cast<String, Object?>());
      if (event.runId != id || event.seq <= previous) {
        throw const FormatException('Agent event cursor is invalid');
      }
      previous = event.seq;
      return event;
    }

    await for (final line in text.transform(const LineSplitter())) {
      if (line.isEmpty) {
        if (data.isNotEmpty) {
          final event = decode();
          data.clear();
          yield event;
        }
        continue;
      }
      if (line.startsWith(':')) continue;
      if (line == 'data') {
        data.add('');
      } else if (line.startsWith('data:')) {
        final value = line.substring(5);
        data.add(value.startsWith(' ') ? value.substring(1) : value);
      }
    }
    if (data.isNotEmpty) yield decode();
  }

  @override
  Future<void> resolveApproval(
    String runId,
    String approvalId,
    AgentApprovalDecision decision,
  ) async {
    final run = _id(runId, 'run');
    final approval = _id(approvalId, 'approval');
    await connection.request(
      'POST',
      '/api/v1/agent-runs/$run/approvals/$approval',
      body: {'decision': decision.name},
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  @override
  Future<void> cancelRun(String runId) async {
    final run = _id(runId, 'run');
    await connection.request(
      'POST',
      '/api/v1/agent-runs/$run/cancel',
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  @override
  Future<void> steer(String runId, String text) async {
    final run = _id(runId, 'run');
    final value = text.trim();
    if (value.isEmpty || value.length > 4096) {
      throw ArgumentError.value(
        text,
        'text',
        'Steering text is empty or too long',
      );
    }
    // P1 wire-protocol companion to the listed run-control routes. The host
    // must acknowledge this command; no local "sent" state is fabricated.
    await connection.request(
      'POST',
      '/api/v1/agent-runs/$run/steer',
      body: {'text': value},
      retryAuthentication: false,
      allowEmptySuccess: true,
    );
  }

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async {
    final id = _id(aiId, 'ai');
    final response = await connection.requestBoundedObject(
      'GET',
      '/api/v1/ai-profiles/$id/agent-policy',
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    return AgentPolicySnapshot.fromJson(response, expectedAiId: id);
  }

  @override
  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy) async {
    final id = _id(aiId, 'ai');
    final response = await connection.requestBoundedObject(
      'PUT',
      '/api/v1/ai-profiles/$id/agent-policy',
      body: {...policy.toJson(), 'expectedRevision': policy.revision},
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    return AgentPolicySnapshot.fromJson(response, expectedAiId: id);
  }
}
