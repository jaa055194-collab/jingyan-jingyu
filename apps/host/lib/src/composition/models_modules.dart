import '../models/budget_gate.dart';
import '../models/model_runtime.dart';
import '../models/openai_chat_adapter.dart';
import '../security/process_http.dart';
import 'host_dependencies.dart';

typedef ModelsComposition = ({
  ModelRuntime? runtime,
  GuardedChatRequest? providerDiscoveryRequest,
  BudgetGate budgetGate,
});

/// Composition for model runtime and its read-side budget gate. No worker is
/// launched when the trusted configuration does not provide both paths.
ModelsComposition composeModels(HostDependencies dependencies) {
  final executable = dependencies.config.modelWorkerExecutable;
  final workerPath = dependencies.config.modelWorkerPath;
  if ((executable == null) != (workerPath == null)) {
    throw ArgumentError('Both model worker executable and path are required');
  }
  final runtime = executable == null
      ? null
      : ModelRuntime.withProcess(
          db: dependencies.database,
          cipher: dependencies.cipher,
          urlGuard: dependencies.urlGuard,
          clock: dependencies.clock,
          executable: executable,
          workerPath: workerPath!,
        );
  return (
    runtime: runtime,
    providerDiscoveryRequest: executable == null
        ? null
        : ProcessHttpTransport(
            executable: executable,
            workerPath: workerPath!,
          ).request,
    budgetGate: BudgetGate(
      database: dependencies.database,
      clock: dependencies.clock,
    ),
  );
}
