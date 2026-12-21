/// R3/N2 local delivery ledger and offline receipt queue.
///
/// The device records the push facts it actually observed — `hint`,
/// `received`, `displayed` (and, in principle, `read`) — in a small persisted
/// outbox and uploads them in bounded batches of at most
/// [pushMaxReceiptBatch]. Facts survive a restart, offline periods and host
/// failures; a permanently rejected fact is dropped, a transient failure is
/// retried with the shared bounded backoff ([pushRetryDelay]).
///
/// Privacy boundary: the file contains only neutral metadata — kind,
/// occurredAt, opaque deliveryId and the message identity (intentKey,
/// revision, conversationId, messageId, seq) — never message text, titles,
/// sender names or vendor tokens. The file is account-scoped: adopting another
/// account deletes a queue left by the previous one, and receipts for a
/// non-active account are dropped instead of queued.
///
/// Local observation is not business delivery: a `hint` never produces a
/// `received` fact; only a persisted effective message does.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';

import '../../net/host_connection.dart';
import '../../net/push_api.dart';

/// One queued receipt with its retry bookkeeping.
class _QueuedReceipt {
  _QueuedReceipt({
    required this.fact,
    required this.accountId,
    this.attempts = 0,
    this.nextAttemptAt,
  });

  final PushReceiptFact fact;
  final String accountId;
  int attempts;
  DateTime? nextAttemptAt;

  /// Stable dedupe identity: one pending fact per (kind, deliveryId) for a
  /// delivery-referenced receipt or per (kind, intentKey) for a business one.
  /// The host is the idempotency authority; the queue only avoids resending
  /// something it already has pending.
  String get dedupeKey => fact.deliveryId != null
      ? '${fact.kind.wire}|${fact.deliveryId}'
      : '${fact.kind.wire}|${fact.intentKey}';

  Map<String, Object?> toJson() => {
    'fact': fact.toJson(),
    'accountId': accountId,
    'attempts': attempts,
    if (nextAttemptAt != null)
      'nextAttemptAt': nextAttemptAt!.toUtc().toIso8601String(),
  };

  static _QueuedReceipt? tryParse(Object? raw, String accountId) {
    if (raw is! Map) return null;
    const allowed = {'fact', 'accountId', 'attempts', 'nextAttemptAt'};
    for (final key in raw.keys) {
      if (key is! String || !allowed.contains(key)) return null;
    }
    if (raw['accountId'] != accountId) return null;
    final attemptsRaw = raw['attempts'];
    if (attemptsRaw != null && (attemptsRaw is! int || attemptsRaw < 0)) {
      return null;
    }
    DateTime? next;
    final nextRaw = raw['nextAttemptAt'];
    if (nextRaw != null) {
      if (nextRaw is! String) return null;
      next = DateTime.tryParse(nextRaw)?.toUtc();
      if (next == null) return null;
    }
    try {
      final fact = PushReceiptFact.parse(raw['fact']);
      return _QueuedReceipt(
        fact: fact,
        accountId: accountId,
        attempts: attemptsRaw is int ? attemptsRaw : 0,
        nextAttemptAt: next,
      );
    } on FormatException {
      return null;
    }
  }
}

/// Result of one flush round (diagnostics/tests; never contains content).
class PushReceiptFlushOutcome {
  const PushReceiptFlushOutcome({
    this.recorded = 0,
    this.duplicate = 0,
    this.rejected = 0,
    this.droppedMalformed = 0,
    this.remaining = 0,
    this.failed = false,
    this.skipped = false,
    this.retryAt,
  });

  final int recorded;
  final int duplicate;
  final int rejected;

  /// Facts dropped because the host answered the whole batch with a 400
  /// (non-retryable format rejection) despite local validation.
  final int droppedMalformed;
  final int remaining;

  /// At least one batch failed transiently and was kept with a backoff.
  final bool failed;

  /// The ledger was not bound to the requested account or had no connection.
  final bool skipped;

  /// Earliest time the next kept batch becomes due, when one failed.
  final DateTime? retryAt;
}

/// Durable local receipt ledger + offline outbox for one account at a time.
class PushDeliveryLedger {
  PushDeliveryLedger(this.directory);

  final Directory directory;

  /// File name under the app data directory.
  static const String fileName = 'push_receipts.json';
  static const int formatVersion = 1;

