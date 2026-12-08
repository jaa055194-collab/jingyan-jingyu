import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/database.dart';
import 'accepted_message_observer.dart';
import 'blind_index.dart';
import 'message_store.dart';
import 'sqlite_message_store.dart';

/// Durable post-commit dispatch queue for accepted messages.
///
/// The HTTP send path used to await the whole accepted-message fanout (merge
/// window, prediction, pacing, model call, final append) before answering the
/// client. This queue decouples the client ACK from that work while keeping it
/// crash-safe: an intent row is persisted before the message append, the row is
/// promoted to `ready` after the append commits, and a small worker pool runs
/// the optional [AcceptedMessageObserver] fanout plus the search blind index.
///
/// Guarantees and limits:
/// * At-least-once dispatch across process restarts. Observer implementations
///   own their idempotency (the owner-DM reply observer already claims on
///   `(source_message_id, ai_profile_id)`); a crash mid-fanout can replay a
///   child, so new children must be idempotent.
/// * A failed dispatch never undoes the accepted message and never fails the
///   HTTP send.
/// * Jobs are scoped by the canonical `(conversation_id, sender_id,
///   client_msg_id)` idempotency key, so duplicate HTTP sends do not enqueue a
///   second job.
/// * Only one host process owns the database; startup clears stale leases.
final class AcceptedMessageDispatcher {
  AcceptedMessageDispatcher({
    required Database database,
    required Clock clock,
    required SqliteMessageStore messages,
    BlindIndexService? blindIndex,
    this.maxConcurrent = 3,
    this.maxAttempts = 5,
    this.pollInterval = const Duration(milliseconds: 250),
    this.pendingRecoveryAfter = const Duration(seconds: 15),
    this.maxPendingAge = const Duration(minutes: 10),
    this.recoveryInterval = const Duration(seconds: 5),
    Duration Function(int attempt)? retryBackoff,
  }) : _database = database,
       _clock = clock,
       _messages = messages,
       _blindIndex = blindIndex,
       _retryBackoff = retryBackoff;

  final Database _database;
  final Clock _clock;
  final SqliteMessageStore _messages;
  final BlindIndexService? _blindIndex;
  final int maxConcurrent;
  final int maxAttempts;
  final Duration pollInterval;
  final Duration pendingRecoveryAfter;
  final Duration maxPendingAge;
  final Duration recoveryInterval;

  /// Optional test seam: attempt (1-based) to delay before the next attempt.
  final Duration Function(int attempt)? _retryBackoff;

  HostServices? _services;
  final List<Future<void>> _workers = <Future<void>>[];
  Timer? _recoveryTimer;
  Completer<void> _wake = Completer<void>();
  bool _started = false;
  bool _stopping = false;

  bool get isStarted => _started;

  /// Registers the service graph used to resolve the observer and to persist
  /// jobs. Call once from the owning module's `start()`.
  Future<void> start(HostServices services) async {
    if (_started) return;
    _services = services;
    _started = true;
    _stopping = false;
    // The previous process is gone; any lease is stale. The canonical message
    // row decides whether a `pending` intent is promoted or cancelled.
    try {
      await _database.execute(
        'UPDATE accepted_message_jobs SET lease_until = NULL',
      );
    } catch (_) {
      // A missing table means the migration has not run yet; the queue simply
      // processes nothing. Never fail host startup for an optional queue.
    }
    for (var i = 0; i < maxConcurrent; i++) {
      _workers.add(_workerLoop());
    }
    _recoveryTimer = Timer.periodic(recoveryInterval, (_) {
      unawaited(_recoverPending());
    });
    unawaited(_recoverPending());
  }

  Future<void> stop() async {
    if (!_started) return;
    _started = false;
    _stopping = true;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _signal();
    try {
      await Future.wait(_workers).timeout(const Duration(seconds: 5));
    } catch (_) {
      // A slow model call keeps its lease and is replayed after a restart.
    }
    _workers.clear();
    _services = null;
  }

  /// Persists the intent before the message append. A failure here must not
  /// block the send: the send path treats the queue as optional.
  Future<void> prepare({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
  }) async {
    final now = _nowIso();
    try {
      await _database.execute(
        '''
INSERT INTO accepted_message_jobs(
  conversation_id,sender_id,client_msg_id,state,attempts,next_attempt_at,created_at
) VALUES(?,?,?,'pending',0,?,?)
ON CONFLICT(conversation_id,sender_id,client_msg_id) DO NOTHING
''',
        [conversationId, senderId, clientMsgId, now, now],
      );
    } catch (_) {
      // The canonical message remains the source of truth; recovery promotes
      // pending intents by looking up the message row.
    }
  }

