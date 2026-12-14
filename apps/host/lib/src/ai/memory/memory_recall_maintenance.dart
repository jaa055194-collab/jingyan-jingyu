import 'memory_recall_indexer.dart';

/// Bounded, best-effort maintenance for the local semantic index.
///
/// The database triggers already purge a vector the moment its source is
/// recalled, edited, marked T2, leaves the active state or the recipient
/// changes; this class only re-fills **missing** vectors so the semantic channels
/// can serve them. It never touches memory/message content beyond handing text
/// to the local embedder, and it never throws into the caller: a missing model
/// or a failed tick simply leaves the vector missing (lexical recall unchanged).
final class MemoryRecallMaintenance {
  MemoryRecallMaintenance({
    required MemoryRecallIndexer indexer,
    this.interval = const Duration(minutes: 2),
    this.maxJobs = 8,
  }) : _indexer = indexer;

  final MemoryRecallIndexer _indexer;
  final Duration interval;
  final int maxJobs;

  bool _running = false;
  bool _stopped = false;

  /// Runs at most one tick at a time; returns the number of indexed sources.
  Future<int> runOnce() async {
    if (_stopped || _running) return 0;
    _running = true;
    try {
      return await _indexer.maintainAll(maxJobs: maxJobs);
    } finally {
      _running = false;
    }
  }

  /// Tick entry point used by the host module: never throws.
  Future<int> runSafely() async {
    try {
      return await runOnce();
    } on Object {
      return 0;
    }
  }

  void stop() {
    _stopped = true;
  }
}
