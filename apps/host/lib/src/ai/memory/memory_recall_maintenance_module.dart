import 'dart:async';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'memory_recall_maintenance.dart';

/// Periodic, bounded semantic-index maintenance. Runs after the other modules
/// start, never blocks a reply and stops with the host.
final class MemoryRecallMaintenanceModule extends HostModule {
  MemoryRecallMaintenanceModule(this.maintenance);

  final MemoryRecallMaintenance maintenance;
  Timer? _timer;

  @override
  String get name => 'memory_recall_maintenance';

  @override
  List<String> get dependsOn => const ['storage', 'messages'];

  @override
  Future<void> start() async {
    _timer = Timer.periodic(
      maintenance.interval,
      (_) => unawaited(maintenance.runSafely()),
    );
    unawaited(maintenance.runSafely());
  }

  @override
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    maintenance.stop();
  }
}
