import 'package:jingyu_core/jingyu_core.dart';

import '../models/budget_gate.dart';
import '../models/model_runtime.dart';
import '../models/models_module.dart';
import '../models/openai_chat_adapter.dart';
import '../models/stateless_owner_chat.dart';
import '../security/process_http.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';

typedef ModelsInputs = ({
  String? workerExecutable,
  String? workerPath,
  Database database,
  ColumnCipher cipher,
  Clock clock,
  UrlGuard urlGuard,
});

typedef ModelsComposition = ({
  ModelRuntime? runtime,
  StatelessOwnerChat? statelessChat,
  GuardedChatRequest? providerDiscoveryRequest,
  BudgetGate budgetGate,
  ModelsModule modelsModule,
});

/// Composition for model runtime, its read-side budget gate and the shared
/// stateless owner chat. No worker is launched during assembly.
ModelsComposition composeModels(ModelsInputs inputs) {
  final executable = inputs.workerExecutable;
  final workerPath = inputs.workerPath;
  if ((executable == null) != (workerPath == null)) {
    throw ArgumentError('Both model worker executable and path are required');
  }
  final runtime = executable == null
      ? null
      : ModelRuntime.withProcess(
          db: inputs.database,
          cipher: inputs.cipher,
          urlGuard: inputs.urlGuard,
          clock: inputs.clock,
          executable: executable,
          workerPath: workerPath!,
        );
  final providerDiscoveryRequest = executable == null
      ? null
      : ProcessHttpTransport(
          executable: executable,
          workerPath: workerPath!,
        ).request;
  return (
    runtime: runtime,
    statelessChat: runtime == null
        ? null
        : StatelessOwnerChat.fromRuntime(
            db: inputs.database,
            cipher: inputs.cipher,
            clock: inputs.clock,
            runtime: runtime,
          ),
    providerDiscoveryRequest: providerDiscoveryRequest,
    budgetGate: BudgetGate(database: inputs.database, clock: inputs.clock),
    modelsModule: ModelsModule(
      runtime: runtime,
      providerDiscoveryRequest: providerDiscoveryRequest,
      db: inputs.database,
      cipher: inputs.cipher,
      urlGuard: inputs.urlGuard,
      clock: inputs.clock,
    ),
  );
}