  /// Drops a pending intent after a definitively rejected append.
  Future<void> cancel({
    required String conversationId,
    required String senderId,
    required String clientMsgId,
  }) async {
    try {
      await _database.execute(
        '''
DELETE FROM accepted_message_jobs
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='pending'
''',
        [conversationId, senderId, clientMsgId],
      );
    } catch (_) {}
  }

  /// Promotes the intent to `ready` after the message append committed.
  Future<void> commit(StoredMessage message) async {
    final now = _nowIso();
    try {
      final updated = await _database.execute(
        '''
UPDATE accepted_message_jobs
SET state='ready', message_id=?, next_attempt_at=?, lease_until=NULL
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='pending'
''',
        [
          message.messageId,
          now,
          message.conversationId,
          message.senderId,
          message.clientMsgId,
        ],
      );
      if (updated == 0) {
        // No prepared intent (trusted generated-image append, or an older
        // caller). Insert a ready job directly; an existing done/ready job is
        // left untouched.
        await _database.execute(
          '''
INSERT INTO accepted_message_jobs(
  conversation_id,sender_id,client_msg_id,message_id,state,attempts,
  next_attempt_at,created_at
) VALUES(?,?,?,?,'ready',0,?,?)
ON CONFLICT(conversation_id,sender_id,client_msg_id) DO NOTHING
''',
          [
            message.conversationId,
            message.senderId,
            message.clientMsgId,
            message.messageId,
            now,
            now,
          ],
        );
      }
    } catch (_) {
      // Optional queue: a storage failure must not fail the accepted send.
    }
    _signal();
  }

  String _nowIso() => _clock.now().toUtc().toIso8601String();

  /// Completes when every promoted accepted-message job has been dispatched.
  ///
  /// The HTTP send path deliberately returns before the fanout runs, so
  /// integration tests that assert the post-send state must wait for the queue
  /// to drain instead of assuming the old synchronous ordering. Production
  /// code must not depend on this helper.
  Future<void> waitForIdle({
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      try {
        final rows = await _database.query(
          "SELECT 1 FROM accepted_message_jobs WHERE state='ready' LIMIT 1",
        );
        if (rows.isEmpty) return;
      } catch (_) {
        // No queue table: nothing can be pending.
        return;
      }
      await Future<void>.delayed(pollInterval);
    }
    throw TimeoutException(
      'Accepted-message dispatch queue did not become idle',
    );
  }

  void _signal() {
    final wake = _wake;
    if (!wake.isCompleted) wake.complete();
    if (!_stopping) _wake = Completer<void>();
  }

  Future<void> _workerLoop() async {
    while (!_stopping) {
      final job = await _claimOne();
      if (job == null) {
        final wake = _wake;
        await Future.any<void>([
          wake.future,
          Future<void>.delayed(pollInterval),
        ]);
        continue;
      }
      try {
        await _run(job);
      } finally {
        // Release the claimed row when `_run` could not finish it.
        await _releaseIfLeased(job);
      }
    }
  }

