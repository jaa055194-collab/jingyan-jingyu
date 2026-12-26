import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> row({
  String runId = 'run-1',
  String status = 'completed',
  String createdAt = '2026-12-20T09:30:00Z',
  String updatedAt = '2026-12-20T09:31:00Z',
  Object? completedAt = '2026-12-20T09:31:00Z',
  Object? errorCode,
  Object? finalMessageId,
  Object? toolsExecuted = 2,
  Object? policyRevision = 3,
}) => {
  'runId': runId,
  'aiId': 'ai-1',
  'conversationId': 'conv-1',
  'status': status,
  'policyRevision': policyRevision,
  'toolsExecuted': toolsExecuted,
  'createdAt': createdAt,
  'updatedAt': updatedAt,
  'completedAt': completedAt,
  'errorCode': errorCode,
  'finalMessageId': finalMessageId,
};

void main() {
  group('retired Agent run history models', () {
    test('parses a metadata-only row and marks terminal statuses', () {
      final summary = AgentRunSummary.fromJson(row(finalMessageId: 'message-1'));
      expect(summary.runId, 'run-1');
      expect(summary.aiId, 'ai-1');
      expect(summary.conversationId, 'conv-1');
      expect(summary.status, AgentRunStatus.completed);
      expect(summary.isTerminal, isTrue);
      expect(summary.toolsExecuted, 2);
      expect(summary.finalMessageId, 'message-1');
      expect(AgentRunStatus.running.isTerminal, isFalse);
      expect(AgentRunStatus.awaitingApproval.isTerminal, isFalse);
    });

    test('rejects malformed rows instead of rendering half-trusted data', () {
      for (final invalid in <Map<String, Object?>>[
        row(status: 'unknown'),
        row(createdAt: '2026-12-20T09:30:00+08:00'),
        row(toolsExecuted: -1),
        row(policyRevision: -1),
        row(runId: 'bad id'),
        row(errorCode: ''),
        row(errorCode: 'x' * 129),
        row(updatedAt: '2026-12-20T09:29:00Z'),
        row(completedAt: '2026-12-20T09:29:00Z'),
      ]) {
        expect(
          () => AgentRunSummary.fromJson(invalid),
          throwsFormatException,
          reason: '$invalid',
        );
      }
      expect(() => AgentRunSummary.fromJson('not-a-map'), throwsFormatException);
    });

    test('run state keeps a bounded cursor and optional queue position', () {
      final state = AgentRunState.fromJson({
        'runId': 'run-2',
        'status': 'queued',
        'lastSeq': 7,
        'queuePosition': 2,
      });
      expect(state.runId, 'run-2');
      expect(state.status, AgentRunStatus.queued);
      expect(state.lastSeq, 7);
      expect(state.queuePosition, 2);
      for (final invalid in <Map<String, Object?>>[
        {'runId': 'run-2', 'status': 'queued', 'lastSeq': -1},
        {'runId': 'run-2', 'status': 'queued', 'lastSeq': 1, 'queuePosition': 0},
        {'runId': 'bad id', 'status': 'queued', 'lastSeq': 1},
      ]) {
        expect(() => AgentRunState.fromJson(invalid), throwsFormatException);
      }
    });

    test('history page is newest-first and bounded to 50 rows', () {
      final page = AgentRunHistoryPage.fromJson({
        'runs': [
          row(runId: 'run-2', createdAt: '2026-12-20T09:30:00Z', updatedAt: '2026-12-20T09:31:00Z'),
          row(runId: 'run-1', createdAt: '2026-12-19T09:30:00Z', updatedAt: '2026-12-19T09:31:00Z'),
        ],
      });
      expect(page.runs.map((run) => run.runId), ['run-2', 'run-1']);
      expect(
        () => AgentRunHistoryPage.fromJson({
          'runs': [
            row(runId: 'run-1', createdAt: '2026-12-19T09:30:00Z'),
            row(runId: 'run-2', createdAt: '2026-12-20T09:30:00Z'),
          ],
        }),
        throwsFormatException,
      );
      expect(
        () => AgentRunHistoryPage.fromJson({
          'runs': [
            for (var i = 0; i < 51; i++) row(runId: 'run-$i'),
          ],
        }),
        throwsFormatException,
      );
    });
  });
}
