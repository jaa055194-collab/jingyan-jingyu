import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Wire-shape tests for [AgentRunEvent.fromJson]. The host emits the client
/// tier vocabulary, but an older host still sends the harness alias `exec` and
/// a future host may send a name this build does not know. The tier must never
/// kill the run stream; every other field stays strict.
Map<String, Object?> _approvalEvent({Object? tier, bool withTier = true}) => {
  'seq': 9,
  'type': 'approval_requested',
  'runId': 'run-1',
  'at': '2026-12-11T10:00:09Z',
  'toolCallId': 'call-1',
  'toolName': 'bash',
  if (withTier) 'tier': tier,
  'argumentsSummary': 'echo ok',
  'reason': '需要批准',
  'approvalId': 'approval-1',
  'expiresAt': '2026-12-11T10:02:00Z',
};

void main() {
  test('harness alias, client names and unknown tiers keep the event', () {
    const cases = <(Object?, AgentToolTier)>[
      ('exec', AgentToolTier.execute),
      ('external', AgentToolTier.external),
      ('execute', AgentToolTier.execute),
      ('read', AgentToolTier.read),
      ('write', AgentToolTier.write),
      ('quantum', AgentToolTier.execute),
      ('', AgentToolTier.execute),
      (42, AgentToolTier.execute),
      (true, AgentToolTier.execute),
      (<String>['exec'], AgentToolTier.execute),
    ];
    for (final (raw, expected) in cases) {
      final event = AgentRunEvent.fromJson(_approvalEvent(tier: raw));
      expect(event.tier, expected, reason: '$raw');
      // The event survives with every other field intact.
      expect(event.type, AgentRunEventType.approvalRequested);
      expect(event.approvalId, 'approval-1');
      expect(event.toolCallId, 'call-1');
      expect(event.toolName, 'bash');
      expect(event.argumentsSummary, 'echo ok');
      expect(event.expiresAt, DateTime.utc(2026, 12, 11, 10, 2));
    }
  });

  test('an absent tier stays absent', () {
    final event = AgentRunEvent.fromJson(_approvalEvent(withTier: false));
    expect(event.tier, isNull);
    expect(event.type, AgentRunEventType.approvalRequested);
  });

  test('every other field of the parser stays strict', () {
    expect(
      () => AgentRunEvent.fromJson({..._approvalEvent(tier: 'exec'), 'seq': 0}),
      throwsFormatException,
      reason: 'seq must stay strictly positive',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'runId': 'not a run id',
      }),
      throwsFormatException,
      reason: 'runId must stay validated',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'decision': 'maybe',
      }),
      throwsFormatException,
      reason: 'an unknown decision must still throw',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'toolName': 7,
      }),
      throwsFormatException,
      reason: 'a non-string toolName must still throw',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'at': '2026-12-11T10:00:09+08:00',
      }),
      throwsFormatException,
      reason: 'a non-UTC timestamp must still throw',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'ok': 'yes',
      }),
      throwsFormatException,
      reason: 'a non-boolean ok must still throw',
    );
    expect(
      () => AgentRunEvent.fromJson({
        ..._approvalEvent(tier: 'exec'),
        'approvalId': 'not an id',
      }),
      throwsFormatException,
      reason: 'approvalId must stay validated',
    );
  });

  test('an exec-tier approval is decided without a session grant', () {
    final request = AgentApprovalRequest(
      approvalId: 'approval-1',
      toolCallId: 'call-1',
      toolName: 'bash',
      tier: AgentRunEvent.fromJson(_approvalEvent(tier: 'exec')).tier!,
      argumentsSummary: 'echo ok',
      reason: '需要批准',
      expiresAt: DateTime.utc(2026, 12, 11, 10, 2),
    );
    expect(request.tier, AgentToolTier.execute);
    expect(request.offersSessionAllow, isFalse);
    expect(request.isResolved, isFalse);
  });
}