  /// Upper bound on queued facts; beyond this the oldest pending fact is
  /// dropped so the newest evidence (which reflects the current state) wins.
  static const int maxPending = 500;

  String? _accountId;
  final List<_QueuedReceipt> _queue = [];
  bool _loaded = false;
  int _epoch = 0;
  Future<void> _writeChain = Future<void>.value();
  Future<void> _flushChain = Future<void>.value();

  String? get accountId => _accountId;
  int get pendingCount => _queue.length;
  bool get hasPending => _queue.isNotEmpty;

  /// Pending count that is due at [now] (kept for runtime retry checks).
  int dueCount(DateTime now) => _queue
      .where((item) => item.nextAttemptAt == null || !item.nextAttemptAt!.isAfter(now))
      .length;

  /// Earliest next retry time among kept items after a failed flush.
  DateTime? get nextRetryAt {
    DateTime? earliest;
    for (final item in _queue) {
      final next = item.nextAttemptAt;
      if (next == null) return null;
      if (earliest == null || next.isBefore(earliest)) earliest = next;
    }
    return earliest;
  }

  File get _file => File('${directory.path}${Platform.pathSeparator}$fileName');

  /// Binds the ledger to [accountId] and loads its durable queue.
  ///
  /// A queue left by a different account, an unreadable file or a file with an
  /// unexpected shape is deleted instead of reused. With a null account the
  /// queue is cleared: an unauthenticated device has no account to attribute
  /// facts to.
  Future<void> adoptAccount(String? accountId) async {
    final epoch = ++_epoch;
    _queue.clear();
    _accountId = accountId;
    _loaded = true;
    if (accountId == null) {
      _deleteFile();
      return;
    }
    final file = _file;
    if (!file.existsSync()) return;
    try {
      // File IO is synchronous on purpose: the queue is small (<= 500 neutral
      // facts) and a fact must be durable before its HTTP attempt starts. It
      // also means a write can never interleave with a logout/switch clear.
      final raw = file.readAsStringSync();
      final decoded = jsonDecode(raw);
      if (decoded is! Map) throw const FormatException();
      const allowed = {'v', 'accountId', 'receipts'};
      for (final key in decoded.keys) {
        if (key is! String || !allowed.contains(key)) {
          throw const FormatException();
        }
      }
      if (decoded['v'] != formatVersion || decoded['accountId'] != accountId) {
        throw const FormatException();
      }
      final rows = decoded['receipts'];
      if (rows is! List || rows.length > maxPending) {
        throw const FormatException();
      }
      final loaded = <_QueuedReceipt>[];
      for (final row in rows) {
        final item = _QueuedReceipt.tryParse(row, accountId);
        if (item == null) throw const FormatException();
        loaded.add(item);
      }
      // Re-check the epoch: a logout/account switch while the file was being
      // read must win over a stale load.
      if (epoch != _epoch) return;
      _queue
        ..clear()
        ..addAll(loaded);
    } on FormatException {
      if (epoch == _epoch) _deleteFile();
    } on FileSystemException {
      // An unreadable queue is discarded rather than guessed at.
      if (epoch == _epoch) _deleteFile();
    }
  }

  /// Discards every queued fact and the persisted file (logout / switch).
  Future<void> clear() async {
    _epoch++;
    _queue.clear();
    _accountId = null;
    _loaded = true;
    _deleteFile();
  }

  void _deleteFile() {
    try {
      final file = _file;
      if (file.existsSync()) file.deleteSync();
    } on FileSystemException {
      // Best-effort cleanup; a leftover file from another account is rejected
      // by the account check on the next adopt.
    }
  }

  // -------------------------------------------------------------------------
  // Recording facts
  // -------------------------------------------------------------------------

  /// Records one `hint` fact for an opaque delivery reference.
  Future<bool> recordHint({
    required String accountId,
    required String deliveryId,
    required DateTime occurredAt,
  }) => _record(
    accountId,
    PushReceiptFact(
      kind: PushReceiptKind.hint,
      occurredAt: occurredAt.toUtc(),
      deliveryId: deliveryId,
    ),
  );

