import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// One turn's history-context use: the settings revision plus the exact
/// recipient incarnation the history was assembled for.
final class HistoryContextUse {
  const HistoryContextUse({
    required this.revision,
    required this.providerId,
    required this.model,
    required this.baseUrl,
  });

  final int revision;
  final String providerId;
  final String model;
  final String baseUrl;

  bool matchesRecipient(String providerId, String model, String baseUrl) =>
      providerId == this.providerId &&
      model == this.model &&
      baseUrl == this.baseUrl;
}

/// Brain-side port for the per-AI "hand recent history to the model" switch.
///
/// The observer depends only on this port; the concrete service is adapted and
/// injected by the composition root, so no domain module imports another
/// module's implementation.
abstract interface class OwnerHistoryContextPort {
  /// Returns the turn use when the switch is on for this owner+AI and a live
  /// chat recipient exists; `null` means: no history this turn.
  Future<Result<HistoryContextUse?>> forTurnInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required String aiAccountId,
  });

  /// True when the switch is still on at the same revision and the live chat
  /// recipient still equals the captured one.
  Future<bool> isFreshInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required HistoryContextUse use,
  });
}
