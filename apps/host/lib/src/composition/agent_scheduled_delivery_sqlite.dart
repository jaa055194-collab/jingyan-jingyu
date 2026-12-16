import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../agent/agent_scheduled_delivery.dart';
import '../audit/audit_log.dart';
import '../messages/sqlite_message_store.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';
import '../storage/sqlite_audit_log.dart';

/// SQLite delivery: resolve → append → record, in ONE transaction.
///
/// The message append, the run's delivery columns, the schedule's
/// `last_delivery_status` and the audit row commit together, so a delivered
/// message can never exist without its visible outcome (and a failed attempt
/// never leaves a message behind).
///
/// It is composed here, in the composition root, and injected into
/// `AgentBroker` as the [AgentScheduledAnswerDelivery] port: the adapter needs
/// the messages kernel (`SqliteMessageStore`) and the social consent grant
/// (`OwnerAiDirectConsent`), and the agent module must stay independent of
/// both. The same reason keeps the generated-image append guard in composition.
final class SqliteAgentScheduledDelivery
    implements AgentScheduledAnswerDelivery {
  SqliteAgentScheduledDelivery({
    required Database database,
    required SqliteMessageStore messages,
    required Clock clock,
  }) : _database = database,
       _messages = messages,
       _clock = clock;

  final Database _database;
  final SqliteMessageStore _messages;
  final Clock _clock;

  static const Set<String> _errorCodes = {
    'private_chat_unavailable',
    'private_chat_identity_mismatch',
    'message_append_failed',
    'delivery_internal',
  };

  static String _safeCode(String raw) =>
      _errorCodes.contains(raw) ? raw : 'delivery_internal';

  @override
  Future<AgentDeliveryReport> deliver({
    required String runId,
    required String scheduleId,
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String answer,
  }) async {
    final clientMsgId = agentDeliveryClientMsgId(runId);
    // `messages.client_msg_id` is 1..64 chars. Every generated run id is far
    // below that, but a defensive failure is still visible rather than silent.
    if (clientMsgId.length > 64 || answer.trim().isEmpty) {
      return _recordFailure(
        runId: runId,
        scheduleId: scheduleId,
        ownerId: ownerId,
        errorCode: 'delivery_internal',
      );
    }
    AgentDeliveryReport report;
    try {
      report = await _database.transaction((tx) async {
        final grant = await OwnerAiDirectConsent.resolveForAiInTx(
          tx,
          ownerAccountId: ownerId,
          aiProfileId: aiProfileId,
        );
        if (grant == null) {
          return const AgentDeliveryReport.failed('private_chat_unavailable');
        }
        // The only acceptable recipient is this owner and this AI account.
        if (grant.ownerAccountId != ownerId ||
            grant.aiProfileId != aiProfileId ||
            grant.aiAccountId != aiAccountId) {
          return const AgentDeliveryReport.failed(
            'private_chat_identity_mismatch',
          );
        }
        final appended = await _messages.appendInTransaction(
          tx,
          conversationId: grant.conversationId,
          senderId: aiAccountId,
          clientMsgId: clientMsgId,
          kind: MessageKind.text,
          body: {
            'text': answer,
            'source': 'scheduled',
            'activityRefs': <String>[],
          },
          // R3 M1: the Agent final answer registers its index lane in the same
          // transaction as the run/schedule receipt; the broker publishes the
          // canonical event and no accepted-message observer is re-entered.
          origin: MessageOrigin.agent,
        );
        if (appended.isErr) {
          return const AgentDeliveryReport.failed('message_append_failed');
        }
        final message = appended.value.message;
        final at = _clock.now().toUtc();
        // The run row is the run-level surface; the schedule row is the
        // schedule-level one. Both are updated in this same transaction.
        await tx.execute(
          'UPDATE agent_runs SET scheduled_delivery_status=?,'
          'scheduled_delivery_error=NULL,final_message_id=?,updated_at=? '
          'WHERE id=?',
          [
            agentDeliveryDelivered,
            message.messageId,
            at.toIso8601String(),
            runId,
          ],
        );
        await tx.execute(
          'UPDATE agent_schedules SET last_delivery_status=?,updated_at=? '
          'WHERE id=? AND last_run_id=?',
          [agentDeliveryDelivered, at.toIso8601String(), scheduleId, runId],
        );
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: at,
            actorId: ownerId,
            action: 'agent.schedule.delivered',
            targetKind: 'agent_schedule',
            targetId: scheduleId,
            // Body-free: ids and counts only, never the answer text.
            meta: {
              'runId': runId,
              'status': agentDeliveryDelivered,
              'messageId': message.messageId,
              'answerChars': answer.runes.length,
            },
          ),
        );
        return AgentDeliveryReport.delivered(
          messageId: message.messageId,
          conversationId: grant.conversationId,
          messagePayload: message.toPayload(),
        );
      });
    } catch (_) {
      report = const AgentDeliveryReport.failed('delivery_internal');
    }
    if (report.delivered) return report;
    return _recordFailure(
      runId: runId,
      scheduleId: scheduleId,
      ownerId: ownerId,
      errorCode: _safeCode(report.errorCode ?? 'delivery_internal'),
    );
  }

  /// Persists the failed outcome (run + schedule + one audit row). This runs in
  /// its own transaction because the delivery transaction wrote nothing on a
  /// failure; the run row must still say that delivery failed.
  Future<AgentDeliveryReport> _recordFailure({
    required String runId,
    required String scheduleId,
    required String ownerId,
    required String errorCode,
  }) async {
    final code = _safeCode(errorCode);
    final at = _clock.now().toUtc();
    try {
      await _database.transaction((tx) async {
        await tx.execute(
          'UPDATE agent_runs SET scheduled_delivery_status=?,'
          'scheduled_delivery_error=?,updated_at=? WHERE id=?',
          [agentDeliveryFailed, code, at.toIso8601String(), runId],
        );
        await tx.execute(
          'UPDATE agent_schedules SET last_delivery_status=?,updated_at=? '
          'WHERE id=? AND last_run_id=?',
          [agentDeliveryFailed, at.toIso8601String(), scheduleId, runId],
        );
        await SqliteAuditLog.recordInTransaction(
          tx,
          AuditEntry(
            at: at,
            actorId: ownerId,
            action: 'agent.schedule.delivery_failed',
            targetKind: 'agent_schedule',
            targetId: scheduleId,
            // Body-free: the neutral error code, nothing else.
            meta: {
              'runId': runId,
              'status': agentDeliveryFailed,
              'errorCode': code,
            },
          ),
        );
      });
    } catch (_) {
      // Storage itself is unavailable. The run row still exists and stays
      // `completed`; an unrecorded delivery is the only residual silent case,
      // and it can only happen when the database cannot be written at all.
    }
    return AgentDeliveryReport.failed(code);
  }
}
