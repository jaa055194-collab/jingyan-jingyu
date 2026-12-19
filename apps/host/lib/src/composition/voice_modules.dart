import 'package:jingyu_core/jingyu_core.dart';

import '../messages/sqlite_message_store.dart';
import '../models/model_runtime.dart';
import '../models/stateless_owner_chat.dart';
import '../social/owner_ai_direct_consent.dart';
import '../voice/call_media.dart';
import '../voice/doubao_asr_adapter.dart';
import '../voice/doubao_tts_adapter.dart';
import '../voice/doubao_voice_config.dart';
import '../voice/sqlite_calls.dart';
import '../voice/sqlite_voice_profiles.dart';
import '../voice/voice_gateway.dart';
import '../voice/voice_module.dart';
import '../voice/voice_ownership.dart';
import '../voice/voice_rooms.dart';
import '../voice/voice_sessions_module.dart';
import 'composition_inputs.dart';
import 'media_ports.dart';
import 'usage_recording.dart';

typedef VoiceVendorComposition = ({
  TtsAdapter? tts,
  AsrAdapter? asr,
  VoiceProfileDefaults? defaultVoice,
  VoiceVendorStatus status,
});

VoiceVendorComposition prepareVoice(DoubaoVoiceVendorConfig? vendor) {
  if (vendor == null) {
    return (
      tts: null,
      asr: null,
      defaultVoice: null,
      status: VoiceVendorStatus.unconfigured,
    );
  }
  return (
    tts: DoubaoWebSocketTtsAdapter(config: vendor),
    asr: DoubaoWebSocketAsrAdapter(config: vendor),
    defaultVoice: vendor.ttsConfigured
        ? VoiceProfileDefaults(
            provider: 'doubao',
            model: vendor.voiceModel,
            voiceId: vendor.defaultSpeaker,
            consentRef: vendor.consentRef,
            params: vendor.params,
          )
        : null,
    status: VoiceVendorStatus(
      provider: 'doubao',
      ttsConfigured: vendor.ttsConfigured,
      asrConfigured: vendor.asrConfigured,
      defaultSpeakerConfigured: vendor.defaultSpeaker.isNotEmpty,
    ),
  );
}

typedef VoiceInputs = ({
  StoragePorts storage,
  Clock clock,
  ModelRuntime? runtime,
  StatelessOwnerChat? statelessChat,
  SqliteMessageStore messages,
  AuthPorts auth,
  VoiceVendorComposition vendor,
});

typedef VoiceComposition = ({
  VoiceRoomService voiceRooms,
  VoiceModule voiceModule,
  VoiceSessionsModule voiceSessionsModule,
});

VoiceComposition composeVoice(VoiceInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final voiceProfiles = SqliteVoiceProfiles(
    database: storage.database,
    clock: clock,
  );
  // T4: owner/AI-scoped recorder resolver. The factory is lazy: installations
  // without a complete budget configuration get NoopUsageRecorder (legacy
  // unmetered behavior); a complete budget makes the ledger own admission.
  recorder({required String ownerId, required AiId ai}) => usageRecorderFor(
    db: storage.database,
    clock: clock,
    ownerId: ownerId,
    ai: ai,
  );
  final voiceGateway = VoiceGateway(
    profiles: voiceProfiles,
    tts: inputs.vendor.tts ?? const UnavailableTtsAdapter(),
    asr: inputs.vendor.asr ?? const UnavailableAsrAdapter(),
    clock: clock,
    defaultBinding: inputs.vendor.defaultVoice,
    // T4 media metering (TTS/ASR): reserve/claim at the adapter outbound
    // boundary, then settle/uncertain using the trusted task ids from callers.
    usageRecorderFor: recorder,
    defaultVendorProvider: inputs.vendor.status.provider,
    // 模型接入页写入的 per-AI tts/asr 绑定：有绑定即走 Provider 真适配器；
    // 未绑定保持本机厂商/音色档案旧路径；失败不跨厂商 fallback。
    ttsBindingResolver: ttsBindingResolverFor(
      database: storage.database,
      cipher: storage.cipher,
      urlGuard: storage.urlGuard,
      clock: clock,
    ),
    asrBindingResolver: asrBindingResolverFor(
      database: storage.database,
      cipher: storage.cipher,
      urlGuard: storage.urlGuard,
      clock: clock,
    ),
  );
  final voiceCalls = SqliteCallService(
    database: storage.database,
    clock: clock,
  );
  final callBrain = inputs.runtime == null
      ? null
      : buildCallBrain(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: inputs.statelessChat,
          // R3/T1: voice captures the live owner↔AI direct-consent revision as
          // its authorization evidence. Resolved here in the composition root
          // so the voice module keeps no dependency on the social module.
          authorizationVersionResolver:
              ({
                required ownerAccountId,
                required aiProfileId,
                required conversationId,
              }) async {
                try {
                  final grant = await storage.database.transaction(
                    (tx) => OwnerAiDirectConsent.resolveInTx(
                      tx,
                      ownerAccountId: ownerAccountId,
                      conversationId: conversationId,
                    ),
                  );
                  if (grant != null &&
                      grant.aiProfileId == aiProfileId &&
                      grant.ownerAccountId == ownerAccountId) {
                    return grant.revision;
                  }
                } catch (_) {
                  // Unknown authorization evidence stays unknown; never guess.
                }
                return null;
              },
        );
  final callMedia = CallMediaService(
    database: storage.database,
    clock: clock,
    voice: voiceGateway,
    profiles: voiceProfiles,
    calls: voiceCalls,
    messages: inputs.messages,
    cipher: storage.cipher,
    brain: callBrain,
    // 视觉理解：真实消费者是通话 `call.vision`；绑定/凭据/URL 防护在请求时解析。
    vision: visionUnderstandingFor(
      database: storage.database,
      cipher: storage.cipher,
      urlGuard: storage.urlGuard,
      clock: clock,
      usageRecorderFor: recorder,
    ),
  );
  Future<String?> voiceRoomDisplayName(String accountId) async {
    final rows = await storage.database.query(
      'SELECT display_name FROM account WHERE id = ? AND disabled = 0',
      [accountId],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['display_name'];
    return value is String ? value : null;
  }

  final voiceRooms = VoiceRoomService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    voice: voiceGateway,
    messages: inputs.messages,
    displayName: voiceRoomDisplayName,
    brain: callBrain,
  );
  return (
    voiceRooms: voiceRooms,
    voiceModule: VoiceModule.explicit(
      profiles: voiceProfiles,
      gateway: voiceGateway,
      calls: voiceCalls,
      ownership: DatabaseVoiceOwnership(storage.database),
      vendorStatus: inputs.vendor.status,
    ),
    voiceSessionsModule: VoiceSessionsModule(
      callMedia: callMedia,
      rooms: voiceRooms,
      database: storage.database,
      authenticate: inputs.auth.authenticate,
      gateway: voiceGateway,
    ),
  );
}
