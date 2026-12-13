import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/owner_about_me_context.dart';
import '../brain/owner_about_me_context_port.dart';
import '../storage/database.dart';

/// Adapts the companion about-me context service to the brain-side port.
///
/// composition is the only layer allowed to see both sides, so the observer
/// keeps depending on [OwnerAboutMeContextPort] alone and no domain module
/// imports another module's implementation.
OwnerAboutMeContextPort aboutMeContextPortFor(OwnerAboutMeContext service) =>
    _OwnerAboutMeContextAdapter(service);

final class _OwnerAboutMeContextAdapter implements OwnerAboutMeContextPort {
  _OwnerAboutMeContextAdapter(this._service);

  final OwnerAboutMeContext _service;

  @override
  Future<Result<AboutMeContextUse?>> forTurnInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required String aiAccountId,
  }) async {
    final result = await _service.forTurnInTx(
      tx,
      owner: owner,
      aiId: aiId,
      aiAccountId: aiAccountId,
    );
    if (result.isErr) return Err(result.failureOrNull!);
    final use = result.value;
    if (use == null) return const Ok(null);
    return Ok(_toPort(use));
  }

  @override
  Future<bool> isFreshInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required AboutMeContextUse use,
  }) => _service.isFreshInTx(
    tx,
    owner: owner,
    aiId: aiId,
    use: OwnerAboutMeContextUse(
      revision: use.revision,
      summary: use.summary,
      providerId: use.providerId,
      model: use.model,
      baseUrl: use.baseUrl,
    ),
  );

  AboutMeContextUse _toPort(OwnerAboutMeContextUse use) => AboutMeContextUse(
    revision: use.revision,
    summary: use.summary,
    providerId: use.providerId,
    model: use.model,
    baseUrl: use.baseUrl,
  );
}
