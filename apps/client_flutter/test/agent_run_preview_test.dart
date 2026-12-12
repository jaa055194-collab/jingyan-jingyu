import 'package:client_flutter/features/agent/agent_policy.dart';
import 'package:client_flutter/features/agent/agent_run_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// Host-shaped approval event: the body-free summary the host already sends
/// plus the optional preview fields a C1 host adds.
Map<String, Object?> _event({
  String type = 'approval_requested',
  String tier = 'write',
  Object? preview,
  Object? previewTruncated,
}) => {
  'seq': 1,
  'type': type,
  'runId': 'run-1',
  'at': '2026-12-11T10:00:04Z',
  'approvalId': 'approval-1',
  'callId': 'call-1',
  'toolName': 'send_message',
  'tier': tier,
  'argumentsSummary': '{"conversationId":"conv-1","text":"[provided]"}',
  'expiresAt': '2026-12-11T10:02:00Z',
  'preview': ?preview,
  'previewTruncated': ?previewTruncated,
};

void main() {
  test('a write approval event carries the preview verbatim and unmasked', () {
    final event = AgentRunEvent.fromJson(
      _event(preview: 'osmanthus secret body', previewTruncated: false),
    );
    expect(event.preview, 'osmanthus secret body');
    expect(event.previewTruncated, isFalse);
    // The body-free summary is untouched.
    expect(event.argumentsSummary, contains('[provided]'));
  });

  test('a preview is dropped for read tiers and non-approval events', () {
    expect(
      AgentRunEvent.fromJson(_event(tier: 'read', preview: 'secret')).preview,
      isNull,
    );
    expect(
      AgentRunEvent.fromJson(
        _event(type: 'tool_requested', preview: 'secret'),
      ).preview,
      isNull,
    );
    expect(
      AgentRunEvent.fromJson(
        _event(type: 'approval_resolved', preview: 'secret'),
      ).preview,
      isNull,
    );
  });

  test('a malformed preview drops the preview but keeps the event', () {
    for (final bad in <Object?>[42, ['a'], {'a': 1}, true]) {
      final event = AgentRunEvent.fromJson(
        _event(preview: bad, previewTruncated: 'yes'),
      );
      expect(event.preview, isNull, reason: '$bad');
      expect(event.previewTruncated, isFalse, reason: '$bad');
      expect(event.approvalId, 'approval-1');
      expect(event.toolName, 'send_message');
    }
  });

  test('an over-long preview is re-capped client-side', () {
    final event = AgentRunEvent.fromJson(
      _event(preview: 'x' * 600, previewTruncated: true),
    );
    expect(event.preview, isNotNull);
    expect(event.preview!.runes.length, lessThanOrEqualTo(280));
    expect(event.previewTruncated, isTrue);
  });

  test('the request keeps its preview through copyWith', () {
    final request = AgentApprovalRequest(
      approvalId: 'approval-1',
      toolCallId: 'call-1',
      toolName: 'send_message',
      tier: AgentToolTier.write,
      argumentsSummary: '{}',
      reason: '',
      expiresAt: DateTime.utc(2026, 12, 11, 10, 2),
      preview: 'osmanthus secret body',
      previewTruncated: true,
    );
    final resolved = request.copyWith(
      resolvedDecision: AgentApprovalDecision.once,
    );
    expect(resolved.preview, 'osmanthus secret body');
    expect(resolved.previewTruncated, isTrue);
  });
}
