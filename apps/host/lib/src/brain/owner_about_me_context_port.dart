import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// One turn's about-me context use as the brain sees it: the bounded summary
/// plus the settings revision and recipient incarnation it was read under.
///
/// The summary is owner-saved profile text, never a source-message quote, so it
/// needs no source stamp. The switch and the recipient are still re-checked
/// before the model call and again inside the publish transaction.
final class AboutMeContextUse {
  const AboutMeContextUse({
    required this.revision,
    required this.summary,
    required this.providerId,
    required this.model,
    required this.baseUrl,
  });

  final int revision;
  final String summary;
  final String providerId;
  final String model;
  final String baseUrl;

  bool matchesRecipient(String providerId, String model, String baseUrl) =>
      providerId == this.providerId &&
      model == this.model &&
      baseUrl == this.baseUrl;
}

/// Brain-side port for the per-AI 「关于我」 context switch.
///
/// The observer depends only on this port; the concrete companion service is
/// adapted and injected by the composition root, so no domain module has to
/// import another module's implementation.
abstract interface class OwnerAboutMeContextPort {
  /// Reads the switch and, when it is on and a profile summary exists, returns
  /// the bounded turn use with the live chat recipient captured in the same
  /// transaction. `null` means: no injection this turn.
  Future<Result<AboutMeContextUse?>> forTurnInTx(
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
    required AboutMeContextUse use,
  });
}
