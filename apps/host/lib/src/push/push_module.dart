import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'push_routes.dart';
import 'push_service.dart';

/// R3/N2 push module: provides the M1 push-destination sink and the push
/// service to the host registry, mounts the four push routes and runs the
/// gateway executor timer. Appended at the end of the default module list so
/// existing module order is unchanged. Depends only on shared kernels
/// (`storage`, `audit`, `host_kit`, `core`, `protocol`), so it adds no
/// cross-module import edge.
class PushModule extends HostModule {
  PushModule({
    required PushService service,
    this.executorInterval = const Duration(milliseconds: 500),
  }) : _service = service;

  final PushService _service;
  final Duration executorInterval;

  @override
  String get name => 'push';

  @override
  Future<void> configure(HostServices services) async {
    services.provide<PushDeliverySink>(_service, owner: name);
    services.provide<PushService>(_service, owner: name);
  }

  @override
  void mount(Router router) {
    mountPushRoutes(router, service: _service);
  }

  @override
  Future<void> start() async {
    _service.start(interval: executorInterval);
  }

  @override
  Future<void> stop() async {
    await _service.stop();
  }
}
