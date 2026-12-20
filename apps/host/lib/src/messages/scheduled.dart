import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import 'message_dispatch.dart';
import 'message_store.dart';
import 'sqlite_message_store.dart';

typedef ScheduledHistoryAccess =
    Future<int?> Function(
      Tx tx,
      String accountId,
      String conversationId, {
      required bool requirePost,
    });

typedef ScheduledAttachmentCheck =
    Future<Result<void>> Function(
      Tx tx, {
      required String ownerAccountId,
      required String attachmentId,
      required String conversationId,
    });

/// 定时消息：入库、到点投递、取消（FR-20、B-4）。
///
/// Delivery revalidates the pending row and current sender access inside the
/// transaction that appends the message and records its terminal state.
class ScheduledMessageService {
  ScheduledMessageService({
    required Database database,
    required ColumnCipher cipher,
    required SqliteMessageStore store,
    required ScheduledHistoryAccess historyAccess,
    ScheduledAttachmentCheck? attachmentCheck,
    this.clock = const SystemClock(),
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _store = store,
       _historyAccess = historyAccess,
       _attachmentCheck = attachmentCheck,
       _newId = newId ?? _randomId;

  final Database _database;
  final ColumnCipher _cipher;
  final SqliteMessageStore _store;
  final ScheduledHistoryAccess _historyAccess;
  final ScheduledAttachmentCheck? _attachmentCheck;
  final Clock clock;
  final String Function() _newId;

  /// Optional post-commit sink wired by the composing messages module. It is
  /// called only for a newly appended scheduled message, never inside the SQL
  /// transaction that records the append and terminal status.
  Future<void> Function(StoredMessage message)? onDelivered;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  static const _maxDelay = Duration(hours: 24);
  static const _readLimit = 50;
  static const _maxReadLimit = 100;
  static const _dueBatchLimit = 100;
  static const _statuses = {'pending', 'delivered', 'cancelled', 'expired'};
  static final _clientIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  Future<Result<Map<String, Object?>>> schedule({
    required String conversationId,
    required String senderId,
    required MessageKind kind,
    required Map<String, Object?> body,
    required DateTime deliverAt,
    ScheduledAttachmentCheck? attachmentCheck,
    String? clientScheduledId,
  }) async {
    final clientId = clientScheduledId;
    if (clientId != null && !_clientIdPattern.hasMatch(clientId)) {
      return err(FailureCode.invalidArgument, 'Invalid clientScheduledId');
    }
    final at = deliverAt.toUtc();
    final String encoded;
    try {
      encoded = jsonEncode(body);
    } on JsonUnsupportedObjectError {
      return err(FailureCode.invalidArgument, 'Body must be a JSON object');
    }
    return _database.transaction((tx) async {
      final now = clock.now().toUtc();
      if (!at.isAfter(now)) {
        return err(
          FailureCode.invalidArgument,
          'deliverAt must be in the future',
        );
      }
      if (await _historyAccess(
            tx,
            senderId,
            conversationId,
            requirePost: true,
          ) ==
          null) {
        return _notFound();
      }
      final attachmentId = body['attachmentId'];
      if (attachmentId != null) {
        if (attachmentId is! String) {
          return err(FailureCode.invalidArgument, 'invalid attachmentId');
        }
        final check = attachmentCheck ?? _attachmentCheck;
        if (check == null) {
          return err(FailureCode.internal, 'attachments unavailable');
        }
        final sendable = await check(
          tx,
          ownerAccountId: senderId,
          attachmentId: attachmentId,
          conversationId: conversationId,
        );
        if (sendable.isErr) return Err(sendable.failureOrNull!);
      }
      // A retried call reuses the caller key: return the already scheduled row
      // instead of scheduling the same logical write twice. Access was checked
      // above, so a revoked sender can never recover a previous row.
      if (clientId != null) {
        final existing = await _byClientId(
          tx,
          conversationId: conversationId,
          senderId: senderId,
          clientId: clientId,
        );
        if (existing != null) return Ok(existing);
      }
      final id = _newId();
      try {
        await tx.execute(
          '''
INSERT INTO scheduled_messages(id, conversation_id, sender_id, kind, body, deliver_at, deliver_at_us, status, created_at, client_scheduled_id)
VALUES (?, ?, ?, ?, ?, ?, ?, 'pending', ?, ?)
''',
          [
            id,
            conversationId,
            senderId,
            kind.wire,
            _cipher.encrypt(encoded, aad: 'scheduled_messages:body:$id'),
            at.toIso8601String(),
            at.microsecondsSinceEpoch,
            now.toIso8601String(),
            clientId,
          ],
        );
      } on Exception {
        // The unique index is the concurrency backstop: a racing duplicate
        // aborts only this statement, so the transaction can still return the
        // winner's row instead of failing the retry.
        if (clientId != null) {
          final raced = await _byClientId(
            tx,
            conversationId: conversationId,
            senderId: senderId,
            clientId: clientId,
          );
          if (raced != null) return Ok(raced);
        }
        rethrow;
      }
      return Ok({
        'id': id,
        'conversationId': conversationId,
        'deliverAt': at.toIso8601String(),
        'status': 'pending',
      });
    });
  }

  Future<Map<String, Object?>?> _byClientId(
    Tx tx, {
    required String conversationId,
    required String senderId,
    required String clientId,
  }) async {
    final rows = await tx.query(
      '''SELECT id, deliver_at, status FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND client_scheduled_id=?''',
      [conversationId, senderId, clientId],
    );
    if (rows.isEmpty) return null;
    return {
      'id': rows.single['id'],
      'conversationId': conversationId,
      'deliverAt': rows.single['deliver_at'],
      'status': rows.single['status'],
    };
  }

  /// Sender-only bounded metadata readback. No body or other owner's rows.
  /// Status stays recoverable after the sender leaves or loses posting access.
  ///
  /// Without [status] the legacy newest-created-50 view is preserved. With
  /// [status] rows are ordered by due time and id and returned with a stable
  /// cursor, so an old pending schedule remains discoverable after newer
  /// terminal records push it out of the legacy list.
  ///
  /// R3/M3: the status page keeps the legacy `(COALESCE(deliver_at_us,0), id)`
  /// order, but without a temp sort on every page. Non-null due times use the
  /// `(conversation_id, sender_id, status, deliver_at_us, id)` range of
  /// `idx_scheduled_owner_status_due` directly; legacy rows whose
  /// `deliver_at_us` backfill stayed NULL are treated as due time 0 and read
  /// by a bounded `deliver_at_us IS NULL` range in the same read transaction.
  /// Both branches are merged in Dart by `(deliver_at_us ?? 0, id)`, so the
  /// cursor bytes and page order are identical to the earlier COALESCE query.
  Future<Result<Map<String, Object?>>> readOwn({
    required String conversationId,
    required String senderId,
    String? scheduledId,
    String? status,
    int limit = _readLimit,
    String? cursor,
    // R3/T3: optional display-only IANA zone suggestion (usually the device
    // zone). It never affects when the message fires (deliverAt is absolute
    // UTC) and an unknown id is rejected by the route before reaching here.
    String? timeZoneId,
  }) async {
    if (limit < 1 || limit > _maxReadLimit) {
      return err(FailureCode.invalidArgument, 'bad limit');
    }
    if (status != null && !_statuses.contains(status)) {
      return err(FailureCode.invalidArgument, 'bad status');
    }
    if (scheduledId != null && (status != null || cursor != null)) {
      return err(FailureCode.invalidArgument, 'bad query');
    }
    if (status == null && cursor != null) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    _ReadCursor? after;
    if (cursor != null) {
      final decoded = _decodeReadCursor(cursor, status!);
      if (decoded.isErr) return Err(decoded.failureOrNull!);
      after = decoded.value;
    }
    final resolver = timeZoneId == null
        ? ScheduleTimeResolver.unknown
        : ScheduleTimeResolver.resolve(timeZoneId: timeZoneId);
    final now = clock.now().toUtc();
    Map<String, Object?> view(Map<String, Object?> row) =>
        _view(row, resolver: resolver, now: now);
    return _database.transaction((tx) async {
      if (scheduledId != null) {
        final rows = await tx.query(
          '''SELECT id,conversation_id,deliver_at,status FROM scheduled_messages
WHERE id=? AND conversation_id=? AND sender_id=?''',
          [scheduledId, conversationId, senderId],
        );
        if (rows.isEmpty) return _notFound();
        return Ok({
          'scheduledMessages': [view(rows.single)],
          'hasMore': false,
          ..._projection(now, resolver),
        });
      }
      if (status == null) {
        final rows = await tx.query(
          '''SELECT id,conversation_id,deliver_at,status FROM scheduled_messages
WHERE conversation_id=? AND sender_id=?
ORDER BY CASE WHEN status='pending' THEN 0 ELSE 1 END,
  CASE WHEN status='pending' THEN COALESCE(deliver_at_us,0) END ASC,
  CASE WHEN status='pending' THEN id END ASC,
  rowid DESC LIMIT ?''',
          [conversationId, senderId, limit + 1],
        );
        return Ok({
          'scheduledMessages': [
            for (final row in rows.take(limit)) view(row),
          ],
          'hasMore': rows.length > limit,
          ..._projection(now, resolver),
        });
      }
      // Two index ranges replace the single COALESCE sort:
      //  * non-null due rows: `(deliver_at_us, id) > (afterUs, afterId)`;
      //  * legacy NULL due rows behave as due time 0 and only precede a cursor
      //    with `afterUs <= 0` (`afterUs == 0` also needs `id > afterId`).
      // Each branch is bounded to limit+1 rows; the merge below picks the
      // actual page and whether another page exists.
      final pageSize = limit + 1;
      final rows = <Map<String, Object?>>[];
      if (after == null) {
        rows.addAll(
          await tx.query(
            '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NOT NULL
ORDER BY deliver_at_us, id LIMIT ?''',
            [conversationId, senderId, status, pageSize],
          ),
        );
      } else {
        rows.addAll(
          await tx.query(
            '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NOT NULL
  AND (deliver_at_us, id) > (?, ?)
ORDER BY deliver_at_us, id LIMIT ?''',
            [
              conversationId,
              senderId,
              status,
              after.afterUs,
              after.afterId,
              pageSize,
            ],
          ),
        );
      }
      if (after == null || after.afterUs <= 0) {
        final nullOnlyAfterId = after != null && after.afterUs == 0;
        rows.addAll(
          await tx.query(
            '''SELECT id,conversation_id,deliver_at,status,deliver_at_us
FROM scheduled_messages
WHERE conversation_id=? AND sender_id=? AND status=? AND deliver_at_us IS NULL${nullOnlyAfterId ? ' AND id > ?' : ''}
ORDER BY id LIMIT ?''',
            [
              conversationId,
              senderId,
              status,
              if (nullOnlyAfterId) after.afterId,
              pageSize,
            ],
          ),
        );
      }
      rows.sort((a, b) {
        final byDue = ((a['deliver_at_us'] as int?) ?? 0).compareTo(
          (b['deliver_at_us'] as int?) ?? 0,
        );
        if (byDue != 0) return byDue;
        return (a['id'] as String).compareTo(b['id'] as String);
      });
      final page = rows.take(limit).toList();
      final hasMore = rows.length > limit;
      return Ok({
        'scheduledMessages': [for (final row in page) view(row)],
        'hasMore': hasMore,
        if (hasMore) 'nextCursor': _encodeReadCursor(status, page.last),
        ..._projection(now, resolver),
      });
    });
  }

  String _encodeReadCursor(String status, Map<String, Object?> row) =>
      base64Url.encode(
        utf8.encode(
          jsonEncode({
            'v': 1,
            's': status,
            'u': (row['deliver_at_us'] as int?) ?? 0,
            'i': row['id'],
          }),
        ),
      );

  Result<_ReadCursor> _decodeReadCursor(String raw, String status) {
    if (raw.isEmpty || raw.length > 4096) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
    try {
      final decoded = jsonDecode(
        utf8.decode(base64Url.decode(base64Url.normalize(raw))),
      );
      if (decoded is! Map<String, dynamic> ||
          decoded['v'] != 1 ||
          decoded['s'] != status ||
          decoded['u'] is! int ||
          decoded['i'] is! String ||
          (decoded['i'] as String).isEmpty) {
        throw const FormatException();
      }
      return Ok(
        _ReadCursor(
          afterUs: decoded['u'] as int,
          afterId: decoded['i'] as String,
        ),
      );
    } catch (_) {
      return err(FailureCode.invalidArgument, 'bad cursor');
    }
  }

  /// R3/T3 per-ID projection appended to the legacy four keys. The legacy
  /// shape and semantics are unchanged; the catch-up deadline reuses the
  /// existing `_maxDelay` (24h) expiry rule instead of inventing a new one.
  Map<String, Object?> _view(
    Map<String, Object?> row, {
    required ScheduleTimeResolver resolver,
    required DateTime now,
  }) {
    final status = row['status'] as String;
    final at = DateTime.tryParse(row['deliver_at'] as String)?.toUtc();
    final pastCatchUp =
        status == 'pending' &&
        at != null &&
        !now.isBefore(at.add(_maxDelay));
    final pendingState = switch (status) {
      'pending' => pastCatchUp
          ? 'expired'
          : (at != null && !now.isBefore(at) ? 'due' : 'scheduled'),
      'delivered' => 'delivered',
      'cancelled' => 'cancelled',
      _ => 'expired',
    };
    final skipReason = switch (pendingState) {
      'expired' => 'expired',
      'cancelled' => 'cancelled',
      _ => null,
    };
    String? local;
    if (at != null) {
      final wall = resolver.localWall(at);
      if (wall != null) {
        local =
            '${wall.year.toString().padLeft(4, '0')}-${wall.month.toString().padLeft(2, '0')}-${wall.day.toString().padLeft(2, '0')} '
            '${wall.hour.toString().padLeft(2, '0')}:${wall.minute.toString().padLeft(2, '0')}';
      }
    }
    return {
      'id': row['id'],
      'conversationId': row['conversation_id'],
      'deliverAt': row['deliver_at'],
      'status': status,
      'nextDueLocal': status == 'pending' ? local : null,
      'catchUpUntilUtc': status == 'pending' && at != null
          ? at.add(_maxDelay).toIso8601String()
          : null,
      'pendingState': pendingState,
      'lastSkipReason': skipReason,
      'lastSkipDetail': pastCatchUp ? 'catch_up_elapsed' : null,
    };
  }

  Map<String, Object?> _projection(
    DateTime now,
    ScheduleTimeResolver resolver,
  ) => {
    'asOf': now.toIso8601String(),
    'timeZoneId': resolver.timeZoneId,
    'timeZoneSource': resolver.source == ScheduleTimeSource.iana
        ? 'iana'
        : 'unknown',
  };

  Future<Result<void>> cancel({
    required String conversationId,
    required String scheduledId,
    required String senderId,
  }) => _database.transaction((tx) async {
    final rows = await tx.query(
      'SELECT sender_id,status FROM scheduled_messages WHERE id=? AND conversation_id=?',
      [scheduledId, conversationId],
    );
    if (rows.isEmpty) return _notFoundResult<void>();
    if (rows.single['sender_id'] != senderId) {
      return err(FailureCode.forbidden, 'only the sender can cancel');
    }
    if (rows.single['status'] != 'pending') {
      return err(FailureCode.invalidArgument, 'not pending');
    }
    final changed = await tx.execute(
      "UPDATE scheduled_messages SET status='cancelled' WHERE id=? AND conversation_id=? AND sender_id=? AND status='pending'",
      [scheduledId, conversationId, senderId],
    );
    if (changed != 1) return _notFoundResult<void>();
    return const Ok(null);
  });

  Future<int> deliverDue({
    DateTime? now,
    Future<void> Function(StoredMessage message)? onDelivered,
  }) async {
    final current = now?.toUtc() ?? clock.now().toUtc();
    // Use the (status, deliver_at_us, id) index for a bounded due batch. The
    // small legacy branch covers rows whose historical time text could not be
    // backfilled; every candidate is still rechecked exactly inside the tx.
    final candidates = <Map<String, Object?>>[];
    final dueRows = await _database.query(
      '''SELECT id,deliver_at,deliver_at_us FROM scheduled_messages
WHERE status='pending' AND deliver_at_us IS NOT NULL AND deliver_at_us <= ?
ORDER BY deliver_at_us, id LIMIT ?''',
      [current.microsecondsSinceEpoch + 1000 * 1000, _dueBatchLimit],
    );
    candidates.addAll(dueRows);
    if (dueRows.length < _dueBatchLimit) {
      final legacyRows = await _database.query(
        '''SELECT id,deliver_at FROM scheduled_messages
WHERE status='pending' AND deliver_at_us IS NULL
ORDER BY rowid LIMIT ?''',
        [_dueBatchLimit - dueRows.length],
      );
      candidates.addAll(legacyRows);
    }
    var delivered = 0;
    for (final candidate in candidates) {
      final id = candidate['id'] as String;
      final dueAt = DateTime.tryParse(
        candidate['deliver_at'] as String,
      )?.toUtc();
      if (dueAt != null && dueAt.isAfter(current)) continue;
      try {
        final appended = await _database.transaction((tx) async {
          final freshRows = await tx.query(
            '''SELECT id,conversation_id,sender_id,kind,body,deliver_at,status
FROM scheduled_messages WHERE id=?''',
            [id],
          );
          if (freshRows.isEmpty || freshRows.single['status'] != 'pending') {
            return null;
          }
          final row = freshRows.single;
          final due = DateTime.tryParse(row['deliver_at'] as String)?.toUtc();
          final dispatchNow = now?.toUtc() ?? clock.now().toUtc();
          if (due == null) {
            await _terminalize(tx, id, 'cancelled');
            return null;
          }
          if (due.isAfter(dispatchNow)) return null;
          if (dispatchNow.difference(due) > _maxDelay) {
            await _terminalize(tx, id, 'expired');
            return null;
          }
          if (await _historyAccess(
                tx,
                row['sender_id'] as String,
                row['conversation_id'] as String,
                requirePost: true,
              ) ==
              null) {
            // The existing status vocabulary has no rejected state. A denied
            // due slot is terminal and cannot revive after membership returns.
            await _terminalize(tx, id, 'cancelled');
            return null;
          }
          final kind = MessageKind.tryParse(row['kind'] as String);
          final body = _decode(row);
          final attachmentId = body?['attachmentId'];
          final attachment = _attachmentCheck;
          final attachmentAllowed = attachmentId == null
              ? true
              : attachmentId is String &&
                    attachment != null &&
                    (await attachment(
                      tx,
                      ownerAccountId: row['sender_id'] as String,
                      attachmentId: attachmentId,
                      conversationId: row['conversation_id'] as String,
                    )).isOk;
          if (kind == null || body == null || !attachmentAllowed) {
            await _terminalize(tx, id, 'cancelled');
            return null;
          }
          final result = await _store.appendInTransaction(
            tx,
            conversationId: row['conversation_id'] as String,
            senderId: row['sender_id'] as String,
            clientMsgId: 'scheduled:$id',
            kind: kind,
            body: Map<String, Object?>.unmodifiable(body),
            // R3 M1: publication and indexing are registered inside the delivery
            // transaction; scheduled messages stay isolated from observers.
            origin: MessageOrigin.scheduled,
          );
          if (result.isErr) {
            if (result.failureOrNull!.code == FailureCode.invalidArgument) {
              await _terminalize(tx, id, 'cancelled');
              return null;
            }
            throw _ScheduledAppendFailure();
          }
          await _terminalize(tx, id, 'delivered');
          return result.value.duplicate ? null : result.value.message;
        });
        if (appended != null) {
          delivered++;
          final callback = onDelivered ?? this.onDelivered;
          if (callback != null) {
            try {
              await callback(appended);
              await _markPublished(id);
            } catch (_) {
              // The append is committed and delivered_published_at stays null;
              // a later tick retries fan-out/index at-least-once without
              // duplicating the message row.
            }
          }
        }
      } on Object {
        // Transient failures roll back append and status together; the existing
        // timer may retry only while the job remains pending and authorized.
      }
    }
    await _publishUnpublished(onDelivered ?? this.onDelivered);
    return delivered;
  }

  Future<void> _markPublished(String id) => _database.execute(
    '''UPDATE scheduled_messages SET delivered_published_at=?
WHERE id=? AND status='delivered' AND delivered_published_at IS NULL''',
    [clock.now().toUtc().toIso8601String(), id],
  );

  /// Recover delivered rows whose post-commit fan-out/index did not finish
  /// (for example a process exit between commit and callback). Bounded per
  /// tick; the message row itself already exists and is never appended again.
  Future<void> _publishUnpublished(
    Future<void> Function(StoredMessage message)? callback,
  ) async {
    if (callback == null) return;
    final rows = await _database.query(
      '''SELECT id,conversation_id,sender_id FROM scheduled_messages
WHERE status='delivered' AND delivered_published_at IS NULL
ORDER BY rowid LIMIT ?''',
      [_dueBatchLimit],
    );
    for (final row in rows) {
      final id = row['id'] as String;
      final stored = await _store.readByClientMsgId(
        conversationId: row['conversation_id'] as String,
        senderId: row['sender_id'] as String,
        clientMsgId: 'scheduled:$id',
      );
      if (stored.isErr) continue;
      try {
        await callback(stored.value);
        await _markPublished(id);
      } catch (_) {
        // Retry on the next bounded tick.
      }
    }
  }

  Future<void> _terminalize(Tx tx, String id, String status) async {
    final changed = await tx.execute(
      "UPDATE scheduled_messages SET status=? WHERE id=? AND status='pending'",
      [status, id],
    );
    if (changed != 1) throw _ScheduledAppendFailure();
  }

  Map<String, Object?>? _decode(Map<String, Object?> row) {
    try {
      final decoded = _cipher.decrypt(
        row['body'] as String,
        aad: 'scheduled_messages:body:${row['id']}',
      );
      if (decoded.isErr) return null;
      final body = jsonDecode(decoded.value);
      if (body is! Map<String, dynamic>) return null;
      return body.cast<String, Object?>();
    } on Object {
      return null;
    }
  }

  Result<Map<String, Object?>> _notFound() =>
      err(FailureCode.notFound, 'Not found');

  Result<T> _notFoundResult<T>() => err(FailureCode.notFound, 'Not found');
}

final class _ScheduledAppendFailure implements Exception {
  const _ScheduledAppendFailure();
}

final class _ReadCursor {
  const _ReadCursor({required this.afterUs, required this.afterId});

  final int afterUs;
  final String afterId;
}
