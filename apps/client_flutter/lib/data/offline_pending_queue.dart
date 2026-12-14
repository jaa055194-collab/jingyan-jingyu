import 'vault_blob_store.dart';

/// One message the owner tried to send while the host was unreachable.
///
/// Only the minimal envelope is kept: the profile, the client-generated
/// exchange id, the two bounded texts, the attempt counter and the creation
/// time. Records live inside the encrypted vault, so the body is never stored
/// in plaintext and no host table is involved.
final class OfflinePendingItem {
  const OfflinePendingItem({
    required this.profile,
    required this.exchangeId,
    required this.user,
    required this.assistant,
    required this.attempt,
    required this.createdAt,
  });

  final String profile;
  final String exchangeId;
  final String user;
  final String assistant;
  final int attempt;
  final String createdAt;

  OfflinePendingItem withAttempt(int next) => OfflinePendingItem(
    profile: profile,
    exchangeId: exchangeId,
    user: user,
    assistant: assistant,
    attempt: next,
    createdAt: createdAt,
  );

  Map<String, Object?> toJson() => {
    'profile': profile,
    'exchangeId': exchangeId,
    'user': user,
    'assistant': assistant,
    'attempt': attempt,
    'createdAt': createdAt,
  };

  static OfflinePendingItem fromJson(Object? value) {
    if (value is! Map) throw const FormatException('Invalid pending item');
    final profile = value['profile'];
    final exchangeId = value['exchangeId'];
    final user = value['user'];
    final assistant = value['assistant'];
    final attempt = value['attempt'];
    final createdAt = value['createdAt'];
    if (profile is! String ||
        exchangeId is! String ||
        user is! String ||
        assistant is! String ||
        attempt is! int ||
        attempt < 0 ||
        createdAt is! String) {
      throw const FormatException('Invalid pending item');
    }
    return OfflinePendingItem(
      profile: profile,
      exchangeId: exchangeId,
      user: user,
      assistant: assistant,
      attempt: attempt,
      createdAt: createdAt,
    );
  }
}

/// Owner-scoped, encrypted, local queue of messages that could not be sent.
///
/// The queue is optional context for the sender: when no encrypted vault is
/// available it is disabled and nothing is written anywhere. There is no
/// plaintext fallback.
final class OfflinePendingQueue {
  OfflinePendingQueue({required this.store, required String owner})
    : _scope = 'offline_pending:$owner';

  /// Hard cap so a stuck host can never grow one record without bound.
  static const int maxItems = 200;

  /// The encrypted vault, or null when this platform has none. A null store
  /// disables the queue entirely: nothing is ever written in plaintext.
  final VaultRecordStore? store;
  final String _scope;

  /// Serialises every read-modify-write so a failed send, a manual retry and a
  /// reconnect replay can never interleave and lose or duplicate a row.
  Future<void> _tail = Future<void>.value();

  Future<T> _locked<T>(Future<T> Function() action) {
    final next = _tail.then((_) => action());
    _tail = next.then<void>((_) {}, onError: (_) {});
    return next;
  }

  bool get available => store != null;

  Future<List<OfflinePendingItem>> pending() => _locked(_readPending);

  Future<List<OfflinePendingItem>> _readPending() async {
    final record = await store?.readRecord(_scope);
    final items = record?['items'];
    if (items is! Map) return const [];
    final result = <OfflinePendingItem>[];
    for (final entry in items.entries) {
      try {
        result.add(OfflinePendingItem.fromJson(entry.value));
      } on FormatException {
        // A malformed row is dropped rather than blocking the whole queue.
      }
    }
    result.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return List.unmodifiable(result);
  }

  Future<DateTime?> lastSyncAt() => _locked(_readLastSync);

  Future<DateTime?> _readLastSync() async {
    final record = await store?.readRecord(_scope);
    final value = record?['lastSyncAt'];
    if (value is! String) return null;
    return DateTime.tryParse(value);
  }

  Future<bool> enqueue(OfflinePendingItem item) => _locked(() async {
    final vault = store;
    if (vault == null) return false;
    final items = await _readPending();
    if (items.any((existing) => existing.exchangeId == item.exchangeId)) {
      return false;
    }
    if (items.length >= maxItems) return false;
    await _write([
      ...items,
      item,
    ], await _readLastSync());
    return true;
  });

  Future<void> replace(OfflinePendingItem item) => _locked(() async {
    if (store == null) return;
    final items = await _readPending();
    await _write([
      for (final existing in items)
        if (existing.exchangeId != item.exchangeId) existing,
      item,
    ], await _readLastSync());
  });

  Future<void> remove(String exchangeId) => _locked(() async {
    if (store == null) return;
    final items = await _readPending();
    await _write([
      for (final existing in items)
        if (existing.exchangeId != exchangeId) existing,
    ], await _readLastSync());
  });

  Future<void> clear() => _locked(() async {
    final vault = store;
    if (vault == null) return;
    await vault.writeRecord(_scope, {'items': const {}, 'lastSyncAt': null});
  });

  Future<void> markSyncedAt(DateTime at) => _locked(() async {
    if (store == null) return;
    await _write(await _readPending(), at);
  });

  Future<void> _write(
    List<OfflinePendingItem> items,
    DateTime? syncedAt,
  ) async {
    final vault = store;
    if (vault == null) return;
    await vault.writeRecord(_scope, {
      'items': {for (final item in items) item.exchangeId: item.toJson()},
      'lastSyncAt': syncedAt?.toIso8601String(),
    });
  }
}
