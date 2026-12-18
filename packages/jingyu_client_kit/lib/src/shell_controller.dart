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

  /// M2「撤回早于原文」：已收到修订、但对应消息行尚未落库的 pending 修订。
  ///
  /// 键为会话与 seq，值为该 seq 当前最强的修订行（revision>=1）。它永远不进入
  /// `_messages`、不推进 seq 游标；原文经同步页、实时事件或旧库补拉到达时，在
  /// 同一次快照检查点内合并并清除，因此重启也不会观察到"修订游标已越过、原文
  /// 却仍是旧正文"的状态。撤回是终态；较旧的修订绝不覆盖较新的状态。
  ///
  /// 每会话最多保留 [maxPendingRevisionsPerConversation] 条，但淘汰规则是
  /// 无损的：先清理已落到原文/低于历史下界的项，再按 seq 从低到高淘汰
  /// **非撤回** 项；尚未等到原文的撤回修订绝不因上限被丢弃（此时条数可以超过
  /// 上限，防止静默丢掉撤回）。
  static const int maxPendingRevisionsPerConversation = 256;
  final Map<String, Map<int, MessageEventFrame>> _pendingRevisions = {};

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
      final pendingRevisions = data['pendingRevisions'];
      if (pendingRevisions is List) {
        for (final raw in pendingRevisions) {
          if (raw is! Map) {
            throw const FormatException('pending revision snapshot invalid');
          }
          final decoded = decodeFrameMap(Map<String, Object?>.from(raw));
          final frame = decoded.valueOrNull;
          if (decoded.isErr ||
              frame is! MessageEventFrame ||
              frame.seq < 1 ||
              frame.revision < 1) {
            throw const FormatException('pending revision snapshot invalid');
          }
          _mergePendingRevision(frame);
        }
        _pruneAllPendingRevisions();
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

  /// 已收到修订、但原文尚未落库的 pending 修订条数（M2「撤回早于原文」）。
  int pendingRevisionCountFor(String conversationId) =>
      _pendingRevisions[conversationId]?.length ?? 0;

  /// 某个 seq 的 pending 修订；没有则为 null。仅供同步/测试诊断使用。
  MessageEventFrame? pendingRevisionFor(String conversationId, int seq) =>
      _pendingRevisions[conversationId]?[seq];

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
    // A revision below the visibility floor can never become visible to this
    // account; its pending entry is pruned in the same checkpoint (M2).
    final pending = {...?_pendingRevisions[conversationId]};
    final pendingChanged = _prunePending(pending, floor: firstVisibleSeq);
    if (nextSeq == lastSeq && retained == null && !pendingChanged) return;

    final cursor = SyncCursor(lastSeq: nextSeq);
    await _persist(
      cursors: nextSeq == lastSeq
          ? null
          : {..._cursors, conversationId: cursor},
      messages: retained == null
          ? null
          : {..._messages, conversationId: retained},
      pendingRevisions: pendingChanged
          ? _pendingRevisionsWith(conversationId, pending)
          : null,
      checkActive: checkActive,
    );
    if (nextSeq != lastSeq) _cursors[conversationId] = cursor;
    if (retained != null) _messages[conversationId] = retained;
    if (pendingChanged) _setPendingRevisions(conversationId, pending);
  });

  /// Applies one validated differential-sync page in a single checkpoint
  /// (M2 双游标原子入快照): every visible row is merged, the host's recorded
  /// deletions and scanned upper bound advance the seq cursor, and the page's
  /// revisions are applied — including [revisions] whose row is not cached yet,
  /// which are persisted as pending revisions — while the revision cursor is
  /// committed **in the same snapshot write**. An interruption or restart can
  /// therefore never observe one cursor without the state it covers. The
  /// optional history floor and account merged read bound join that checkpoint
  /// too; one page costs one snapshot write instead of one write per row.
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
  ///
  /// [revisions] are the page's edit/recall rows (P1-03); [revision] is the
  /// revision cursor to commit, normally the highest revision in that list.
  /// [firstVisibleSeq] is the host-confirmed visibility floor (older hosts omit
  /// it), and [accountReadSeq] the optional account merged read upper bound
  /// (P2-01): it only raises the unread ceiling and never queues a receipt.
  /// Returns the rows newly stored **after** pending/page revisions were
  /// applied, in ascending order, so callers notify from the effective body.
  Future<List<MessageEventFrame>> applySyncPage(
    String conversationId,
    Iterable<MessageEventFrame> rows, {
    required int? nextAfterSeq,
    Iterable<int> deletedSeqs = const <int>[],
    Iterable<MessageEventFrame> revisions = const <MessageEventFrame>[],
    int? revision,
    int? firstVisibleSeq,
    int? accountReadSeq,
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final floor = firstVisibleSeq;
    if (floor != null && floor < 1) {
      throw ArgumentError.value(
        firstVisibleSeq,
        'firstVisibleSeq',
        'must be positive',
      );
    }
    if (accountReadSeq != null && accountReadSeq < 0) {
      throw ArgumentError.value(
        accountReadSeq,
        'accountReadSeq',
        'must not be negative',
      );
    }
    final originalStart = lastSeqFor(conversationId);
    var start = originalStart;
    final existingAll =
        _messages[conversationId] ?? const <MessageEventFrame>[];
    var existing = existingAll;
    var rowsChanged = false;
    // The host's visibility floor prunes this conversation's cache and advances
    // the cursor in the same checkpoint as the page it authorizes.
    if (floor != null && floor > 1) {
      final hiddenThrough = floor - 1;
      if (hiddenThrough > start) start = hiddenThrough;
      if (existingAll.any((m) => m.seq < floor)) {
        existing = existingAll.where((m) => m.seq >= floor).toList();
        rowsChanged = true;
      }
    }
    final bySeq = {for (final row in existing) row.seq: row};
    final newlyStored = <int>[];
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
      newlyStored.add(row.seq);
      rowsChanged = true;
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

    // Pending revisions merge into every row that is now cached (including the
    // rows this page just stored); the pending entry is consumed in the same
    // checkpoint, so a restart cannot resurrect an older body.
    final pending = {...?_pendingRevisions[conversationId]};
    var pendingChanged = _prunePending(pending, floor: floor);
    for (final seq in pending.keys.toList()) {
      final current = bySeq[seq];
      if (current == null) continue;
      final replacement = _applyPendingToRow(current, pending[seq]!);
      pending.remove(seq);
      pendingChanged = true;
      if (replacement.revision != current.revision ||
          !_sameBody(replacement.body, current.body)) {
        bySeq[seq] = replacement;
        rowsChanged = true;
      }
    }
    // The page's revisions: rows already cached are replaced in place; a
    // revision whose row has not arrived is persisted as pending instead of
    // being dropped while the revision cursor advances past it.
    for (final row in revisions) {
      if (row.conversationId != conversationId || row.seq < 1) {
        throw const FormatException(
          'revision row does not match the cached conversation',
        );
      }
      final current = bySeq[row.seq];
      if (current == null) {
        if (row.revision >= 1 && (floor == null || row.seq >= floor)) {
          pendingChanged = _mergePendingInto(pending, row) || pendingChanged;
        }
        continue;
      }
      final applied = _applyRevisionToCached(current, row);
      if (applied != null) {
        bySeq[row.seq] = applied;
        rowsChanged = true;
      }
    }
    pendingChanged = _prunePending(pending, floor: floor) || pendingChanged;
    final marks = {...?_edited[conversationId]};
    final marksChanged = _removeRecalledMarks(marks, bySeq.values);
    final currentRevision = revisionFor(conversationId);
    final nextRevision = revision != null && revision > currentRevision
        ? revision
        : null;
    final nextAccountRead =
        accountReadSeq != null &&
            accountReadSeq > accountReadSeqFor(conversationId)
        ? accountReadSeq
        : null;
    final cursorChanged = pageCursor != originalStart;
    if (!rowsChanged &&
        !pendingChanged &&
        !marksChanged &&
        nextRevision == null &&
        nextAccountRead == null &&
        !cursorChanged) {
      return const <MessageEventFrame>[];
    }
    final nextRows = rowsChanged
        ? (<MessageEventFrame>[...bySeq.values]
            ..sort((a, b) => a.seq.compareTo(b.seq)))
        : null;
    checkActive?.call();
    final nextCursor = SyncCursor(lastSeq: pageCursor);
    await _persist(
      cursors: cursorChanged ? {..._cursors, conversationId: nextCursor} : null,
      messages: nextRows == null
          ? null
          : {..._messages, conversationId: nextRows},
      revisions: nextRevision == null
          ? null
          : {..._revisions, conversationId: nextRevision},
      pendingRevisions: pendingChanged
          ? _pendingRevisionsWith(conversationId, pending)
          : null,
      edited: marksChanged ? _editedWith(conversationId, marks) : null,
      accountReadSeq: nextAccountRead == null
          ? null
          : {..._accountReadSeq, conversationId: nextAccountRead},
      checkActive: checkActive,
    );
    if (cursorChanged) _cursors[conversationId] = nextCursor;
    if (nextRows != null) _messages[conversationId] = nextRows;
    if (nextRevision != null) _revisions[conversationId] = nextRevision;
    if (pendingChanged) _setPendingRevisions(conversationId, pending);
    if (marksChanged) _setEditedMarks(conversationId, marks);
    if (nextAccountRead != null) {
      _accountReadSeq[conversationId] = nextAccountRead;
    }
    return List<MessageEventFrame>.unmodifiable([
      for (final seq in newlyStored) bySeq[seq]!,
    ]);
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
  /// [applyMessageRevisions], not by a backfill. A pending revision whose row
  /// is backfilled is applied and cleared in the same checkpoint (M2「撤回早于
  /// 原文」), so an old-snapshot backfill cannot resurrect a recalled body.
  /// One checkpoint covers the whole batch and a failed checkpoint leaves the
  /// cache untouched. Returns the number of rows newly stored.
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
    final pending = {...?_pendingRevisions[conversationId]};
    var pendingChanged = false;
    final merged = <MessageEventFrame>[];
    for (final row in rows) {
      if (row.conversationId != conversationId || row.seq < 1) {
        throw const FormatException(
          'backfill row does not match the conversation',
        );
      }
      if (row.seq > cursor || bySeq.containsKey(row.seq)) continue;
      var stored = row;
      final pendingRow = pending.remove(row.seq);
      if (pendingRow != null) {
        stored = _applyPendingToRow(stored, pendingRow);
        pendingChanged = true;
      }
      bySeq[row.seq] = stored;
      merged.add(stored);
    }
    if (merged.isEmpty) return 0;
    final marks = {...?_edited[conversationId]};
    final marksChanged = _removeRecalledMarks(marks, bySeq.values);
    final nextRows = <MessageEventFrame>[...bySeq.values]
      ..sort((a, b) => a.seq.compareTo(b.seq));
    checkActive?.call();
    await _persist(
      messages: {..._messages, conversationId: nextRows},
      pendingRevisions: pendingChanged
          ? _pendingRevisionsWith(conversationId, pending)
          : null,
      edited: marksChanged ? _editedWith(conversationId, marks) : null,
      checkActive: checkActive,
    );
    _messages[conversationId] = nextRows;
    if (pendingChanged) _setPendingRevisions(conversationId, pending);
    if (marksChanged) _setEditedMarks(conversationId, marks);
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
  ///
  /// M2「撤回早于原文」: if a revision for this seq arrived before the row, it
  /// is applied and cleared in the same checkpoint as the row and the cursor,
  /// so a stale live append can never resurrect a recalled or superseded body.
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
        var stored = message;
        final pending = {...?_pendingRevisions[conversationId]};
        var pendingChanged = false;
        final pendingRow = pending.remove(message.seq);
        if (pendingRow != null) {
          stored = _applyPendingToRow(stored, pendingRow);
          pendingChanged = true;
        }
        final marks = {...?_edited[conversationId]};
        final marksChanged = _removeRecalledMarks(marks, [stored]);
        await _persist(
          cursors: {..._cursors, conversationId: cursor},
          pendingMessage: stored,
          pendingRevisions: pendingChanged
              ? _pendingRevisionsWith(conversationId, pending)
              : null,
          edited: marksChanged ? _editedWith(conversationId, marks) : null,
          checkActive: checkActive,
        );
        _cursors[conversationId] = cursor;
        (_messages[conversationId] ??= []).add(stored);
        if (pendingChanged) _setPendingRevisions(conversationId, pending);
        if (marksChanged) _setEditedMarks(conversationId, marks);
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

  /// Applies explicit edit or recall rows for one conversation (P1-03/M2).
  ///
  /// Edits and recalls keep the message seq, so an incremental sync does not
  /// replay them; a cached row is replaced only after the host confirmed the
  /// mutation and echoed the same canonical identity. A recalled row is
  /// terminal and is always stored as the bare tombstone: an older page or a
  /// leftover plaintext body can never resurrect the removed text. Rows
  /// carrying a strictly older revision than the cached row are stale
  /// (out-of-order) and are ignored.
  ///
  /// M2「撤回早于原文」: a revision whose seq is **not cached yet** is no longer
  /// dropped. It is persisted as a bounded pending revision (see
  /// [maxPendingRevisionsPerConversation]) in the same checkpoint as the
  /// revision cursor, and is applied atomically when its row arrives through
  /// [applySyncPage], [acceptMessage] or [mergeBackfilledRows]. Pending entries
  /// never invent cache rows or move the seq cursor; a revision 0 row for an
  /// unknown seq carries no revision information and is still ignored.
  /// [markEdited] records the locally confirmed edit marker in the same atomic
  /// checkpoint, and [revision] advances the per-conversation revision cursor
  /// there too, so a later sync resumes after exactly the rows merged here.
  /// Returns the number of replaced rows; a failed checkpoint leaves body,
  /// marker, pending revisions, revision and cursor unchanged.
  Future<int> applyMessageRevisions(
    String conversationId,
    Iterable<MessageEventFrame> rows, {
    String? markEdited,
    int? revision,
    void Function()? checkActive,
  }) => _serial.run(() async {
    _requireInitialized();
    checkActive?.call();
    final existing = _messages[conversationId] ?? const <MessageEventFrame>[];
    final bySeq = {for (final row in existing) row.seq: row};
    var changed = 0;
    var rowsChanged = false;
    final pending = {...?_pendingRevisions[conversationId]};
    var pendingChanged = false;
    // A pending revision whose row is already cached is merged first, so an
    // older incoming revision is compared against the resolved state.
    for (final seq in pending.keys.toList()) {
      final current = bySeq[seq];
      if (current == null) continue;
      final replacement = _applyPendingToRow(current, pending[seq]!);
      pending.remove(seq);
      pendingChanged = true;
      if (replacement.revision != current.revision ||
          !_sameBody(replacement.body, current.body)) {
        bySeq[seq] = replacement;
        rowsChanged = true;
        changed++;
      }
    }
    for (final row in rows) {
      if (row.conversationId != conversationId || row.seq < 1) {
        throw const FormatException(
          'revision row does not match the cached conversation',
        );
      }
      final current = bySeq[row.seq];
      if (current == null) {
        if (row.revision >= 1) {
          pendingChanged = _mergePendingInto(pending, row) || pendingChanged;
        }
        continue;
      }
      final applied = _applyRevisionToCached(current, row);
      if (applied != null) {
        bySeq[row.seq] = applied;
        rowsChanged = true;
        changed++;
      }
    }
    pendingChanged = _prunePending(pending) || pendingChanged;
    final marks = {...?_edited[conversationId]};
    var marksChanged = false;
    if (markEdited != null &&
        bySeq.values.any(
          (row) => row.messageId == markEdited && row.body['recalled'] != true,
        )) {
      marksChanged = marks.add(markEdited);
    }
    marksChanged = _removeRecalledMarks(marks, bySeq.values) || marksChanged;
    final currentRevision = revisionFor(conversationId);
    final nextRevision = revision != null && revision > currentRevision
        ? revision
        : null;
    if (changed == 0 &&
        !pendingChanged &&
        !marksChanged &&
        nextRevision == null) {
      return 0;
    }
    checkActive?.call();
    await _persist(
      messages: rowsChanged
          ? {
              ..._messages,
              conversationId: <MessageEventFrame>[...bySeq.values]
                ..sort((a, b) => a.seq.compareTo(b.seq)),
            }
          : null,
      edited: marksChanged ? _editedWith(conversationId, marks) : null,
      revisions: nextRevision == null
          ? null
          : {..._revisions, conversationId: nextRevision},
      pendingRevisions: pendingChanged
          ? _pendingRevisionsWith(conversationId, pending)
          : null,
      checkActive: checkActive,
    );
    if (rowsChanged) {
      _messages[conversationId] = <MessageEventFrame>[...bySeq.values]
        ..sort((a, b) => a.seq.compareTo(b.seq));
    }
    if (marksChanged) _setEditedMarks(conversationId, marks);
    if (nextRevision != null) _revisions[conversationId] = nextRevision;
    if (pendingChanged) _setPendingRevisions(conversationId, pending);
    return changed;
  });

  /// A locally confirmed edit marker for one message. It is device-local: the
  /// wire body is left exactly as the host stored it.
  bool isMessageEdited(String conversationId, String messageId) =>
      _edited[conversationId]?.contains(messageId) ?? false;

  /// Merges one revision into a pending working map, keeping the strongest
  /// revision per seq. Returns whether the map changed. The identity check is
  /// the same one used for cached rows; a recall is terminal and is never
  /// replaced by an edit, while an older revision never wins.
  static bool _mergePendingInto(
    Map<int, MessageEventFrame> pending,
    MessageEventFrame row,
  ) {
    final existing = pending[row.seq];
    if (existing == null) {
      pending[row.seq] = row;
      return true;
    }
    if (!_sameIdentity(existing, row)) {
      throw const FormatException('conflicting sequence identity');
    }
    if (existing.body['recalled'] == true) return false;
    if (row.revision < existing.revision) return false;
    if (row.revision == existing.revision) {
      if (row.body['recalled'] == true) {
        pending[row.seq] = row;
        return true;
      }
      return false;
    }
    pending[row.seq] = row;
    return true;
  }

  /// Resolves a pending revision against the message row that just arrived.
  /// The pending revision wins unless the arriving row is strictly newer; a
  /// recall on either side is terminal, and the pending entry is consumed.
  static MessageEventFrame _applyPendingToRow(
    MessageEventFrame row,
    MessageEventFrame pending,
  ) {
    if (!_sameIdentity(row, pending)) {
      throw const FormatException('conflicting sequence identity');
    }
    final highest = row.revision >= pending.revision
        ? row.revision
        : pending.revision;
    if (row.body['recalled'] == true || pending.body['recalled'] == true) {
      return _tombstone(row, revision: highest);
    }
    if (row.revision > pending.revision) return row;
    return _withBodyAndRevision(row, pending.body, highest);
  }

  /// Applies one revision to a cached row, or returns null when it is stale or
  /// already represented. A recall is terminal and always stored as the bare
  /// tombstone; a same-body newer revision only advances the revision metadata.
  static MessageEventFrame? _applyRevisionToCached(
    MessageEventFrame current,
    MessageEventFrame row,
  ) {
    if (!_sameIdentity(current, row)) {
      throw const FormatException('conflicting sequence identity');
    }
    // 乱序到达的旧修订不能覆盖（也不能借尸还魂）较新的已合并状态。
    if (row.revision > 0 && row.revision < current.revision) return null;
    if (current.body['recalled'] == true) return null;
    final replacement = row.body['recalled'] == true ? _tombstone(row) : row;
    if (_sameBody(replacement.body, current.body)) {
      if (row.revision > current.revision) {
        // 正文相同但修订号前进：只更新元数据，绝不重复计为一次正文变更。
        return _withRevision(current, row.revision);
      }
      return null;
    }
    return replacement;
  }

  /// Loss-proof pruning of a pending working copy. Entries below the history
  /// floor are dropped (their rows can never become visible to this account);
  /// entries whose row arrived are removed by the merge itself, before this
  /// runs. If the cap is still exceeded, the lowest-seq *non-recall* entries
  /// are evicted — never a recall whose row has not arrived yet.
  static bool _prunePending(Map<int, MessageEventFrame> pending, {int? floor}) {
    var changed = false;
    if (floor != null) {
      final before = pending.length;
      pending.removeWhere((seq, _) => seq < floor);
      changed = pending.length != before;
    }
    if (pending.length > maxPendingRevisionsPerConversation) {
      final evictable =
          pending.entries
              .where((entry) => entry.value.body['recalled'] != true)
              .toList()
            ..sort((a, b) => a.key.compareTo(b.key));
      var overflow = pending.length - maxPendingRevisionsPerConversation;
      for (final entry in evictable) {
        if (overflow <= 0) break;
        pending.remove(entry.key);
        overflow--;
        changed = true;
      }
    }
    return changed;
  }

  void _mergePendingRevision(MessageEventFrame row) {
    final pending = _pendingRevisions[row.conversationId] ??= {};
    _mergePendingInto(pending, row);
    _prunePending(pending);
    if (pending.isEmpty) _pendingRevisions.remove(row.conversationId);
  }

  void _pruneAllPendingRevisions() {
    for (final conversationId in _pendingRevisions.keys.toList()) {
      final pending = _pendingRevisions[conversationId]!;
      _prunePending(pending);
      if (pending.isEmpty) _pendingRevisions.remove(conversationId);
    }
  }

  Map<String, Map<int, MessageEventFrame>> _pendingRevisionsWith(
    String conversationId,
    Map<int, MessageEventFrame> pending,
  ) {
    final next = {..._pendingRevisions};
    if (pending.isEmpty) {
      next.remove(conversationId);
    } else {
      next[conversationId] = pending;
    }
    return next;
  }

  void _setPendingRevisions(
    String conversationId,
    Map<int, MessageEventFrame> pending,
  ) {
    if (pending.isEmpty) {
      _pendingRevisions.remove(conversationId);
    } else {
      _pendingRevisions[conversationId] = pending;
    }
  }

  Map<String, Set<String>> _editedWith(
    String conversationId,
    Set<String> marks,
  ) {
    final edited = {..._edited};
    if (marks.isEmpty) {
      edited.remove(conversationId);
    } else {
      edited[conversationId] = marks;
    }
    return edited;
  }

  void _setEditedMarks(String conversationId, Set<String> marks) {
    if (marks.isEmpty) {
      _edited.remove(conversationId);
    } else {
      _edited[conversationId] = marks;
    }
  }

  /// Drops device-local edit markers for rows that are now recalled.
  static bool _removeRecalledMarks(
    Set<String> marks,
    Iterable<MessageEventFrame> rows,
  ) {
    var changed = false;
    for (final row in rows) {
      if (row.body['recalled'] == true && marks.remove(row.messageId)) {
        changed = true;
      }
    }
    return changed;
  }

  static MessageEventFrame _tombstone(MessageEventFrame row, {int? revision}) =>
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
        revision: revision ?? row.revision,
      );

  static MessageEventFrame _withBodyAndRevision(
    MessageEventFrame row,
    Map<String, Object?> body,
    int revision,
  ) => MessageEventFrame(
    id: row.id,
    at: row.at,
    conversationId: row.conversationId,
    seq: row.seq,
    messageId: row.messageId,
    senderId: row.senderId,
    kind: row.kind,
    body: body,
    sentAt: row.sentAt,
    revision: revision,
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
    Map<String, Map<int, MessageEventFrame>>? pendingRevisions,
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
    if ((pendingRevisions ?? _pendingRevisions).isNotEmpty)
      'pendingRevisions': _encodePendingRevisions(
        pendingRevisions ?? _pendingRevisions,
      ),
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
  static List<Map<String, Object?>> _encodePendingRevisions(
    Map<String, Map<int, MessageEventFrame>> pending,
  ) {
    final rows =
        <MessageEventFrame>[
          for (final entry in pending.values) ...entry.values,
        ]..sort((a, b) {
          final byConversation = a.conversationId.compareTo(b.conversationId);
          return byConversation != 0 ? byConversation : a.seq.compareTo(b.seq);
        });
    return [for (final row in rows) row.toEnvelope()];
  }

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
