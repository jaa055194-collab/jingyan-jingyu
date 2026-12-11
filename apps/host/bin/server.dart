/// 宿主入口：`dart run bin/server.dart`。
///
/// 环境变量：JINGYU_BIND（默认 127.0.0.1）、JINGYU_PORT（默认 8787）、JINGYU_DATA_DIR。
/// 不要把 JINGYU_BIND 设成 0.0.0.0 暴露到公网；部署时绑定 LAN 或 tailnet 地址（FR-10）。
library;

import 'dart:io';

import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/models/model_runtime.dart';

Future<void> main() async {
  final config = HostConfig.forServer(
    Platform.environment,
    script: Platform.script,
    resolvedExecutable: Platform.resolvedExecutable,
    onWorkerUnavailable: (reason) =>
        stderr.writeln('Model runtime disabled: $reason'),
  );
  final host = await buildHost(
    config: config,
    environment: Platform.environment,
    onVoiceConfigWarning: (reason) =>
        stderr.writeln('Voice runtime disabled: $reason'),
    onError: (error, stack) => stderr.writeln('unhandled: $error\n$stack'),
  );
  final server = await HttpServer.bind(config.bindAddress, config.port);
  if (host.registry.services.maybeGet<ModelRuntime>() != null) {
    stdout.writeln(
      'Model runtime registered (worker: ${config.modelWorkerPath})',
    );
  }
  final voiceGateway = host.registry.services.maybeGet<VoiceGateway>();
  if (voiceGateway != null) {
    final binding = voiceGateway.defaultBinding;
    stdout.writeln(
      binding == null
          ? 'Voice runtime registered (TTS unavailable until configured)'
          : 'Voice runtime registered (provider: ${binding.provider})',
    );
  }
  stdout.writeln(
    'jingyu host ${config.hostVersion} listening on ${config.bindAddress}:${config.port}',
  );

  var shuttingDown = false;
  Future<void> shutdown() async {
    if (shuttingDown) return;
    shuttingDown = true;
    await server.close();
    await host.shutdown();
    exit(0);
  }

  ProcessSignal.sigint.watch().listen((_) => shutdown());
  if (!Platform.isWindows) {
    // systemd sends SIGTERM on stop by default; `ProcessSignal.sigterm.watch`
    // is not implemented on Windows, so only register it on POSIX.
    ProcessSignal.sigterm.watch().listen((_) => shutdown());
  }

  await serve(
    server,
    host.pipeline,
    voiceStreams: host.voiceStreams,
    streams: host.streams,
    agentEvents: host.agentEvents,
  );
}
