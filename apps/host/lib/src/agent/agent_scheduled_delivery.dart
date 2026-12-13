import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../audit/audit_log.dart';
import '../messages/message_store.dart';
import '../messages/sqlite_message_store.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';

/// Wire value of a completed delivery.
const String agentDeliveryDelivered = 'delivered';

/// Wire value of a failed delivery. It is stored on the run row
/// (`scheduled_delivery_status` / `scheduled_delivery_error`) and on the
/// schedule row (`last_delivery_status`), plus one audit row: a failed delivery
/// is always visible, never a silent drop.
const String agentDeliveryFailed = 'failed';

/// The wire prefix of the message idempotency key of a delivered answer.
///
/// One run appends at most one message: the canonical `messages` UNIQUE
/// `(conversation_id, sender_id, client_msg_id)` makes a repeated delivery of
/// the same run a no-op that returns the already-stored message.
const String agentDeliveryClientMsgIdPrefix = 'schdlv_';

/// Deterministic, bounded message idempotency key for one run's delivery.
String agentDeliveryClientMsgId(String runId) =>
    '$agentDeliveryClientMsgIdPrefix$runId';

/// The outcome of one delivery attempt, as recorded durably.
final class AgentDeliveryReport {
  const AgentDeliveryReport.delivered({
    required StoredMessage message,
    required String conversationId,
  }) : _message = message,
       _conversationId = conversationId,
       errorCode = null;

  const AgentDeliveryReport.failed(this.errorCode)
    : _message = null,
      _conversationId = null;

  final StoredMessage? _message;
  final String? _conversationId;

  /// Fixed, neutral error code of a failed delivery; null on success.
  final String? errorCode;

  bool get delivered => errorCode == null;

  /// The appended message (canonical row) when delivery succeeded.
  StoredMessage? get message => _message;

  /// The owner's own direct conversation the answer landed in.
  String? get conversationId => _conversationId;

  String get status => delivered ? agentDeliveryDelivered : agentDeliveryFailed;
}

/// Delivers the bounded answer of one completed scheduled run into the owner's
/// own private direct conversation with the same AI.
///
/// The product decision is structural:
///
/// * the target is resolved from the owner's **own enabled consent grant** for
///   exactly that AI profile (`owner_ai_direct_grants` → canonical
///   `direct_conversations` pair). No conversation is ever created here, so a
///   delivery can never open a chat the owner did not already have;
/// * a group is impossible: the resolved conversation id comes from
///   `direct_conversations`, whose pair is exactly `(owner, aiAccount)`;
/// * another account is impossible: the sender is the grant's AI account and it
///   must equal the run's AI account id, and the recipient pair must be the
///   owner and that AI;
/// * the append uses the existing [SqliteMessageStore.appendInTransaction], so
///   the body is encrypted with the same `messages:body:<id>` AAD as every chat
///   message;
/// * one run appends at most one message (deterministic client message id).
abstract interface class AgentScheduledAnswerDelivery {
  Future<AgentDeliveryReport> deliver({
    required String runId,
    required String scheduleId,
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
    required String answer,
  });
}

/// SQLite delivery: resolve → append → record, in ONE transaction.
///
/// The message append, the run's delivery columns, the schedule's
/// `last_delivery_status` and the audit row commit together, so a delivered
/// message can never exist without its visible outcome (and a failed attempt
/// never leaves a message behind).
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
          message: message,
          conversationId: grant.conversationId,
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