  /// Records a business-referenced fact (`received` or `displayed`).
  ///
  /// Returns false when the fact is invalid or belongs to a non-active
  /// account; nothing is queued in that case.
  Future<bool> recordBusiness({
    required String accountId,
    required PushReceiptKind kind,
    required String intentKey,
    required int revision,
    required String conversationId,
    required String messageId,
    required int seq,
    required DateTime occurredAt,
  }) {
    if (kind != PushReceiptKind.received && kind != PushReceiptKind.displayed) {
      return Future<bool>.value(false);
    }
    return _record(
      accountId,
      PushReceiptFact(
        kind: kind,
        occurredAt: occurredAt.toUtc(),
        intentKey: intentKey,
        revision: revision,
        conversationId: conversationId,
        messageId: messageId,
        seq: seq,
      ),
    );
  }

  /// Records several business facts with a single durable write.
  Future<int> recordBusinessAll(
    String accountId,
    Iterable<PushReceiptFact> facts,
  ) async {
    if (!_loaded || accountId.isEmpty || accountId != _accountId) return 0;
    var changed = false;
    var accepted = 0;
    for (final fact in facts) {
      // Validate against the same shape the host enforces; a malformed fact is
      // skipped so it can never poison the queue or break the sync path.
      try {
        PushReceiptFact.parse(fact.toJson());
      } on FormatException {
        continue;
      }
      if (fact.kind != PushReceiptKind.received &&
          fact.kind != PushReceiptKind.displayed) {
        continue;
      }
      if (_enqueue(accountId, fact)) {
        changed = true;
        accepted++;
      }
    }
    if (changed) await _persist();
    return accepted;
  }

  Future<bool> _record(String accountId, PushReceiptFact fact) async {
    if (!_loaded || accountId.isEmpty || accountId != _accountId) return false;
    if (!_enqueue(accountId, fact)) return false;
    await _persist();
    return true;
  }

  bool _enqueue(String accountId, PushReceiptFact fact) {
    final item = _QueuedReceipt(fact: fact, accountId: accountId);
    final key = item.dedupeKey;
    for (var i = 0; i < _queue.length; i++) {
      final existing = _queue[i];
      if (existing.dedupeKey != key) continue;
      // First fact wins (same as the host); for a business fact a strictly
      // higher revision replaces the still-unsent one so the host merges the
      // effective revision when it validates the reference.
      if (fact.revision != null &&
          existing.fact.revision != null &&
          fact.revision! > existing.fact.revision! &&
          existing.attempts == 0) {
        _queue[i] = item;
        return true;
      }
      return false;
    }
    if (_queue.length >= maxPending) {
      _queue.removeAt(0);
    }
    _queue.add(item);
    return true;
  }

  // -------------------------------------------------------------------------
  // Persistence
  // -------------------------------------------------------------------------

  Future<void> _persist() {
    final snapshot = _encode();
    final epoch = _epoch;
    final account = _accountId;
    final next = _writeChain.then((_) {
      if (epoch != _epoch || account == null || account != _accountId) {
        return;
      }
      try {
        // Synchronous write: the fact is durable before the future completes
        // and a write can never interleave with a logout/account-switch clear.
        directory.createSync(recursive: true);
        _file.writeAsStringSync(snapshot, flush: true);
      } on FileSystemException {
        // A failed write keeps the in-memory queue; the next successful write
        // or flush persists it again. The fact is still attempted online.
      }
    });
    _writeChain = next.catchError((Object _) {});
    return next;
  }

  String _encode() => jsonEncode({
    'v': formatVersion,
    'accountId': _accountId ?? '',
    'receipts': [for (final item in _queue) item.toJson()],
  });

  // -------------------------------------------------------------------------
  // Flushing
  // -------------------------------------------------------------------------

  /// Uploads due pending facts in batches of at most 50.
  ///
  /// [force] retries even while a backoff is pending (used after a new session
  /// or a proven-online reconnect); the periodic path leaves it false so the
  /// bounded backoff is honoured. Flushes are serialized; a flush never throws
  /// and never drops a transient failure.
  Future<PushReceiptFlushOutcome> flush(
    PushApi api, {
    bool force = false,
    DateTime? now,
    String? accountId,
  }) {
    final previous = _flushChain;
    late final Future<PushReceiptFlushOutcome> run;
    run = previous.then(
      (_) => _flushNow(api, force: force, now: now, accountId: accountId),
    );
    _flushChain = run.then((_) {}, onError: (Object _) {});
    return run;
  }

