/// R3/G8 — owner_files remains normal owner business after the server-Agent
/// runtime was retired. This module only mounts the existing owner-scoped
/// file routes and publishes the service for composition/tests.
library;

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'agent_owner_file_routes.dart';
import 'agent_owner_files.dart';

final class OwnerFilesModule extends HostModule {
  OwnerFilesModule({
    required this.service,
    required this.authenticate,
  });

  final AgentOwnerFileService service;
  final Authenticator authenticate;

  @override
  String get name => 'owner_files';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AgentOwnerFileService>(service, owner: name);
  }

  @override
  void mount(Router router) {
    mountAgentOwnerFileRoutes(
      router,
      service: service,
      authenticate: authenticate,
    );
  }
}
