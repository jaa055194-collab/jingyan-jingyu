import 'dart:async';
import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import 'agent_policy.dart';
import 'agent_run_models.dart';
import 'agent_usage.dart';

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

/// The owner-scoped, read-only Agent run history surface.
///
/// The host bounds a page to [AgentRunSummary.minLimit]..[AgentRunSummary.maxLimit]
/// rows and returns metadata only: a row never contains message text, tool
/// arguments or event payloads. Detail reads and run control stay on the same
/// [AgentRunsApi] the live timeline already uses.
abstract interface class AgentRunHistoryApi implements AgentRunsApi {
  /// The newest-first page, optionally narrowed to one AI profile.
  ///
  /// [limit] outside 1..50 is a caller bug and throws [ArgumentError] before any
  /// request is sent: silently clamping would hide it and page differently than
  /// the caller asked.
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  });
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
final class AgentApiClient
    implements AgentRunHistoryApi, AgentPolicyApi, AgentUsageApi {
  AgentApiClient(this.connection);

  final HostConnection connection;

  static const _maxJsonBytes = 128 * 1024;
  static const _additiveQuery = {'caps': 'additive'};
  static const _writeQuery = {'caps': 'additive-write'};
  static const _runsPath = '/api/v1/agent-runs';

  static AgentPolicySnapshot _parsePolicy(
    Map<String, Object?> response,
    String aiId, {
    required AgentPolicyProjection expected,
  }) {
    final snapshot = AgentPolicySnapshot.fromJson(response, expectedAiId: aiId);
    // A 200 whose projection does not match the opt-in the request carried is
    // a protocol error, never a reason to retry with a narrower projection.
    if (snapshot.policy.projection != expected) {
      throw const FormatException('Unexpected Agent policy projection');
    }
    return snapshot;
  }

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
  Future<List<AgentRunSummary>> listRuns({
    int limit = AgentRunSummary.defaultLimit,
    String? aiId,
  }) async {
    if (limit < AgentRunSummary.minLimit || limit > AgentRunSummary.maxLimit) {
      throw ArgumentError.value(
        limit,
        'limit',
        'Agent run history limit must be 1..50',
      );
    }
    final id = aiId == null ? null : _id(aiId, 'ai');
    final response = await connection.requestBoundedObject(
      'GET',
      _runsPath,
      query: {'limit': '$limit', 'aiId': ?id},
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    final history = AgentRunHistoryPage.fromJson(response);
    if (id != null && history.runs.any((run) => run.aiId != id)) {
      // The host owns the filter. A row from another AI means this response
      // does not answer this request, so it is a protocol error rather than a
      // row the UI quietly drops.
      throw const FormatException('Agent run history narrowed to another AI');
    }
    return history.runs;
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
  Future<AgentUsageReport> readUsage({
    int days = defaultAgentUsageDays,
    String? aiId,
  }) async {
    // Caller-supplied window and scope are validated before the request, so an
    // out-of-range value is a programming error rather than a host outcome.
    if (days < minAgentUsageDays || days > maxAgentUsageDays) {
      throw ArgumentError.value(days, 'days', 'Agent usage window is 1..30');
    }
    if (aiId != null && !isValidAgentUsageAiId(aiId)) {
      throw ArgumentError.value(aiId, 'aiId', 'Invalid Agent AI id');
    }
    // One read-only GET: no retry loop, no owner selector and no estimate. The
    // owner scope comes from the authenticated principal on the host side.
    final response = await connection.requestBoundedObject(
      'GET',
      '/api/v1/agent-usage',
      query: {'days': '$days', if (aiId != null) 'aiId': aiId},
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    return AgentUsageReport.fromJson(
      response,
      expectedDays: days,
      expectedAiId: aiId,
    );
  }

  @override
  Future<AgentPolicySnapshot> getPolicy(String aiId) async {
    final id = _id(aiId, 'ai');
    final path = '/api/v1/ai-profiles/$id/agent-policy';

    Future<AgentPolicySnapshot> read(
      Map<String, String>? query,
      AgentPolicyProjection projection,
    ) async {
      final response = await connection.requestBoundedObject(
        'GET',
        path,
        query: query,
        maxResponseBytes: _maxJsonBytes,
        expectedStatus: 200,
      );
      return _parsePolicy(response, id, expected: projection);
    }

    // Opt in to the widest projection this client understands, then fall back
    // one published step at a time. A fallback happens ONLY for the exact
    // opt-in the host rejected with 400 invalid argument: a 500, a parse error
    // or a projection mismatch on a 200 surfaces unchanged. A PUT is never
    // retried or downgraded anywhere.
    try {
      return await read(_writeQuery, AgentPolicyProjection.additiveWrite);
    } on HostRequestException catch (error) {
      if (error.failure.code != FailureCode.invalidArgument) rethrow;
    }
    try {
      return await read(_additiveQuery, AgentPolicyProjection.additive);
    } on HostRequestException catch (error) {
      if (error.failure.code != FailureCode.invalidArgument) rethrow;
    }
    return read(null, AgentPolicyProjection.v1);
  }

  @override
  Future<AgentPolicySnapshot> putPolicy(String aiId, AgentPolicy policy) async {
    final id = _id(aiId, 'ai');
    // The wire format follows the snapshot the draft came from: a write
    // snapshot saves all 24 bits, an extended snapshot all nine additive bits,
    // a v1 snapshot the legacy closed body. A failed or ambiguous PUT
    // propagates as-is: it is never retried, narrowed or downgraded, because a
    // write may already have been applied when its response failed.
    final projection = policy.projection;
    final (query, body) = switch (projection) {
      AgentPolicyProjection.additiveWrite => (_writeQuery, policy.toWriteJson()),
      AgentPolicyProjection.additive => (_additiveQuery, policy.toExtendedJson()),
      AgentPolicyProjection.v1 => (null, policy.toJson()),
    };
    final response = await connection.requestBoundedObject(
      'PUT',
      '/api/v1/ai-profiles/$id/agent-policy',
      body: {...body, 'expectedRevision': policy.revision},
      query: query,
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    return _parsePolicy(response, id, expected: projection);
  }
}
