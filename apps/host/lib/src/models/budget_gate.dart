import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'budget_configuration.dart';
import 'provider_registry.dart';
import 'usage_meter.dart';

typedef BudgetTarget = ({String owner, AiId profile});

/// Trusted B1 budget lookup. Configuration and usage inspection keep their
/// original ownership and civil-day semantics outside the composition root.
final class BudgetGate {
  const BudgetGate({required this.database, required this.clock});

  final Database database;
  final Clock clock;

  Future<BudgetDay?> inspect(BudgetTarget target) async {
    final config = await BudgetConfiguration.forOwner(
      ownerId: target.owner,
      db: database,
      clock: clock,
    ).get(target.profile);
    if (config.isErr) return null;
    final gate =
        await UsageMeter.forOwner(
          ownerId: target.owner,
          db: database,
          clock: clock,
          dayForClock: (c) =>
              BudgetDay.fromClock(c, offsetMinutes: config.value.offsetMinutes),
        ).inspect(
          target.profile,
          layer: BudgetLayer.b1FastBrain,
          capability: ProviderCapability.chatFast,
        );
    return gate.valueOrNull?.day;
  }
}
