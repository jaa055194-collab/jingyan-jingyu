import 'package:jingyu_core/jingyu_core.dart';

import '../ai/memory/owner_history_context.dart';
import '../brain/owner_history_context_port.dart';
import '../storage/database.dart';

/// Adapts the history-context service to the brain-side port. composition is
/// the only layer allowed to see both sides.
OwnerHistoryContextPort historyContextPortFor(OwnerHistoryContext service) =>
    _OwnerHistoryContextAdapter(service);

final class _OwnerHistoryContextAdapter implements OwnerHistoryContextPort {
  _OwnerHistoryContextAdapter(this._service);

  final OwnerHistoryContext _service;

  @override
  Future<Result<HistoryContextUse?>> forTurnInTx(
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
    return Ok(
      HistoryContextUse(
        revision: use.revision,
        providerId: use.providerId,
        model: use.model,
        baseUrl: use.baseUrl,
      ),
    );
  }

  @override
  Future<bool> isFreshInTx(
    Tx tx, {
    required String owner,
    required String aiId,
    required HistoryContextUse use,
  }) => _service.isFreshInTx(
    tx,
    owner: owner,
    aiId: aiId,
    use: OwnerHistoryContextUse(
      revision: use.revision,
      providerId: use.providerId,
      model: use.model,
      baseUrl: use.baseUrl,
    ),
  );
}