  Future<_Job?> _claimOne() async {
    final now = _nowIso();
    try {
      return await _database.transaction((tx) async {
        final rows = await tx.query(
          '''
SELECT conversation_id,sender_id,client_msg_id,message_id,attempts
FROM accepted_message_jobs
WHERE state='ready' AND lease_until IS NULL AND next_attempt_at <= ?
ORDER BY created_at, rowid
LIMIT 1
''',
          [now],
        );
        if (rows.isEmpty) return null;
        final row = rows.single;
        final claimed = await tx.execute(
          '''
UPDATE accepted_message_jobs
SET lease_until=?, attempts=attempts+1
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='ready' AND lease_until IS NULL
''',
          [
            now,
            row['conversation_id'],
            row['sender_id'],
            row['client_msg_id'],
          ],
        );
        if (claimed != 1) return null;
        return _Job(
          conversationId: row['conversation_id'] as String,
          senderId: row['sender_id'] as String,
          clientMsgId: row['client_msg_id'] as String,
          messageId: row['message_id'] as String?,
          attempts: (row['attempts'] as int) + 1,
          lease: now,
        );
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> _run(_Job job) async {
    final messageId = job.messageId;
    if (messageId == null) {
      await _finish(job, failureCode: 'missing_message');
      return;
    }
    Result<StoredMessage> loaded;
    try {
      loaded = await _messages.read(
        conversationId: job.conversationId,
        messageId: messageId,
      );
    } catch (_) {
      await _retry(job, 'storage');
      return;
    }
    if (loaded.isErr) {
      await _finish(job, failureCode: 'missing_message');
      return;
    }
    final message = loaded.value;
    final blind = _blindIndex;
    if (blind != null && message.kind != MessageKind.flash) {
      try {
        await blind.indexMessage(
          messageId: message.messageId,
          conversationId: message.conversationId,
          body: message.body,
        );
      } catch (_) {
        // Search indexing is repairable by a rebuild and never blocks dispatch.
      }
    }
    final observer = _services?.maybeGet<AcceptedMessageObserver>();
    if (observer != null) {
      try {
        await observer.onAccepted(message);
      } catch (_) {
        await _retry(job, 'observer');
        return;
      }
    }
    await _finish(job);
  }

  Future<void> _finish(_Job job, {String? failureCode}) async {
    try {
      await _database.execute(
        '''
UPDATE accepted_message_jobs
SET state='done', lease_until=NULL, completed_at=?, failure_code=?
WHERE conversation_id=? AND sender_id=? AND client_msg_id=?
''',
        [
          _nowIso(),
          failureCode,
          job.conversationId,
          job.senderId,
          job.clientMsgId,
        ],
      );
    } catch (_) {}
  }

  Future<void> _retry(_Job job, String failureCode) async {
    if (job.attempts >= maxAttempts) {
      await _finish(job, failureCode: failureCode);
      return;
    }
    // Bounded, content-free backoff (default 2s, 8s, 18s, 32s).
    final seconds = 2 * job.attempts * job.attempts;
    final next = _clock.now().toUtc().add(
      _retryBackoff?.call(job.attempts) ?? Duration(seconds: seconds),
    );
    try {
      await _database.execute(
        '''
UPDATE accepted_message_jobs
SET lease_until=NULL, next_attempt_at=?
WHERE conversation_id=? AND sender_id=? AND client_msg_id=?
''',
        [
          next.toIso8601String(),
          job.conversationId,
          job.senderId,
          job.clientMsgId,
        ],
      );
    } catch (_) {}
  }

  Future<void> _releaseIfLeased(_Job job) async {
    try {
      await _database.execute(
        '''
UPDATE accepted_message_jobs
SET lease_until=NULL
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='ready' AND lease_until=?
''',
        [job.conversationId, job.senderId, job.clientMsgId, job.lease],
      );
    } catch (_) {}
  }

  /// Resolves intents left behind by a crash between append and promotion.
  Future<void> _recoverPending() async {
    final now = _clock.now().toUtc();
    final cutoff = now.subtract(pendingRecoveryAfter).toIso8601String();
    final expired = now.subtract(maxPendingAge).toIso8601String();
    List<Map<String, Object?>> rows;
    try {
      rows = await _database.query(
        '''
SELECT conversation_id,sender_id,client_msg_id,created_at
FROM accepted_message_jobs
WHERE state='pending' AND created_at <= ?
LIMIT 50
''',
        [cutoff],
      );
    } catch (_) {
      return;
    }
    var promoted = false;
    for (final row in rows) {
      final conversationId = row['conversation_id'] as String;
      final senderId = row['sender_id'] as String;
      final clientMsgId = row['client_msg_id'] as String;
      final createdAt = row['created_at'] as String;
      try {
        final stored = await _messages.readByClientMsgId(
          conversationId: conversationId,
          senderId: senderId,
          clientMsgId: clientMsgId,
        );
        if (stored.isOk) {
          promoted = true;
          await _database.execute(
            '''
UPDATE accepted_message_jobs
SET state='ready', message_id=?, next_attempt_at=?
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='pending'
''',
            [
              stored.value.messageId,
              _nowIso(),
              conversationId,
              senderId,
              clientMsgId,
            ],
          );
        } else if (createdAt.compareTo(expired) <= 0) {
          // The append never committed: retire the intent.
          await _database.execute(
            '''
UPDATE accepted_message_jobs
SET state='done', completed_at=?, failure_code='no_message'
WHERE conversation_id=? AND sender_id=? AND client_msg_id=? AND state='pending'
''',
            [_nowIso(), conversationId, senderId, clientMsgId],
          );
        }
      } catch (_) {
        // Retry the whole row on the next recovery tick.
      }
    }
    if (promoted) _signal();
  }
}

final class _Job {
  const _Job({
    required this.conversationId,
    required this.senderId,
    required this.clientMsgId,
    required this.messageId,
    required this.attempts,
    required this.lease,
  });

  final String conversationId;
  final String senderId;
  final String clientMsgId;
  final String? messageId;
  final int attempts;
  final String lease;
}
