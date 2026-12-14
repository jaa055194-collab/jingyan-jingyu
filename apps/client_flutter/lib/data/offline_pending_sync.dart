import 'package:jingyu_core/jingyu_core.dart';

import '../net/host_connection.dart';
import 'offline_pending_queue.dart';

/// The existing P1b push, injected as a function so the queue never depends on
/// a concrete transport and tests can drive it directly.
typedef OfflinePush =
    Future<int> Function(
      String profileId, {
      required String exchangeId,
      required String user,
      required String assistant,
    });

/// Outcome of one replay attempt.
final class OfflineSyncReport {
  const OfflineSyncReport({
    required this.pushed,
    required this.dropped,
    required this.kept,
  });

  /// Applied by the host through the existing idempotent push.
  final int pushed;

  /// Removed because the canonical transcript is authoritative: the exchange
  /// changed, or the turn was recalled/edited and is no longer returned.
  final int dropped;

  /// Left in the queue for a later retry (transient failure).
  final int kept;

  bool get isEmpty => pushed == 0 && dropped == 0 && kept == 0;
}

/// Replays the local queue through the existing P1b push.
///
/// Idempotency is entirely the host's: the queued `exchangeId` is the client
/// id, so a retry, a resend or a repeated sync can never create a duplicate.
/// No authorization or visibility rule is re-implemented here.
final class OfflinePendingSync {
  OfflinePendingSync({required this.push, required this.queue});

  final OfflinePush push;
  final OfflinePendingQueue queue;

  /// One replay at a time, so overlapping callers can never push the same row
  /// twice or race a dequeue against an enqueue.
  Future<OfflineSyncReport>? _inFlight;

  Future<OfflineSyncReport> run() {
    final existing = _inFlight;
    if (existing != null) return existing;
    final next = _runOnce();
    _inFlight = next;
    return next.whenComplete(() {
      if (identical(_inFlight, next)) _inFlight = null;
    });
  }

  Future<OfflineSyncReport> _runOnce() async {
    if (!queue.available) {
      return const OfflineSyncReport(pushed: 0, dropped: 0, kept: 0);
    }
    var pushed = 0;
    var dropped = 0;
    var kept = 0;
    for (final item in await queue.pending()) {
      try {
        await push(
          item.profile,
          exchangeId: item.exchangeId,
          user: item.user,
          assistant: item.assistant,
        );
        await queue.remove(item.exchangeId);
        pushed++;
      } on HostRequestException catch (error) {
        if (_isCanonical(error.failure.code)) {
          await queue.remove(item.exchangeId);
          dropped++;
        } else {
          await queue.replace(item.withAttempt(item.attempt + 1));
          kept++;
        }
      } catch (_) {
        await queue.replace(item.withAttempt(item.attempt + 1));
        kept++;
      }
    }
    if (pushed > 0 || dropped > 0) {
      await queue.markSyncedAt(DateTime.now().toUtc());
    }
    return OfflineSyncReport(pushed: pushed, dropped: dropped, kept: kept);
  }

  /// The canonical transcript wins: a changed exchange or a turn that is no
  /// longer returned must not be replayed as if it were still live.
  static bool _isCanonical(FailureCode code) =>
      code == FailureCode.conflict || code == FailureCode.notFound;
}
