import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import 'agent_run_models.dart';
import 'agent_usage.dart';

/// Owner-scoped, read-only history for the retired host Agent.
abstract interface class AgentRunHistoryApi {
  Future<AgentRunState> getRun(String runId);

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

/// Read-only client for retired host-Agent run history and recorded usage.
final class AgentApiClient implements AgentRunHistoryApi, AgentUsageApi {
  AgentApiClient(this.connection);

  final HostConnection connection;

  static const _maxJsonBytes = 128 * 1024;
  static const _runsPath = '/api/v1/agent-runs';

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
      throw const FormatException('Agent run history narrowed to another AI');
    }
    return history.runs;
  }

  @override
  Future<AgentUsageReport> readUsage({
    int days = defaultAgentUsageDays,
    String? aiId,
  }) async {
    if (days < minAgentUsageDays || days > maxAgentUsageDays) {
      throw ArgumentError.value(days, 'days', 'Agent usage window is 1..30');
    }
    if (aiId != null && !isValidAgentUsageAiId(aiId)) {
      throw ArgumentError.value(aiId, 'aiId', 'Invalid Agent AI id');
    }
    final response = await connection.requestBoundedObject(
      'GET',
      '/api/v1/agent-usage',
      query: {'days': '$days', 'aiId': ?aiId},
      maxResponseBytes: _maxJsonBytes,
      expectedStatus: 200,
    );
    return AgentUsageReport.fromJson(
      response,
      expectedDays: days,
      expectedAiId: aiId,
    );
  }
}
