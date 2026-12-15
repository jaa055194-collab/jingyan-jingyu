import 'dart:async';
import 'dart:convert' show jsonEncode;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'outbox.dart';
import 'persistence.dart';
import 'sync_cursor.dart';

class DroppedMessage {
  const DroppedMessage(this.item, this.failure);
  final OutboxItem item;
  final Failure failure;
}

/// Durable operations are serialized, including transport, to prevent duplicate
/// concurrent flushes and lost snapshot updates. Call initialize before binding.
class ClientShellController {
  ClientShellController({
    required this.persistence,
    required Submit submit,
    required this.requestSync,
    Outbox? outbox,
    Clock clock = const SystemClock(),
  }) : outbox = outbox ?? Outbox(clock: clock),
       _submit = submit,
       _clock = clock;
  final ClientPersistence persistence;
  final Outbox outbox;
  final Submit _submit;
  final Future<void> Function(SyncRequestFrame) requestSync;
  final Clock _clock;
  final _serial = SerialOperations();
  final _cursors = <String, SyncCursor>{};
  final _messages = <String, List<MessageEventFrame>>{};
  final _drafts = <String, String>{};
  final _readSeq = <String, int>{};

  /// 宿主下发的账号+会话合并已读上界（所有设备已读的最大值，P2-01）。
  /// 只用于计算未读上界，不是本机用户的阅读位点，也不是本机设备游标。
  final _accountReadSeq = <String, int>{};

  /// 本机用户显式阅读、但尚未确认送达的 ack（每会话最大待送 seq，P2-01）。
  /// 与 [markRead] 的本地读位点同一次检查点提交；同步接收/实时消息不产生。
  final _pendingReadReceipts = <String, int>{};

  /// 每个会话已合并到的修订号（P1-03），用于向宿主请求增量修订。
  final _revisions = <String, int>{};

  /// Device-local confirmed edit markers, conversationId -> message ids.
  final _edited = <String, Set<String>>{};
  final _dropped = <DroppedMessage>[];
  bool _initialized = false;
  bool _gapRepairDone = false;
  int _requestId = 0;
  Future<FlushReport>? _flushFlight;

  List<DroppedMessage> get dropped => List.unmodifiable(_dropped);
  List<MessageEventFrame> messagesFor(String id) =>
      List.unmodifiable(_messages[id] ?? []);
  String draftFor(String id) => _drafts[id] ?? '';
  int readSeqFor(String id) => _readSeq[id] ?? 0;

  /// 宿主下发的账号+会话合并已读上界（所有设备最大值）；0 表示未知/旧宿主。
  int accountReadSeqFor(String id) => _accountReadSeq[id] ?? 0;

  /// 尚未确认送达的显式阅读回执（每会话最大待送 seq）；0 表示没有。
  int pendingReadReceiptFor(String id) => _pendingReadReceipts[id] ?? 0;

  /// 待补送回执的只读快照，供会话层在刷新/重连时逐会话补送。
  Map<String, int> get pendingReadReceipts =>
      Map<String, int>.unmodifiable(_pendingReadReceipts);

