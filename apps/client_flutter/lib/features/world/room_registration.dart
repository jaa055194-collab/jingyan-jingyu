/// Publishes only the latest native file registration for this room.
class RoomRegistration {
  int _generation = 0;

  /// 当前登记代次。调用 [replace] 时同步前进，调用方可在发起后立刻读取，
  /// 用来判定一次延迟的 `onExhausted` 是否仍属于最新登记周期。
  int get generation => _generation;

  void invalidate() => _generation++;

  Future<void> replace({
    required Future<void> Function() register,
    required void Function() publish,
    Future<void> Function()? onExhausted,
    Duration retryDelay = const Duration(milliseconds: 150),
  }) async {
    final generation = ++_generation;
    for (var attempt = 0; attempt < 3 && generation == _generation; attempt++) {
      try {
        await register();
      } catch (_) {
        if (generation != _generation) return;
        if (attempt == 2) {
          await onExhausted?.call();
          return;
        }
        await Future<void>.delayed(retryDelay);
        continue;
      }
      if (generation == _generation) publish();
      return;
    }
  }
}
