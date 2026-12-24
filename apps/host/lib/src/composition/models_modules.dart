import 'package:jingyu_core/jingyu_core.dart';

import '../ai/context/short_term_p2.dart';
import '../models/budget_gate.dart';
import '../models/image_generation.dart';
import '../models/image_generation_friend_grants.dart';
import '../models/model_runtime.dart';
import '../models/models_module.dart';
import '../models/openai_chat_adapter.dart';
import '../models/openai_image_adapter.dart';
import '../models/stateless_owner_chat.dart';
import '../references/content_references.dart';
import '../security/guarded_http.dart';
import '../security/process_http.dart';
import '../security/url_guard.dart';
import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/sqlite_audit_log.dart';
import 'usage_recording.dart';

typedef ModelsInputs = ({
  String? workerExecutable,
  String? workerPath,
  Database database,
  ColumnCipher cipher,
  Clock clock,
  UrlGuard urlGuard,
  ImageAttachmentStore? imageAttachments,
  ContentReferenceService? references,
  ShortTermP2Slot? shortTermP2,
});

typedef ModelsComposition = ({
  ModelRuntime? runtime,
  StatelessOwnerChat? statelessChat,
  GuardedChatRequest? providerDiscoveryRequest,
  BudgetGate budgetGate,
  ModelsModule modelsModule,
  ImageGenerationService Function(String ownerId)? imageGenerationForOwner,
});

/// Composition for model runtime, its read-side budget gate and the shared
/// stateless owner chat. No worker is launched during assembly.
ModelsComposition composeModels(
  ModelsInputs inputs, {
  ImageGenerationFriendEligibility? imageFriendEligibility,
  ImageGenerationFriendConversationResolver? imageFriendConversation,
  GeneratedImageDeliveryHandler? imageDelivery,
}) {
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
  // Images use the in-process guarded transport because image b64 responses can
  // exceed the worker's fixed IPC output envelope; the key is already decrypted
  // in this process for the provider registry and never appears in HTTP state.
  final imageAdapter = OpenAiCompatibleImageAdapter(
    GuardedHttpTransport(
      timeout: const Duration(seconds: 60),
      maxResponseBytes: 12 * 1024 * 1024,
    ),
  );
  // R3/T4: image generation stays on the reservation path (one provider-capped
  // image is provable). `usageRecorderOrNullFor` returns null when the owner/AI
  // has no complete budget configuration, so unconfigured installs keep 100%
  // legacy image behaviour (including legacy replay and no usage attempt).
  ImageUsageRecorderFor imageRecorderFor() =>
      ({required String ownerId, required AiId ai}) => usageRecorderOrNullFor(
        db: inputs.database,
        clock: inputs.clock,
        ownerId: ownerId,
        ai: ai,
      );
  return (
    runtime: runtime,
    statelessChat: runtime == null
        ? null
        : StatelessOwnerChat.fromRuntime(
            db: inputs.database,
            cipher: inputs.cipher,
            clock: inputs.clock,
            runtime: runtime,
            shortTermP2: inputs.shortTermP2,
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
      attachments: inputs.imageAttachments,
      imageAdapter: imageAdapter,
      imageFriendEligibility: imageFriendEligibility,
      imageFriendConversation: imageFriendConversation,
      imageDelivery: imageDelivery,
      references: inputs.references,
      imageUsageRecorderFor: imageRecorderFor(),
    ),
    imageGenerationForOwner: inputs.imageAttachments == null
        ? null
        : (ownerId) => ImageGenerationService.forOwner(
            ownerId: ownerId,
            db: inputs.database,
            cipher: inputs.cipher,
            urlGuard: inputs.urlGuard,
            clock: inputs.clock,
            attachments: inputs.imageAttachments!,
            adapter: imageAdapter,
            writeAudit: SqliteAuditLog.recordInTransaction,
            references: inputs.references,
            usageRecorderFor: imageRecorderFor(),
          ),
  );
}