  Future<void> initialize() => _serial.run(() async {
    if (_initialized) return;
    final snapshot = await persistence.read();
    final data = snapshot?['shell'] as Map?;
    // A snapshot without this marker was written before page-atomic sync and
    // may have skipped visible rows below its committed cursor. A fresh shell
    // has no such history, so it never needs the one-time backfill; the marker
    // is written with its first checkpoint.
    _gapRepairDone = data == null || data['syncGapRepair'] == 1;
    if (data != null) {
      final restored = [
        for (final raw in data['outbox'] as List) _decodeItem(raw as Map),
      ];
      final messages = <String, List<MessageEventFrame>>{};
      for (final raw in data['messages'] as List) {
        final frame =
            decodeFrameMap(Map<String, Object?>.from(raw as Map)).value
                as MessageEventFrame;
        (messages[frame.conversationId] ??= []).add(frame);
      }
      final failures = [
        for (final raw in data['dropped'] as List)
          DroppedMessage(
            _decodeItem((raw as Map)['item'] as Map),
            Failure(
              FailureCode.values.byName(raw['code'] as String),
              raw['message'] as String,
            ),
          ),
      ];
      outbox.restore(restored);
      _messages.addAll(messages);
      _drafts.addAll(Map<String, String>.from(data['drafts'] as Map));
      final readSeq = data['readSeq'];
      if (readSeq is Map) {
        for (final entry in readSeq.entries) {
          final value = entry.value;
          if (entry.key is String && value is int && value > 0) {
            _readSeq[entry.key as String] = value;
          }
        }
      }
      final accountReadSeq = data['accountReadSeq'];
      if (accountReadSeq is Map) {
        for (final entry in accountReadSeq.entries) {
          final value = entry.value;
          if (entry.key is String && value is int && value > 0) {
            _accountReadSeq[entry.key as String] = value;
          }
        }
      }
      final pendingReadReceipts = data['pendingReadReceipts'];
      if (pendingReadReceipts is Map) {
        for (final entry in pendingReadReceipts.entries) {
          final value = entry.value;
          if (entry.key is String && value is int && value > 0) {
            _pendingReadReceipts[entry.key as String] = value;
          }
        }
      }
      final revisions = data['revisions'];
      if (revisions is Map) {
        for (final entry in revisions.entries) {
          final value = entry.value;
          if (entry.key is String && value is int && value > 0) {
            _revisions[entry.key as String] = value;
          }
        }
      }
      for (final entry in (data['cursors'] as Map).entries) {
        _cursors[entry.key as String] = SyncCursor(lastSeq: entry.value as int);
      }
      // `readSeq` is newer than the cursor map, so an install from before this
      // feature restores cursors without it. Only that one-time upgrade seeds
      // already-synced history as read; once the key exists, an absent
      // conversation stays at 0 so never-opened history keeps counting.
      if (!data.containsKey('readSeq')) {
        for (final entry in _cursors.entries) {
          _readSeq[entry.key] = entry.value.lastSeq;
        }
      }
      final edited = data['edited'];
      if (edited is Map) {
        for (final entry in edited.entries) {
          final value = entry.value;
          if (entry.key is String && value is List) {
            final ids = {
              for (final id in value)
                if (id is String && id.isNotEmpty) id,
            };
            if (ids.isNotEmpty) _edited[entry.key as String] = ids;
          }
        }
      }
      _dropped.addAll(failures);
    }
    _initialized = true;
  });

  void _requireInitialized() {
    if (!_initialized) throw StateError('Call initialize first');
  }

  Future<String> enqueue(
    String conversationId,
    MessageKind kind,
    Map<String, Object?> body,
  ) => _serial.run(() async {
    _requireInitialized();
    final id = outbox.enqueue(conversationId, kind, body);
    await _persist();
    return id;
  });

