import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../storage/database.dart';
import '../storage/message_append_port.dart';
import 'accepted_message_observer.dart';
import 'blind_index.dart';
import 'message_dispatch.dart';
import 'sqlite_message_store.dart';

/// Durable post-commit dispatch queue for accepted messages.
///
/// The HTTP send path used to await the whole accepted-message fanout (merge
/// window, prediction, pacing, model call, final append) before answering the
/// client. This queue decouples the client ACK from that work while keeping it
/// crash-safe.
///
/// R3 M1 splits the queue in two cooperating lanes:
///
/// * **Per-destination jobs** (`message_dispatch_jobs`, keyed by message id +
///   operation + revision + destination). The message store registers them in
///   the *same transaction* that commits the message through
///   [enqueueInTransaction] / [enqueueRevisionInTransaction]; a crash before
///   commit leaves neither the message nor any job, and a crash after commit
///   leaves replayable `ready` rows. Each destination (search index, real-time
///   event, one named observer) keeps its own attempts, lease, backoff and
///   terminal failure code, so one failing observer never re-runs or blocks the
///   others.
/// * **Legacy accepted intents** (`accepted_message_jobs`, `pending → ready →
///   done`). Rows written by older processes before this change are still
///   recovered and dispatched exactly as before; new sends no longer use the
///   prepare/commit handshake.
///
/// Guarantees and limits:
/// * At-least-once dispatch across process restarts. Observer implementations
///   own their idempotency (the owner-DM reply observer already claims on
///   `(source_message_id, ai_profile_id)`); a crash mid-dispatch can replay a
///   destination, so new observers must be idempotent per message/operation.
/// * Dequeue revalidates the message revision: an append job whose message was
///   edited or recalled since commit, or a revision job superseded by a newer
///   revision, completes with `stale_revision` without side effects.
/// * A failed dispatch never undoes the accepted message and never fails the
///   HTTP send.
/// * Jobs are scoped by the canonical `(conversation_id, sender_id,
///   client_msg_id)` idempotency key and by the destination key, so duplicate
///   HTTP sends do not enqueue a second job.
/// * Only one host process owns the database; startup clears stale leases.
final class AcceptedMessageDispatcher
    implements MessageFollowUps<Tx>, MessageRevisionFollowUps<Tx> {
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

  /// Registers the service graph used to resolve observers and publishers and
  /// to persist jobs. Call once from the owning module's `start()`.
  Future<void> start(HostServices services) async {
    if (_started) return;
    _services = services;
    _started = true;
    _stopping = false;
    // The previous process is gone; any lease is stale. Ready rows are simply
    // claimed again; legacy `pending` intents are resolved by looking up the
    // canonical message row. Missing tables mean the migration has not run
    // yet; the queue then processes nothing and never fails host startup.
    try {
      await _database.execute(
        'UPDATE accepted_message_jobs SET lease_until = NULL',
      );
    } catch (_) {}
    try {
      await _database.execute(
        'UPDATE message_dispatch_jobs SET lease_until = NULL',
      );
    } catch (_) {}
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
      // A slow observer keeps its lease and is replayed after a restart.
    }
    _workers.clear();
    _services = null;
  }

  // ---------------------------------------------------------------------------
  // Transactional registration (R3 M1)
  // ---------------------------------------------------------------------------

  /// Registers per-destination follow-up jobs for the message committed by the
  /// caller's transaction. [message] is the canonical message id and [revision]
  /// the revision this enqueue belongs to (0 for a fresh append). Returns
  /// [EnqueueReceipt.indexAck] / [EnqueueReceipt.eventAck] for the lanes that
  /// were registered (registration only, never execution).
  ///
  /// Must be called inside the transaction that wrote the message; the job
  /// rows become visible together with the message. A missing message row (or
  /// an unknown origin) registers nothing and returns a false receipt.
  @override
  Future<EnqueueReceipt> enqueueInTransaction(
    Tx tx,
    String message,
    String origin,
    int revision,
  ) async {
    if (revision < 0) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
    final rows = await tx.query(
      'SELECT conversation_id FROM messages WHERE message_id = ? LIMIT 1',
      [message],
    );
    if (rows.isEmpty) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
    return _insertDispatchRows(
      tx,
      messageId: message,
      conversationId: rows.single['conversation_id']! as String,
      origin: origin,
      operation: MessageOperation.append,
      revision: revision,
      now: _clock.now().toUtc(),
    );
  }

  /// Registers edit/recall/delete follow-ups in the caller's transaction. The
  /// key carries [StoredMessage.revision] so append, edit and recall of the
  /// same body produce separate rows.
  @override
  Future<EnqueueReceipt> enqueueRevisionInTransaction(
    Tx tx,
    StoredMessage message, {
    required String operation,
  }) => _insertDispatchRows(
    tx,
    messageId: message.messageId,
    conversationId: message.conversationId,
    origin: MessageOrigin.revision,
    operation: operation,
    revision: message.revision,
    now: _clock.now().toUtc(),
  );

  /// Post-commit fallback for append seams that do not run on the SQLite
  /// message store (custom `appendIncoming` callbacks and in-memory stores).
  /// Idempotent with a transactional registration: the destination key makes
  /// the second insert a no-op. Never throws and never fails the send.
  Future<EnqueueReceipt> enqueueAfterCommit(
    StoredMessage message, {
    String origin = MessageOrigin.human,
  }) async {
    try {
      return await _database.transaction(
        (tx) => _insertDispatchRows(
          tx,
          messageId: message.messageId,
          conversationId: message.conversationId,
          origin: origin,
          operation: MessageOperation.append,
          revision: 0,
          now: _clock.now().toUtc(),
        ),
      );
    } catch (_) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
  }

  /// Post-commit fallback for revision paths not running on the SQLite store.
  /// Idempotent with [enqueueRevisionInTransaction].
  Future<EnqueueReceipt> enqueueRevisionAfterCommit(
    StoredMessage message, {
    required String operation,
  }) async {
    try {
      return await _database.transaction(
        (tx) => _insertDispatchRows(
          tx,
          messageId: message.messageId,
          conversationId: message.conversationId,
          origin: MessageOrigin.revision,
          operation: operation,
          revision: message.revision,
          now: _clock.now().toUtc(),
        ),
      );
    } catch (_) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
  }

  /// Whether [messageId] has any per-destination rows (in any state). Used by
  /// callers whose older inline post-commit path must yield to the queue.
  Future<bool> hasDispatchJobs(String messageId) async {
    try {
      final rows = await _database.query(
        'SELECT 1 FROM message_dispatch_jobs WHERE message_id = ? LIMIT 1',
        [messageId],
      );
      return rows.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  Future<EnqueueReceipt> _insertDispatchRows(
    Tx tx, {
    required String messageId,
    required String conversationId,
    required String origin,
    required String operation,
    required int revision,
    required DateTime now,
  }) async {
    final validRevisionOperation = operation == MessageOperation.append
        ? origin != MessageOrigin.revision
        : MessageOperation.revisionOperations.contains(operation) &&
              origin == MessageOrigin.revision;
    if (!validRevisionOperation || !MessageOrigin.values.contains(origin)) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
    final plan = dispatchPlanFor(origin, operation);
    final destinations = <String>[];
    // The index lane is registered only when a blind index is composed, so the
    // receipt never acknowledges an index that has nowhere to go.
    if (plan.index && _blindIndex != null) {
      destinations.add(DispatchDestination.index);
    }
    if (plan.event) destinations.add(DispatchDestination.event);
    if (plan.observers) {
      final registry = _services?.maybeGet<AcceptedMessageObservers>();
      if (registry != null && registry.entries.isNotEmpty) {
        destinations.addAll(
          registry.entries.map(
            (entry) => DispatchDestination.observerFor(entry.id),
          ),
        );
      } else {
        destinations.add(DispatchDestination.observer);
      }
    }
    // R3/N2: independent push lane. Registered only when a push sink is
    // composed, so origins that intentionally skip observers (scheduled,
    // proactive, group AI, Agent write-back) still reach push.
    if (plan.push && _services?.maybeGet<PushDeliverySink>() != null) {
      destinations.add(DispatchDestination.push);
    }
    if (destinations.isEmpty) {
      return const EnqueueReceipt(indexAck: false, eventAck: false);
    }
    final nowIso = now.toIso8601String();
    final created = destinations.toSet();
    for (final destination in destinations) {
      await tx.execute(
        '''
INSERT INTO message_dispatch_jobs(
  message_id,operation,revision,destination,origin,conversation_id,
  state,attempts,next_attempt_at,created_at
) VALUES(?,?,?,?,?,?,'ready',0,?,?)
ON CONFLICT(message_id,operation,revision,destination) DO NOTHING
''',
        [
          messageId,
          operation,
          revision,
          destination,
          origin,
          conversationId,
          nowIso,
          nowIso,
        ],
      );
    }
    // A receipt acknowledges the lanes requested for this key. On a repeated
    // registration the rows already exist, so the same lanes are acknowledged.
    final indexAck = created.contains(DispatchDestination.index);
    final eventAck = created.contains(DispatchDestination.event);
    _signal();
    return EnqueueReceipt(indexAck: indexAck, eventAck: eventAck);
  }

  // ---------------------------------------------------------------------------
  // Legacy accepted-intent API (kept for old pending rows and older callers)
  // ---------------------------------------------------------------------------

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

  /// Completes when every ready job in both lanes has been dispatched.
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
        final dispatch = await _database.query(
          "SELECT 1 FROM message_dispatch_jobs WHERE state='ready' LIMIT 1",
        );
        final legacy = await _database.query(
          "SELECT 1 FROM accepted_message_jobs WHERE state='ready' LIMIT 1",
        );
        if (dispatch.isEmpty && legacy.isEmpty) return;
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
      final dispatch = await _claimDispatchOne();
      if (dispatch != null) {
        try {
          await _runDispatch(dispatch);
        } finally {
          await _releaseDispatchIfLeased(dispatch);
        }
        continue;
      }
      final legacy = await _claimOne();
      if (legacy != null) {
        try {
          await _run(legacy);
        } finally {
          // Release the claimed row when `_run` could not finish it.
          await _releaseIfLeased(legacy);
        }
        continue;
      }
      final wake = _wake;
      await Future.any<void>([
        wake.future,
        Future<void>.delayed(pollInterval),
      ]);
    }
  }

  // ---------------------------------------------------------------------------
  // Per-destination lane
  // ---------------------------------------------------------------------------

  Future<_DispatchJob?> _claimDispatchOne() async {
    final now = _nowIso();
    try {
      return await _database.transaction((tx) async {
        // Preserve registration order per (message, operation, revision): a
        // destination is claimed only while no sibling destination of the same
        // key is in flight. A destination waiting for its retry backoff holds
        // no lease, so it never blocks the remaining destinations.
        final rows = await tx.query(
          '''
SELECT j.message_id,j.operation,j.revision,j.destination,j.origin,
       j.conversation_id,j.attempts
FROM message_dispatch_jobs j
WHERE j.state='ready' AND j.lease_until IS NULL AND j.next_attempt_at <= ?
  AND NOT EXISTS (
    SELECT 1 FROM message_dispatch_jobs busy
    WHERE busy.message_id=j.message_id AND busy.operation=j.operation
      AND busy.revision=j.revision AND busy.lease_until IS NOT NULL
  )
ORDER BY j.created_at, j.rowid
LIMIT 1
''',
          [now],
        );
        if (rows.isEmpty) return null;
        final row = rows.single;
        final claimed = await tx.execute(
          '''
UPDATE message_dispatch_jobs
SET lease_until=?, attempts=attempts+1
WHERE message_id=? AND operation=? AND revision=? AND destination=?
  AND state='ready' AND lease_until IS NULL
''',
          [
            now,
            row['message_id'],
            row['operation'],
            row['revision'],
            row['destination'],
          ],
        );
        if (claimed != 1) return null;
        return _DispatchJob(
          messageId: row['message_id']! as String,
          operation: row['operation']! as String,
          revision: row['revision']! as int,
          destination: row['destination']! as String,
          origin: row['origin']! as String,
          conversationId: row['conversation_id']! as String,
          attempts: (row['attempts'] as int) + 1,
          lease: now,
        );
      });
    } catch (_) {
      return null;
    }
  }

  Future<void> _runDispatch(_DispatchJob job) async {
    Result<StoredMessage>? loaded;
    try {
      loaded = await _messages.read(
        conversationId: job.conversationId,
        messageId: job.messageId,
      );
    } catch (_) {
      await _retryDispatch(job, 'storage');
      return;
    }
    final message = loaded.isOk ? loaded.value : null;
    if (message == null && job.operation != MessageOperation.delete) {
      await _finishDispatch(job, failureCode: 'missing_message');
      return;
    }
    // Revalidate the effective revision before producing any effect. A stale
    // append (message edited/recalled since commit) or a superseded revision
    // job completes without side effects; the newer job owns the new state.
    if (message != null && message.revision != job.revision) {
      await _finishDispatch(job, failureCode: 'stale_revision');
      return;
    }

    final destination = job.destination;
    if (destination == DispatchDestination.index) {
      final blind = _blindIndex;
      if (blind == null) {
        await _finishDispatch(job);
        return;
      }
      try {
        if (job.operation == MessageOperation.recall ||
            job.operation == MessageOperation.delete) {
          await blind.removeMessage(job.messageId);
        } else if (message != null &&
            message.kind != MessageKind.flash &&
            message.body['recalled'] != true) {
          await blind.indexMessage(
            messageId: message.messageId,
            conversationId: message.conversationId,
            body: message.body,
          );
        }
      } catch (_) {
        await _retryDispatch(job, 'index');
        return;
      }
      await _finishDispatch(job);
      return;
    }

    if (destination == DispatchDestination.event) {
      try {
        if (job.operation == MessageOperation.append) {
          if (message != null && message.kind != MessageKind.flash) {
            _services
                ?.maybeGet<MessageEventPublisher>()
                ?.publishMessageEvent(message.toPayload());
          }
        } else if (message != null &&
            message.revision >= 1 &&
            message.kind != MessageKind.flash) {
          _services
              ?.maybeGet<MessageRevisionPublisher>()
              ?.publishMessageRevision(message.toPayload());
        }
      } catch (_) {
        await _retryDispatch(job, 'event');
        return;
      }
      await _finishDispatch(job);
      return;
    }

    if (destination == DispatchDestination.push) {
      final sink = _services?.maybeGet<PushDeliverySink>();
      if (sink == null) {
        await _finishDispatch(job, failureCode: 'push_unavailable');
        return;
      }
      final source = message?.body['source'];
      try {
        // Registration only: the sink creates/supersedes/cancels delivery rows
        // in a short transaction and signals its own gateway executor. Vendor
        // network I/O never runs on this worker (R3/N2).
        await sink.onMessageDispatch(
          PushDispatchEvent(
            messageId: job.messageId,
            conversationId: job.conversationId,
            operation: job.operation,
            origin: job.origin,
            revision: job.revision,
            senderId: message?.senderId,
            seq: message?.seq,
            source: source is String ? source : null,
            kindWire: message?.kind.wire,
            recalled: message?.body['recalled'] == true,
          ),
        );
      } catch (_) {
        await _retryDispatch(job, 'push');
        return;
      }
      await _finishDispatch(job);
      return;
    }

    if (destination == DispatchDestination.observer ||
        destination.startsWith(DispatchDestination.observerPrefix)) {
      if (job.operation != MessageOperation.append || message == null) {
        await _finishDispatch(job, failureCode: 'unknown_destination');
        return;
      }
      final AcceptedMessageObserver? observer;
      if (destination == DispatchDestination.observer) {
        observer = _services?.maybeGet<AcceptedMessageObserver>();
      } else {
        final id = destination.substring(
          DispatchDestination.observerPrefix.length,
        );
        observer = _services?.maybeGet<AcceptedMessageObservers>()?.byId(id);
      }
      if (observer == null) {
        await _finishDispatch(job, failureCode: 'observer_unavailable');
        return;
      }
      try {
        await observer.onAccepted(message);
      } catch (_) {
        await _retryDispatch(job, 'observer');
        return;
      }
      await _finishDispatch(job);
      return;
    }

    await _finishDispatch(job, failureCode: 'unknown_destination');
  }

  Future<void> _finishDispatch(_DispatchJob job, {String? failureCode}) async {
    try {
      await _database.execute(
        '''
UPDATE message_dispatch_jobs
SET state='done', lease_until=NULL, completed_at=?, failure_code=?
WHERE message_id=? AND operation=? AND revision=? AND destination=?
''',
        [
          _nowIso(),
          failureCode,
          job.messageId,
          job.operation,
          job.revision,
          job.destination,
        ],
      );
    } catch (_) {}
  }

  Future<void> _retryDispatch(_DispatchJob job, String failureCode) async {
    if (job.attempts >= maxAttempts) {
      await _finishDispatch(job, failureCode: failureCode);
      return;
    }
    final seconds = 2 * job.attempts * job.attempts;
    final next = _clock.now().toUtc().add(
      _retryBackoff?.call(job.attempts) ?? Duration(seconds: seconds),
    );
    try {
      await _database.execute(
        '''
UPDATE message_dispatch_jobs
SET lease_until=NULL, next_attempt_at=?
WHERE message_id=? AND operation=? AND revision=? AND destination=?
  AND state='ready'
''',
        [
          next.toIso8601String(),
          job.messageId,
          job.operation,
          job.revision,
          job.destination,
        ],
      );
    } catch (_) {}
  }

  Future<void> _releaseDispatchIfLeased(_DispatchJob job) async {
    try {
      await _database.execute(
        '''
UPDATE message_dispatch_jobs
SET lease_until=NULL
WHERE message_id=? AND operation=? AND revision=? AND destination=?
  AND state='ready' AND lease_until=?
''',
        [
          job.messageId,
          job.operation,
          job.revision,
          job.destination,
          job.lease,
        ],
      );
    } catch (_) {}
  }

  // ---------------------------------------------------------------------------
  // Legacy lane (`accepted_message_jobs`)
  // ---------------------------------------------------------------------------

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

  /// Resolves legacy intents left behind by a crash between append and
  /// promotion. New sends register atomically and never create `pending` rows.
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

final class _DispatchJob {
  const _DispatchJob({
    required this.messageId,
    required this.operation,
    required this.revision,
    required this.destination,
    required this.origin,
    required this.conversationId,
    required this.attempts,
    required this.lease,
  });

  final String messageId;
  final String operation;
  final int revision;
  final String destination;
  final String origin;
  final String conversationId;
  final int attempts;
  final String lease;
}
