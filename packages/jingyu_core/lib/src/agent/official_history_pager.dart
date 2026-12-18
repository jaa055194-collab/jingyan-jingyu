/// R3/G3b history display pager (pure Dart).
///
/// Models the official page's first-screen + `loadOlder()` paging contract for
/// a complete-turn history without touching any WebView or DSH session:
///
/// * first screen: the newest [firstScreenTurns] complete turns (default 25
///   turns = 50 counted messages, spanning 25 `turn/start` events, i.e. at
///   least two);
/// * `loadOlder()`: walks toward the oldest turn in pages of
///   [loadOlderTurns] (default 25); the loop-back/duplicate call at the start
///   of history is idempotent;
/// * a failed older page leaves the cursor unchanged so the caller can retry
///   without duplicating or dropping turns.
///
/// The public `OfficialSessionDisplayTest` replay and the Android WebView
/// fixture integration use this model as the reference for the 120-turn
/// scenario (`T001..T120`). It is not the official DSH page implementation.
library;

import 'official_history_seed.dart';

/// Outcome of one first-screen or older-page load.
enum OfficialHistoryPageOutcome { loaded, exhausted, failed }

/// One loaded page of complete turns, in ascending (oldest → newest) order.
final class OfficialHistoryPage {
  const OfficialHistoryPage({
    required this.outcome,
    required this.turns,
    required this.firstTurnNumber,
    required this.lastTurnNumber,
    required this.addedTurns,
    required this.loadedTurnCount,
    required this.loadedMessageCount,
  });

  final OfficialHistoryPageOutcome outcome;

  /// Turns added by this page (empty for exhausted/failed).
  final List<OfficialHistoryTurn> turns;

  /// 1-based turn numbers in the full source history; 0 when [turns] is empty.
  final int firstTurnNumber;
  final int lastTurnNumber;
  final int addedTurns;

  /// Totals after this page (all complete turns currently loaded).
  final int loadedTurnCount;
  final int loadedMessageCount;

  bool get isEmpty => turns.isEmpty;
}

/// First-screen + `loadOlder()` pager over complete turns.
///
/// [turns] must be in source order (oldest first). The first screen loads the
/// newest [firstScreenTurns] turns; [loadOlder] extends the loaded window
/// toward index 0. All boundaries are derived from turn counts; no message
/// text is inspected.
final class OfficialHistoryPager {
  OfficialHistoryPager({
    required List<OfficialHistoryTurn> turns,
    this.firstScreenTurns = 25,
    this.loadOlderTurns = 25,
  }) : allTurns = List<OfficialHistoryTurn>.unmodifiable(turns) {
    if (firstScreenTurns < 1) {
      throw const FormatException('invalid_field: firstScreenTurns');
    }
    if (loadOlderTurns < 1) {
      throw const FormatException('invalid_field: loadOlderTurns');
    }
    _loadedStartIndex = allTurns.length > firstScreenTurns
        ? allTurns.length - firstScreenTurns
        : 0;
  }

  /// Every complete turn in source order.
  final List<OfficialHistoryTurn> allTurns;

  /// Newest turns loaded by the first screen (default 25 → 50 counted messages).
  final int firstScreenTurns;

  /// Turns added per `loadOlder()` call (default 25).
  final int loadOlderTurns;

  late int _loadedStartIndex;

  int get turnCount => allTurns.length;

  /// Index (inclusive) of the oldest loaded turn.
  int get loadedStartIndex => _loadedStartIndex;

  /// Index (exclusive) of the newest loaded turn; always [turnCount].
  int get loadedEndIndex => allTurns.length;

  /// Loaded turns in ascending order.
  List<OfficialHistoryTurn> get loadedTurns => List<OfficialHistoryTurn>.unmodifiable(
    allTurns.sublist(_loadedStartIndex),
  );

  int get loadedTurnCount => allTurns.length - _loadedStartIndex;

  /// Counted messages in the loaded window (two per complete turn).
  int get loadedMessageCount => loadedTurnCount * 2;

  /// `turn/start` events in the loaded window (one per complete turn).
  int get loadedTurnStartCount => loadedTurnCount;

  /// 1-based source turn number of the oldest loaded turn, or 0 when empty.
  int get firstLoadedTurnNumber => loadedTurnCount == 0 ? 0 : _loadedStartIndex + 1;

  /// 1-based source turn number of the newest loaded turn, or 0 when empty.
  int get lastLoadedTurnNumber => turnCount == 0 ? 0 : turnCount;

  bool get hasOlder => _loadedStartIndex > 0;

  bool get exhausted => _loadedStartIndex == 0;

  /// The page loaded by the first screen (newest [firstScreenTurns] turns).
  OfficialHistoryPage get firstScreen => OfficialHistoryPage(
    outcome: OfficialHistoryPageOutcome.loaded,
    turns: loadedTurns,
    firstTurnNumber: firstLoadedTurnNumber,
    lastTurnNumber: lastLoadedTurnNumber,
    addedTurns: loadedTurnCount,
    loadedTurnCount: loadedTurnCount,
    loadedMessageCount: loadedMessageCount,
  );

  /// Loads the next older page.
  ///
  /// * When history is already exhausted this is a duplicate/loop-back call:
  ///   returns [OfficialHistoryPageOutcome.exhausted] with no change and no
  ///   duplicate rows.
  /// * When [fail] is true the page is reported as failed and the cursor is
  ///   left untouched, so a later retry loads exactly the same page.
  /// * Otherwise the page covers `[max(0, start - loadOlderTurns), start)`.
  OfficialHistoryPage loadOlder({bool fail = false}) {
    if (!hasOlder) {
      return OfficialHistoryPage(
        outcome: OfficialHistoryPageOutcome.exhausted,
        turns: const <OfficialHistoryTurn>[],
        firstTurnNumber: 0,
        lastTurnNumber: 0,
        addedTurns: 0,
        loadedTurnCount: loadedTurnCount,
        loadedMessageCount: loadedMessageCount,
      );
    }
    if (fail) {
      return OfficialHistoryPage(
        outcome: OfficialHistoryPageOutcome.failed,
        turns: const <OfficialHistoryTurn>[],
        firstTurnNumber: 0,
        lastTurnNumber: 0,
        addedTurns: 0,
        loadedTurnCount: loadedTurnCount,
        loadedMessageCount: loadedMessageCount,
      );
    }
    final int end = _loadedStartIndex;
    final int start = end - loadOlderTurns > 0 ? end - loadOlderTurns : 0;
    _loadedStartIndex = start;
    final List<OfficialHistoryTurn> page = List<OfficialHistoryTurn>.unmodifiable(
      allTurns.sublist(start, end),
    );
    return OfficialHistoryPage(
      outcome: OfficialHistoryPageOutcome.loaded,
      turns: page,
      firstTurnNumber: start + 1,
      lastTurnNumber: end,
      addedTurns: page.length,
      loadedTurnCount: loadedTurnCount,
      loadedMessageCount: loadedMessageCount,
    );
  }

  /// Turns loaded so far for [messageIds], in ascending source order. Useful
  /// for duplicate/order assertions without exposing text to evidence.
  int countTurnsWithSourceId(String sourceId) {
    var count = 0;
    for (final turn in loadedTurns) {
      if (turn.userMessageId == sourceId ||
          turn.assistantMessageId == sourceId) {
        count++;
      }
    }
    return count;
  }
}