  Future<PushReceiptFlushOutcome> _flushNow(
    PushApi api, {
    required bool force,
    required DateTime? now,
    required String? accountId,
  }) async {
    if (!_loaded || _accountId == null) {
      return const PushReceiptFlushOutcome(skipped: true);
    }
    if (accountId != null && accountId != _accountId) {
      return const PushReceiptFlushOutcome(skipped: true);
    }
    final currentAccount = _accountId!;
    var recorded = 0;
    var duplicate = 0;
    var rejected = 0;
    var droppedMalformed = 0;
    var changed = false;
    var failed = false;
    DateTime? retryAt;
    final epoch = _epoch;

    while (true) {
      final current = now ?? DateTime.now().toUtc();
      final batch = <_QueuedReceipt>[];
      for (final item in _queue) {
        if (!force &&
            item.nextAttemptAt != null &&
            item.nextAttemptAt!.isAfter(current)) {
          continue;
        }
        batch.add(item);
        if (batch.length >= pushMaxReceiptBatch) break;
      }
      if (batch.isEmpty) break;
      final List<PushReceiptResult> results;
      try {
        results = await api.submitReceipts([
          for (final item in batch) item.fact,
        ]);
      } on HostRequestException catch (error) {
        if (epoch != _epoch || currentAccount != _accountId) {
          return PushReceiptFlushOutcome(
            recorded: recorded,
            duplicate: duplicate,
            rejected: rejected,
            droppedMalformed: droppedMalformed,
            remaining: _queue.length,
            skipped: true,
          );
        }
        if (error.failure.code == FailureCode.invalidArgument) {
          // The host rejected the whole batch shape (400). Locally validated
          // facts will not become valid by retrying them: drop this batch so it
          // cannot poison the queue forever.
          for (final item in batch) {
            _queue.remove(item);
          }
          droppedMalformed += batch.length;
          changed = true;
          continue;
        }
        failed = true;
        for (final item in batch) {
          item.attempts += 1;
          item.nextAttemptAt = current.add(pushRetryDelay(item.attempts));
        }
        retryAt = batch
            .map((item) => item.nextAttemptAt!)
            .reduce((a, b) => a.isBefore(b) ? a : b);
        changed = true;
        break;
      } on FormatException {
        // The host may have applied the batch but answered with an unreadable
        // body. Keep the facts and retry with backoff; the host is idempotent.
        failed = true;
        for (final item in batch) {
          item.attempts += 1;
          item.nextAttemptAt = current.add(pushRetryDelay(item.attempts));
        }
        retryAt = batch
            .map((item) => item.nextAttemptAt!)
            .reduce((a, b) => a.isBefore(b) ? a : b);
        changed = true;
        break;
      } catch (_) {
        // Transport failure (socket/timeout/etc.): keep everything, back off.
        failed = true;
        for (final item in batch) {
          item.attempts += 1;
          item.nextAttemptAt = current.add(pushRetryDelay(item.attempts));
        }
        retryAt = batch
            .map((item) => item.nextAttemptAt!)
            .reduce((a, b) => a.isBefore(b) ? a : b);
        changed = true;
        break;
      }
      if (epoch != _epoch || currentAccount != _accountId) {
        // Logout/switch while the request was in flight: the response must not
        // mutate the new account's queue.
        return PushReceiptFlushOutcome(
          recorded: recorded,
          duplicate: duplicate,
          rejected: rejected,
          droppedMalformed: droppedMalformed,
          remaining: _queue.length,
          skipped: true,
        );
      }
      // Every returned index covers one batch item; recorded, duplicate and
      // rejected are all settled (the client never retries a rejected fact).
      for (final result in results) {
        switch (result.status) {
          case PushReceiptResultStatus.recorded:
            recorded++;
          case PushReceiptResultStatus.duplicate:
            duplicate++;
          case PushReceiptResultStatus.rejected:
            rejected++;
        }
      }
      for (final item in batch) {
        _queue.remove(item);
      }
      changed = true;
    }

    if (changed) await _persist();
    return PushReceiptFlushOutcome(
      recorded: recorded,
      duplicate: duplicate,
      rejected: rejected,
      droppedMalformed: droppedMalformed,
      remaining: _queue.length,
      failed: failed,
      retryAt: retryAt,
    );
  }
}