  /// Queues an item only after its durable checkpoint. Unlike [enqueue], a
  /// failed checkpoint does not leave an in-memory item that later retries can
  /// submit without a backing attachment or other external resource.
  Future<String> enqueueDurable(
    String conversationId,
    MessageKind kind,
    Map<String, Object?> body, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    return outbox.enqueueWithCheckpoint(
      conversationId,
      kind,
      body,
      (item) => _persist(pendingItem: item, checkActive: checkActive),
    );
  });

  /// Queues one message whose client id was allocated before a side effect
  /// (such as an attachment upload) completed. Keeping the id stable lets a
  /// restart skip an already-uploaded attachment without sending a duplicate.
  /// A failed checkpoint leaves no in-memory item; an already queued id is
  /// returned unchanged.
  Future<String> enqueueWithClientId(
    String conversationId,
    String clientMsgId,
    MessageKind kind,
    Map<String, Object?> body, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    if (outbox.items.any((item) => item.clientMsgId == clientMsgId)) {
      return clientMsgId;
    }
    final item = OutboxItem(
      conversationId: conversationId,
      clientMsgId: clientMsgId,
      kind: kind,
      body: body,
      queuedAt: _clock.now(),
    );
    await _persist(pendingItem: item, checkActive: checkActive);
    outbox.restore([item]);
    return clientMsgId;
  });

  /// Queues an explicitly sent text and consumes its matching local draft in
  /// the same checkpoint. A failed replacement leaves both unchanged.
  Future<String> enqueueTextDraft(String conversationId, String text) =>
      _serial.run(() async {
        _requireInitialized();
        final drafts = {..._drafts};
        final consumed = drafts[conversationId] == text;
        if (consumed) drafts.remove(conversationId);
        final id = await outbox.enqueueWithCheckpoint(
          conversationId,
          MessageKind.text,
          {'text': text},
          (item) => _persist(pendingItem: item, drafts: drafts),
        );
        if (consumed) _drafts.remove(conversationId);
        return id;
      });

  /// Overlapping callers share this flight; a transient stop is not implicitly
  /// retried by a queued joiner. A later explicit call may start a fresh flight.
  Future<FlushReport> flush() {
    final active = _flushFlight;
    if (active != null) return active;
    final completion = Completer<FlushReport>();
    final flight = completion.future;
    _flushFlight = flight;
    _flush().then<void>(
      (report) {
        _flushFlight = null;
        completion.complete(report);
      },
      onError: (Object error, StackTrace stack) {
        _flushFlight = null;
        completion.completeError(error, stack);
      },
    );
    return flight;
  }

  Future<FlushReport> _flush() => _serial.run(() async {
    _requireInitialized();
    // Also retries a prior failed enqueue checkpoint before any network IO.
    await _persist();
    try {
      final report = await outbox.flush(
        (item) async {
          // Persist each prior acknowledgement/drop before submitting the next.
          await _persist();
          return _submit(item);
        },
        onDropped: (item, failure) =>
            _dropped.add(DroppedMessage(item, failure)),
      );
      await _persist();
      return report;
    } catch (_) {
      // Keep an uncertain delivery queued with its original id.
      await _persist();
      rethrow;
    }
  });

  /// Publishes a draft only after its snapshot replacement succeeds.
  /// [checkActive] can cancel before the shared writer reads or replaces the
  /// snapshot. A replacement that has already started cannot be cancelled.
  Future<void> saveDraft(
    String id,
    String text, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    await _persist(drafts: {..._drafts, id: text}, checkActive: checkActive);
    _drafts[id] = text;
  });
  int lastSeqFor(String conversationId) =>
      _cursors[conversationId]?.lastSeq ?? 0;

  /// 已合并到的会话修订号（P1-03）；0 表示还没有任何修订信息。
  int revisionFor(String conversationId) => _revisions[conversationId] ?? 0;

  /// Advances the persisted read position, clamped to the cached canonical head.
  /// Only an explicit open calls this; a failed checkpoint keeps the old value.
  ///
  /// [queueReceipt] records the same advance as a pending host receipt in the
  /// same checkpoint (P2-01): the local read commits first, so an unacknowledged
  /// advance survives a failure/restart and is retried with its maximum value.
  /// Any advance while a receipt is already pending merges into that maximum;
  /// a repeated read at or below the current position never rewinds either.
  Future<void> markRead(
    String id,
    int seq, {
    void Function()? checkActive,
    bool queueReceipt = false,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final head = lastSeqFor(id);
    final requested = seq < 0 ? 0 : (seq > head ? head : seq);
    final current = readSeqFor(id);
    final next = requested > current ? requested : current;
    final pending = _pendingReadReceipts[id] ?? 0;
    var queued = pending;
    if (queueReceipt || pending > 0) {
      if (next > queued) queued = next;
    }
    final readChanged = next > current;
    final pendingChanged = queued > 0 && queued != pending;
    if (!readChanged && !pendingChanged) return;
    await _persist(
      readSeq: readChanged ? {..._readSeq, id: next} : null,
      pendingReadReceipts: pendingChanged
          ? {..._pendingReadReceipts, id: queued}
          : null,
      checkActive: checkActive,
    );
    if (readChanged) _readSeq[id] = next;
    if (pendingChanged) _pendingReadReceipts[id] = queued;
  });

  /// Clears a pending receipt only when the acknowledged sequence covers the
  /// pending maximum. An older acknowledgement leaves a newer pending value
  /// untouched so the next flush sends the maximum (P2-01).
  Future<void> confirmReadReceipt(
    String id,
    int sentSeq, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final pending = _pendingReadReceipts[id] ?? 0;
    if (pending < 1 || sentSeq < pending) return;
    final remaining = {..._pendingReadReceipts}..remove(id);
    await _persist(pendingReadReceipts: remaining, checkActive: checkActive);
    _pendingReadReceipts.remove(id);
  });

  /// Applies the host's account+conversation merged read upper bound from a
  /// sync page or `message.read` event. It only advances (stale/lower values
  /// are ignored), persists independently of the local read position, and never
  /// queues a receipt: another device's reading does not make this device's
  /// user read anything.
  Future<void> applyAccountRead(
    String id,
    int readSeq, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    if (id.isEmpty || readSeq <= accountReadSeqFor(id)) return;
    await _persist(
      accountReadSeq: {..._accountReadSeq, id: readSeq},
      checkActive: checkActive,
    );
    _accountReadSeq[id] = readSeq;
  });

  /// Checkpoints a host-confirmed visibility bound before applying its page.
  /// Only this conversation's canonical cache can be pruned; other gaps still
  /// need to be filled by [acceptMessage]. [checkActive] may throw to cancel
  /// when the operation reaches the queue head, before a write starts.
  Future<void> applySyncHistoryFloor(
    String conversationId,
    int firstVisibleSeq, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    if (firstVisibleSeq < 1) {
      throw ArgumentError.value(
        firstVisibleSeq,
        'firstVisibleSeq',
        'must be positive',
      );
    }
    final lastSeq = lastSeqFor(conversationId);
    final hiddenThrough = firstVisibleSeq - 1;
    final nextSeq = lastSeq < hiddenThrough ? hiddenThrough : lastSeq;
    final cached = _messages[conversationId];
    final retained =
        cached != null && cached.any((m) => m.seq < firstVisibleSeq)
        ? cached.where((m) => m.seq >= firstVisibleSeq).toList()
        : null;
    if (nextSeq == lastSeq && retained == null) return;

    final cursor = SyncCursor(lastSeq: nextSeq);
    await _persist(
      cursors: {..._cursors, conversationId: cursor},
      messages: retained == null
          ? null
          : {..._messages, conversationId: retained},
      checkActive: checkActive,
    );
    _cursors[conversationId] = cursor;
    if (retained != null) _messages[conversationId] = retained;
  });

  /// Applies one validated differential-sync page in a single checkpoint:
  /// every visible row is merged, the host's recorded deletions advance the
  /// cursor, and the page's scanned upper bound is committed together, so a
  /// restart can never observe the page cursor without the rows it covers. One
  /// page costs one snapshot write instead of one write per row.
  ///
  /// [nextAfterSeq] is the host's scanned upper bound for this page: hidden
  /// rows (e.g. burned flash photos) can sit between visible rows, so rows only
  /// have to ascend and stay within that bound, and the cursor commits that
  /// bound even when the page holds no visible row. Null means a legacy host
  /// page whose rows must be strictly contiguous after the current cursor.
  /// [deletedSeqs] are sequence numbers the host proved deleted (a departed
  /// account leaves real holes in a retained group): they have no row to merge
  /// but must advance the same cursor in the same checkpoint, otherwise a
  /// restart could skip the rows that follow them. Rows at or below the cursor
  /// are already applied and are never stored twice; the cursor never rewinds.
  /// Returns the rows newly stored, in ascending order.
  Future<List<MessageEventFrame>> applySyncPage(
    String conversationId,
    Iterable<MessageEventFrame> rows, {
    required int? nextAfterSeq,
    Iterable<int> deletedSeqs = const <int>[],
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final start = lastSeqFor(conversationId);
    final existing = _messages[conversationId] ?? const <MessageEventFrame>[];
    final bySeq = {for (final row in existing) row.seq: row};
    final merged = <MessageEventFrame>[];
    final cursor = SyncCursor(lastSeq: start);
    final deleted = deletedSeqs.toList()..sort();
    var previous = start;
    var deletedIndex = 0;
    int? lastRowSeq;
    void advance(int seq) {
      if (seq < 1) {
        throw const FormatException('sync page sequence must be positive');
      }
      if (seq <= start) {
        // Already applied: a repeated page or a live row that raced the sync.
        return;
      }
      if (seq <= previous) {
        throw const FormatException('sync page sequences must ascend');
      }
      final outcome = cursor.accept(seq, scannedThroughSeq: nextAfterSeq);
      if (outcome != MergeOutcome.applied) {
        throw const FormatException('sync page sequence mismatch');
      }
      previous = seq;
    }

    for (final row in rows) {
      if (row.conversationId != conversationId) {
        throw const FormatException(
          'sync page belongs to another conversation',
        );
      }
      while (deletedIndex < deleted.length && deleted[deletedIndex] < row.seq) {
        advance(deleted[deletedIndex++]);
      }
      if (row.seq <= start) continue;
      advance(row.seq);
      lastRowSeq = row.seq;
      final cached = bySeq[row.seq];
      if (cached != null) {
        if (!_sameIdentity(cached, row)) {
          throw const FormatException('conflicting sequence identity');
        }
        continue;
      }
      bySeq[row.seq] = row;
      merged.add(row);
    }
    while (deletedIndex < deleted.length) {
      advance(deleted[deletedIndex++]);
    }
    if (nextAfterSeq != null &&
        lastRowSeq != null &&
        nextAfterSeq < lastRowSeq) {
      throw const FormatException('sync page row beyond the scanned bound');
    }
    var pageCursor = nextAfterSeq ?? previous;
    if (pageCursor < start) pageCursor = start;
    if (merged.isEmpty && pageCursor == start) {
      return const <MessageEventFrame>[];
    }
    List<MessageEventFrame>? nextRows;
    if (merged.isNotEmpty) {
      nextRows = <MessageEventFrame>[...existing, ...merged]
        ..sort((a, b) => a.seq.compareTo(b.seq));
    }
    checkActive?.call();
    final nextCursor = SyncCursor(lastSeq: pageCursor);
    await _persist(
      cursors: {..._cursors, conversationId: nextCursor},
      messages: nextRows == null
          ? null
          : {..._messages, conversationId: nextRows},
      checkActive: checkActive,
    );
    _cursors[conversationId] = nextCursor;
    if (nextRows != null) _messages[conversationId] = nextRows;
    return List<MessageEventFrame>.unmodifiable(merged);
  });

  /// True while this snapshot predates page-atomic sync and has not yet been
  /// checked for rows an older build skipped below its committed cursor.
  bool get pendingGapRepair => _initialized && !_gapRepairDone;

  /// Sequence ranges below the committed cursor that this cache holds no row
  /// for, in ascending order. The range before the first cached row is left
  /// out: it belongs to the host's visibility floor, not to a skipped page.
  /// Each range fits one host page, and at most [maxRanges] ranges are
  /// returned; a caller that receives that many must not treat the
  /// conversation as fully checked yet.
  List<({int firstSeq, int lastSeq})> uncachedSeqRanges(
    String conversationId, {
    int maxRanges = 64,
  }) {
    final cursor = lastSeqFor(conversationId);
    final rows = [...?_messages[conversationId]]
      ..sort((a, b) => a.seq.compareTo(b.seq));
    final ranges = <({int firstSeq, int lastSeq})>[];
    void addRange(int first, int last) {
      var start = first;
      while (start <= last && ranges.length < maxRanges) {
        final end = start + 999 < last ? start + 999 : last;
        ranges.add((firstSeq: start, lastSeq: end));
        start = end + 1;
      }
    }

    for (var i = 1; i < rows.length && ranges.length < maxRanges; i++) {
      addRange(rows[i - 1].seq + 1, rows[i].seq - 1);
    }
    if (rows.isNotEmpty && ranges.length < maxRanges) {
      addRange(rows.last.seq + 1, cursor);
    }
    return ranges;
  }

  /// Merges visible rows an older build skipped below the committed cursor.
  ///
  /// Only rows the host returns for this account are accepted, so the backfill
  /// stays inside the caller's authorized visible history. Rows above the
  /// cursor belong to the ordinary sync and are ignored, and a cached seq is
  /// never replaced here: a newer revision is applied by
  /// [applyMessageRevisions], not by a backfill. One checkpoint covers the
  /// whole batch and a failed checkpoint leaves the cache untouched. Returns
  /// the number of rows newly stored.
  Future<int> mergeBackfilledRows(
    String conversationId,
    Iterable<MessageEventFrame> rows, {
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final cursor = lastSeqFor(conversationId);
    final existing = _messages[conversationId] ?? const <MessageEventFrame>[];
    final bySeq = {for (final row in existing) row.seq: row};
    final merged = <MessageEventFrame>[];
    for (final row in rows) {
      if (row.conversationId != conversationId || row.seq < 1) {
        throw const FormatException(
          'backfill row does not match the conversation',
        );
      }
      if (row.seq > cursor || bySeq.containsKey(row.seq)) continue;
      bySeq[row.seq] = row;
      merged.add(row);
    }
    if (merged.isEmpty) return 0;
    final nextRows = <MessageEventFrame>[...existing, ...merged]
      ..sort((a, b) => a.seq.compareTo(b.seq));
    checkActive?.call();
    await _persist(
      messages: {..._messages, conversationId: nextRows},
      checkActive: checkActive,
    );
    _messages[conversationId] = nextRows;
    return merged.length;
  });

  /// Marks the one-time backfill of pre-fix snapshots as finished. A failed
  /// checkpoint leaves the repair pending, so the next refresh tries again.
  Future<void> markGapRepairDone() => _serial.run(() async {
    _requireInitialized();
    if (_gapRepairDone) return;
    _gapRepairDone = true;
    try {
      await _persist();
    } catch (_) {
      _gapRepairDone = false;
      rethrow;
    }
  });

  /// Merges one live or acknowledged row. A seq above the next expected one is
  /// left untouched and reported as a gap so the caller requests the missing
  /// history first; page-level scanned bounds belong to [applySyncPage], since
  /// committing a page's tail before its later rows are stored would skip them.
  Future<MergeOutcome> acceptMessage(
    MessageEventFrame message, {
    void Function()? checkActive,
  }) async {
    SyncRequestFrame? request;
    final outcome = await _serial.run(() async {
      _requireInitialized();
      checkActive?.call();
      final conversationId = message.conversationId;
      final cursor = SyncCursor(lastSeq: lastSeqFor(conversationId));
      final outcome = cursor.accept(message.seq);
      if (outcome == MergeOutcome.gap) {
        request = SyncRequestFrame(
          id: 'sync-${++_requestId}',
          at: _clock.now(),
          conversationId: message.conversationId,
          afterSeq: cursor.lastSeq,
        );
      } else if (outcome == MergeOutcome.applied) {
        await _persist(
          cursors: {..._cursors, conversationId: cursor},
          pendingMessage: message,
          checkActive: checkActive,
        );
        _cursors[conversationId] = cursor;
        (_messages[conversationId] ??= []).add(message);
      }
      return outcome;
    });
    // Network adapters may apply a sync page by re-entering acceptMessage.
    // Release the state queue before awaiting that adapter.
    final pending = request;
    if (pending != null) {
      checkActive?.call();
      await requestSync(pending);
    }
    return outcome;
  }

  /// 按宿主的删除记录越过没有消息行的序号（P1-01）。
  ///
  /// 账号离开保留群后消息被真实删除，`seq` 不再分配；这类空洞没有消息行可
  /// 合并，只能按宿主的删除记录前进。默认只接受从当前游标起严格连续的序号，
  /// 不是紧邻的下一条就是协议错误（绝不静默跳跃）；[allowGaps] 用于同一页还
  /// 带过滤器扫描游标（闪照隐藏行）的场景：删除序号可能与隐藏序号交错，此时
  /// 允许跨过那些既非删除也非可见的序号。游标推进与普通页一样走单次原子检查
  /// 点（委托 [applySyncPage]，本方法不再单独落盘）。已经越过的重复下发被忽略。
  /// 返回是否前进；没有前进时不写快照。
  Future<bool> skipDeletedSeqs(
    String conversationId,
    Iterable<int> seqs, {
    bool allowGaps = false,
    void Function()? checkActive,
  }) async {
    final ordered = seqs.toList()..sort();
    final before = lastSeqFor(conversationId);
    await applySyncPage(
      conversationId,
      const <MessageEventFrame>[],
      nextAfterSeq: allowGaps && ordered.isNotEmpty ? ordered.last : null,
      deletedSeqs: ordered,
      checkActive: checkActive,
    );
    return lastSeqFor(conversationId) > before;
  }

  /// Applies an explicit edit or recall receipt for messages the cache already
  /// holds under the same seq.
  ///
  /// Edits and recalls keep the message seq, so an incremental sync does not
  /// replay them; this method replaces the cached row only after the host
  /// confirmed the mutation and echoed the same canonical identity. A recalled
  /// row is terminal and is always stored as the bare tombstone: an older page
  /// or a leftover plaintext body can never resurrect the removed text. Rows
  /// for an unknown seq are ignored, never invented into the cache, and the
  /// cursor/ACK state is never touched. [markEdited] records the locally
  /// confirmed edit marker in the same atomic checkpoint. [revision] advances the
  /// per-conversation revision cursor in that same checkpoint, so a later sync
  /// resumes after exactly the rows merged here. Rows carrying a strictly older
  /// revision than the cached row are stale (out-of-order) and are ignored.
  /// Returns the number of replaced rows; a failed checkpoint leaves body,
  /// marker, revision and cursor unchanged.
  Future<int> applyMessageRevisions(
    String conversationId,
    Iterable<MessageEventFrame> rows, {
    String? markEdited,
    int? revision,
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final next = <MessageEventFrame>[...?_messages[conversationId]];
    final bySeq = {for (var i = 0; i < next.length; i++) next[i].seq: i};
    var changed = 0;
    for (final row in rows) {
      if (row.conversationId != conversationId || row.seq < 1) {
        throw const FormatException(
          'revision row does not match the cached conversation',
        );
      }
      final index = bySeq[row.seq];
      if (index == null) continue;
      final current = next[index];
      if (current.messageId != row.messageId ||
          current.senderId != row.senderId ||
          current.kind != row.kind ||
          current.sentAt != row.sentAt) {
        throw const FormatException('conflicting sequence identity');
      }
      // 乱序到达的旧修订不能覆盖（也不能借尸还魂）较新的已合并状态。
      if (row.revision > 0 && row.revision < current.revision) continue;
      if (current.body['recalled'] == true) continue;
      final replacement = row.body['recalled'] == true ? _tombstone(row) : row;
      if (_sameBody(replacement.body, current.body)) {
        if (row.revision > current.revision) {
          // 正文相同但修订号前进：只更新元数据，绝不重复计为一次正文变更。
          next[index] = _withRevision(current, row.revision);
          changed++;
        }
        continue;
      }
      next[index] = replacement;
      changed++;
    }
    final marks = {...?_edited[conversationId]};
    var marksChanged = false;
    if (markEdited != null &&
        next.any(
          (row) => row.messageId == markEdited && row.body['recalled'] != true,
        )) {
      marksChanged = marks.add(markEdited);
    }
    for (final row in next) {
      if (row.body['recalled'] == true && marks.remove(row.messageId)) {
        marksChanged = true;
      }
    }
    final edited = !marksChanged ? null : {..._edited};
    if (edited != null) {
      if (marks.isEmpty) {
        edited.remove(conversationId);
      } else {
        edited[conversationId] = marks;
      }
    }
    final currentRevision = revisionFor(conversationId);
    final nextRevision = revision != null && revision > currentRevision
        ? revision
        : null;
    if (changed == 0 && edited == null && nextRevision == null) return 0;
    checkActive?.call();
    await _persist(
      messages: {..._messages, conversationId: next},
      edited: edited,
      revisions: nextRevision == null
          ? null
          : {..._revisions, conversationId: nextRevision},
      checkActive: checkActive,
    );
    _messages[conversationId] = next;
    if (edited != null) {
      _edited
        ..clear()
        ..addAll(edited);
    }
    if (nextRevision != null) _revisions[conversationId] = nextRevision;
    return changed;
  });

  /// A locally confirmed edit marker for one message. It is device-local: the
  /// wire body is left exactly as the host stored it.
  bool isMessageEdited(String conversationId, String messageId) =>
      _edited[conversationId]?.contains(messageId) ?? false;

  static MessageEventFrame _tombstone(MessageEventFrame row) =>
      MessageEventFrame(
        id: row.id,
        at: row.at,
        conversationId: row.conversationId,
        seq: row.seq,
        messageId: row.messageId,
        senderId: row.senderId,
        kind: row.kind,
        body: const {'recalled': true},
        sentAt: row.sentAt,
        revision: row.revision,
      );

  static MessageEventFrame _withRevision(MessageEventFrame row, int revision) =>
      MessageEventFrame(
        id: row.id,
        at: row.at,
        conversationId: row.conversationId,
        seq: row.seq,
        messageId: row.messageId,
        senderId: row.senderId,
        kind: row.kind,
        body: row.body,
        sentAt: row.sentAt,
        revision: revision,
      );

  static bool _sameIdentity(MessageEventFrame left, MessageEventFrame right) =>
      left.messageId == right.messageId &&
      left.senderId == right.senderId &&
      left.kind == right.kind &&
      left.sentAt == right.sentAt;

  static bool _sameBody(
    Map<String, Object?> left,
    Map<String, Object?> right,
  ) => jsonEncode(left) == jsonEncode(right);

  Future<void> _persist({
    OutboxItem? pendingItem,
    Map<String, String>? drafts,
    Map<String, SyncCursor>? cursors,
    Map<String, int>? readSeq,
    Map<String, int>? accountReadSeq,
    Map<String, int>? pendingReadReceipts,
    Map<String, int>? revisions,
    Map<String, List<MessageEventFrame>>? messages,
    Map<String, Set<String>>? edited,
    MessageEventFrame? pendingMessage,
    void Function()? checkActive,
  }) => writeClientSection(persistence, 'shell', {
    'outbox': [
      for (final item in outbox.items) _encodeItem(item),
      if (pendingItem != null) _encodeItem(pendingItem),
    ],
    'dropped': [
      for (final d in _dropped)
        {
          'item': _encodeItem(d.item),
          'code': d.failure.code.name,
          'message': d.failure.message,
        },
    ],
    'drafts': drafts ?? {..._drafts},
    'cursors': {
      for (final e in (cursors ?? _cursors).entries) e.key: e.value.lastSeq,
    },
    if (_gapRepairDone) 'syncGapRepair': 1,
    'readSeq': {...(readSeq ?? _readSeq)},
    if ((accountReadSeq ?? _accountReadSeq).isNotEmpty)
      'accountReadSeq': {...(accountReadSeq ?? _accountReadSeq)},
    if ((pendingReadReceipts ?? _pendingReadReceipts).isNotEmpty)
      'pendingReadReceipts': {...(pendingReadReceipts ?? _pendingReadReceipts)},
    if ((revisions ?? _revisions).isNotEmpty)
      'revisions': {...(revisions ?? _revisions)},
    if ((edited ?? _edited).isNotEmpty)
      'edited': {
        for (final entry in (edited ?? _edited).entries)
          entry.key: (entry.value.toList()..sort()),
      },
    'messages': [
      for (final list in (messages ?? _messages).values)
        for (final m in list) m.toEnvelope(),
      if (pendingMessage != null) pendingMessage.toEnvelope(),
    ],
  }, checkActive: checkActive);
  static Map<String, Object?> _encodeItem(OutboxItem item) => {
    'conversationId': item.conversationId,
    'clientMsgId': item.clientMsgId,
    'kind': item.kind.name,
    'body': item.body,
    'queuedAt': item.queuedAt.toUtc().toIso8601String(),
    'attempts': item.attempts,
  };
  static OutboxItem _decodeItem(Map<Object?, Object?> raw) => OutboxItem(
    conversationId: raw['conversationId'] as String,
    clientMsgId: raw['clientMsgId'] as String,
    kind: MessageKind.values.byName(raw['kind'] as String),
    body: Map<String, Object?>.from(raw['body'] as Map),
    queuedAt: DateTime.parse(raw['queuedAt'] as String),
    attempts: raw['attempts'] as int,
  );
}
