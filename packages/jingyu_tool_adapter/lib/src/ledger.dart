/// Persistence boundary for tool call receipts.
library;

import 'models.dart';

/// Durable receipt ledger. The adapter writes each state transition
/// synchronously so a crash cannot leave a claimed call without a record.
///
/// Production supplies a durable implementation (for example the host SQLite
/// store); [InMemoryToolCallLedger] is the reference/test implementation and
/// also models a process restart when a new adapter reuses the same instance.
abstract interface class ToolCallLedger {
  ToolCallReceipt? load(String callKey);
  void save(ToolCallReceipt receipt);
  List<ToolCallReceipt> loadAll();
}

/// In-memory receipt ledger shared across adapter instances in tests.
final class InMemoryToolCallLedger implements ToolCallLedger {
  final Map<String, ToolCallReceipt> _receipts = {};

  @override
  ToolCallReceipt? load(String callKey) => _receipts[callKey];

  @override
  void save(ToolCallReceipt receipt) {
    _receipts[receipt.callKey] = receipt;
  }

  @override
  List<ToolCallReceipt> loadAll() {
    final keys = _receipts.keys.toList()..sort();
    return [for (final key in keys) _receipts[key]!];
  }
}
